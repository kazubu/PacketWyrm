// Re-committing a row while its flow is transmitting.
//
// The real flow table + one real generator run a flow at full rate under random
// backpressure while the host repeatedly rewrites that flow's row with a
// different configuration (A <-> B) and commits. A commit walk takes many
// cycles and frames keep launching throughout, so the switch must be atomic per
// frame: every emitted frame has to be, byte for byte, the frame the host's
// model of the generator produces for configuration A or for configuration B --
// never a mixture (e.g. the new template with the old descriptor / checksum
// bases, or a template that changed under an in-flight frame).
//
//   +commits=N (default 400)     +seed=N

`default_nettype none

import pw_axis_pkg::*;
import pw_flow_sim_pkg::*;

module tb_flow_recommit;
    localparam int DEPTH = 8, IW = $clog2(DEPTH), ADDR_W = 20;
    localparam logic [ADDR_W-1:0] WIN_BASE = 20'h2_0000, COMMIT_AD = 20'h0_9FFC;
    localparam int USED = PW_FLOW_DESC_WORDS + PW_FLOW_TMPL_BEATS * PW_FLOW_BEAT_WORDS;
    localparam logic [63:0] TS = 64'h0123_4567_89AB_CDEF;
    localparam int FLEN = 200;

    logic clk = 0; always #5 clk = ~clk;
    logic rst_n = 0;

    logic wr_en; logic [ADDR_W-1:0] wr_addr; logic [31:0] wr_data;
    logic [IW-1:0]    s_addr [2];
    pw_flow_sched_t   s_out  [2];
    logic [DEPTH-1:0] s_mine [1];
    logic [IW-1:0]  rd_addr [1];
    pw_flow_desc_t  rd_desc [1];
    logic [IW+PW_FLOW_BEAT_AW-1:0] taddr [1];
    logic           ten [1], tbank [1];
    pw_flow_tmpl_t  tmpl [1];
    logic [DEPTH-1:0] row_bank;

    pw_flow_table_bram #(.ADDR_W(ADDR_W), .DEPTH(DEPTH), .PORTS(1),
                         .WIN_BASE(WIN_BASE), .COMMIT_ADDR(COMMIT_AD)) u_tbl (
        .clk(clk), .rst_n(rst_n), .wr_en(wr_en), .wr_addr(wr_addr), .wr_data(wr_data),
        .sched_addr_i(s_addr), .sched_o(s_out), .mine_o(s_mine),
        .rd_addr_i(rd_addr), .rd_desc_o(rd_desc),
        .tmpl_addr_i(taddr), .tmpl_en_i(ten), .tmpl_o(tmpl),
        .tmpl_bank_i(tbank), .row_bank_o(row_bank), .commit_pulse_o());

    logic [63:0] td; logic [7:0] tk; logic tv, tl, tr;
    pw_flow_gen_multi #(.EGRESS_PORT(0), .NUM_SLOTS(DEPTH)) u_gen (
        .clk(clk), .rst_n(rst_n), .timestamp_i(TS),
        .mine_i(s_mine[0]), .sched_scan_addr_o(s_addr[0]), .sched_scan_i(s_out[0]),
        .sched_pick_addr_o(s_addr[1]), .sched_pick_i(s_out[1]),
        .rd_addr_o(rd_addr[0]), .rd_desc_i(rd_desc[0]),
        .tmpl_addr_o(taddr[0]), .tmpl_en_o(ten[0]), .tmpl_i(tmpl[0]),
        .row_bank_i(row_bank), .tmpl_bank_o(tbank[0]),
        .stats_clear_i(1'b0), .stats_rd_addr_i('0), .tx_count_o(), .tx_bytes_o(),
        .m_tdata(td), .m_tkeep(tk), .m_tvalid(tv), .m_tready(tr), .m_tlast(tl),
        .m_tstampable());

    typedef logic [PW_FLOW_WROW_WORDS*32-1:0] wrow_t;
    wrow_t wA, wB;

    int unsigned rng = 32'h7EA4_C0DE;
    function automatic int unsigned rnd();
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
        return rng;
    endfunction

    // Backpressure: free-running, heavy stalls or none, changing over time.
    int bp_mode = 0;
    always_ff @(posedge clk) begin
        automatic int unsigned r = rnd();
        case (bp_mode)
            0:       tr <= 1'b1;
            1:       tr <= r[0];
            2:       tr <= (r[3:0] == 4'd0);          // long stalls
            default: tr <= (r[5:0] != 6'd0);
        endcase
    end

    // ---- frame monitor ---------------------------------------------------------
    byte unsigned cap [2048];
    byte unsigned ea [2048];
    byte unsigned eb [2048];
    int  off = 0;
    longint unsigned nfrm = 0;
    int unsigned n_a = 0, n_b = 0, n_torn = 0, n_switch = 0;
    bit last_was_b = 0;
    always_ff @(posedge clk) if (rst_n && tv && tr) begin
        for (int k = 0; k < 8; k++) if (tk[k]) cap[off + k] = td[k*8 +: 8];
        if (tl) begin
            automatic int len = off + $countones(tk);
            automatic int la = pw_dpi_flow_row_emit(wA, nfrm, TS, FLEN, ea, 2048);
            automatic int lb = pw_dpi_flow_row_emit(wB, nfrm, TS, FLEN, eb, 2048);
            automatic bit is_a = (len == la), is_b = (len == lb);
            automatic int da = -1, db = -1;
            for (int i = 0; i < len; i++) begin
                if (is_a && cap[i] != ea[i]) begin is_a = 0; da = i; end
                if (is_b && cap[i] != eb[i]) begin is_b = 0; db = i; end
            end
            if (is_a) begin n_a <= n_a + 1; if (last_was_b) n_switch <= n_switch + 1; last_was_b <= 0; end
            else if (is_b) begin n_b <= n_b + 1; if (!last_was_b) n_switch <= n_switch + 1; last_was_b <= 1; end
            else begin
                if (n_torn < 10)
                    $display("[TORN] frame %0d (len %0d): differs from A at byte %0d and from B at byte %0d",
                             nfrm, len, da, db);
                n_torn <= n_torn + 1;
            end
            nfrm <= nfrm + 1;
            off  <= 0;
        end else off <= off + 8;
    end

    // ---- host -------------------------------------------------------------------
    task automatic csr_write(input logic [ADDR_W-1:0] a, input logic [31:0] d);
        @(negedge clk); wr_en = 1; wr_addr = a; wr_data = d;
        @(negedge clk); wr_en = 0;
        repeat (rnd() % 3) @(negedge clk);
    endtask
    task automatic program_row(input wrow_t w);
        for (int i = 0; i < USED; i++) csr_write(WIN_BASE + ADDR_W'(i*4), w[i*32 +: 32]);
        csr_write(COMMIT_AD, 32'h1);
    endtask

    int n_commits;
    initial begin
        automatic pw_flow_row_t a, b;
        automatic logic ok;
        if (!$value$plusargs("commits=%d", n_commits)) n_commits = 400;
        void'($value$plusargs("seed=%d", rng));
        if (rng == 0) rng = 1;
        wr_en = 0; wr_addr = 0; wr_data = 0;

        // A: plain IPv4/UDP test flow with modifiers.
        a = '0;
        a.valid = 1'b1; a.egress = 4'd0; a.flow_id = 32'd7;
        a.dst_mac = 48'h02a5_0200_0002; a.src_mac = 48'h02a5_0200_0001;
        a.src_ipv4 = 32'hC000_0201; a.dst_ipv4 = 32'hC000_0202;
        a.udp_sp = 16'd49152; a.udp_dp = 16'd50001;
        a.tokens_fp = 32'hFF00_0000; a.burst = 16'd2000;
        a.sip_mod = 2'd2; a.sip_mask = 32'h0000_FFFF;
        a.dp_mod  = 2'd1; a.dp_mask  = 16'h0FFF;
        a.frame_len_min = 16'(FLEN); a.frame_len_max = 16'(FLEN); a.frame_len_step = 16'd1;
        // B: the same slot as a GRE tunnel with other addresses -- a different
        // header depth, so every template beat, the length bases and the
        // checksum bases all differ from A.
        b = a;
        b.flow_id = 32'd9;
        b.dst_mac = 48'h02cc_0000_0002; b.src_mac = 48'h02cc_0000_0001;
        b.src_ipv4 = 32'h0A01_0101; b.dst_ipv4 = 32'h0A02_0202;
        b.udp_sp = 16'd1234; b.udp_dp = 16'd4321;
        b.encap_type = 2'd2; b.outer_ttl = 8'd17;
        b.outer_src_ipv4 = 32'hAC10_0001; b.outer_dst_ipv4 = 32'hAC10_0002;
        b.sip_mod = 2'd1; b.sip_mask = 32'h00FF_FF00;
        b.dp_mod  = 2'd2; b.dp_mask  = 16'hFFFF;
        wA = pw_sim_flow_wire_row(a, ok);
        if (!ok) begin $display("FAIL: builder refused row A"); $fatal(1); end
        wB = pw_sim_flow_wire_row(b, ok);
        if (!ok) begin $display("FAIL: builder refused row B"); $fatal(1); end

        repeat (4) @(negedge clk); rst_n = 1;
        program_row(wA);
        repeat (2000) @(negedge clk);
        for (int c = 0; c < n_commits; c++) begin
            bp_mode = rnd() % 4;
            program_row((c % 2 == 0) ? wB : wA);
            // Let the walk finish (DEPTH rows) and run for a random while; some
            // commits follow each other as closely as the host is allowed to.
            repeat (DEPTH * PW_FLOW_WROW_WORDS + 32 + (rnd() % 4 == 0 ? 0 : rnd() % 3000)) @(negedge clk);
        end
        bp_mode = 0;
        repeat (2000) @(negedge clk);
        $display("flow recommit: %0d commits, %0d frames (%0d as A, %0d as B, %0d A<->B switches), %0d torn",
                 n_commits + 1, nfrm, n_a, n_b, n_switch, n_torn);
        if (n_torn != 0) begin $display("FAIL tb_flow_recommit: %0d torn frames", n_torn); $fatal(1); end
        if (n_switch < n_commits / 2 || n_a < 100 || n_b < 100) begin
            $display("FAIL tb_flow_recommit: stimulus too weak"); $fatal(1);
        end
        $display("PASS tb_flow_recommit: every frame is wholly one configuration");
        $finish;
    end
endmodule

`default_nettype wire
