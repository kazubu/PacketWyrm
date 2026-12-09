// Unit testbench for pw_flow_table_bram (template + patch rows): CSR write ->
// commit -> walk routes the row into the scheduling array, the per-port
// descriptor RAM and the per-port template RAM. Rows are built by the real host
// builder (DPI), so this also pins the C <-> RTL word layout: every descriptor
// field and every template beat read back from the table must equal what the
// builder produced.
`default_nettype none

import pw_axis_pkg::*;
import pw_flow_sim_pkg::*;

module tb_flow_table_bram;
    localparam int DEPTH  = 32;                 // the shipping geometry
    localparam int PORTS  = 2;
    localparam int ADDR_W = 20;
    localparam logic [ADDR_W-1:0] WIN_BASE   = 20'h2_0000;
    localparam logic [ADDR_W-1:0] COMMIT_AD  = 20'h0_9FFC;   // absolute, below the window
    localparam int USED = PW_FLOW_DESC_WORDS + PW_FLOW_TMPL_BEATS * PW_FLOW_BEAT_WORDS;
    localparam int WALK = DEPTH * PW_FLOW_WROW_WORDS + 16;
    localparam int IW   = $clog2(DEPTH);

    logic clk = 0; always #5 clk = ~clk;
    logic rst_n = 0;

    logic              wr_en;
    logic [ADDR_W-1:0] wr_addr;
    logic [31:0]       wr_data;

    logic [IW-1:0]    s_addr [PORTS*2];
    pw_flow_sched_t   s_out  [PORTS*2];
    logic [DEPTH-1:0] s_mine [PORTS];
    // The table no longer exports every scheduling descriptor at once; rebuild
    // that view from its RAM + valid bits for the checks below.
    pw_flow_sched_t sched [DEPTH];
    always_comb for (int s = 0; s < DEPTH; s++)
        sched[s] = dut.s_valid[s] ? pw_flow_sched_t'(dut.smem[s]) : '0;
    logic [IW-1:0]  rd_addr [PORTS];
    pw_flow_desc_t  rd_desc [PORTS];
    logic [IW+PW_FLOW_BEAT_AW-1:0] t_addr [PORTS];
    logic           t_en   [PORTS];
    logic           t_bank [PORTS];
    logic [DEPTH-1:0] row_bank;
    pw_flow_tmpl_t  t_out  [PORTS];
    logic           commit_pulse;

    pw_flow_table_bram #(
        .ADDR_W(ADDR_W), .DEPTH(DEPTH), .PORTS(PORTS),
        .WIN_BASE(WIN_BASE), .COMMIT_ADDR(COMMIT_AD)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .wr_en(wr_en), .wr_addr(wr_addr), .wr_data(wr_data),
        .sched_addr_i(s_addr), .sched_o(s_out), .mine_o(s_mine),
        .rd_addr_i(rd_addr), .rd_desc_o(rd_desc),
        .tmpl_addr_i(t_addr), .tmpl_en_i(t_en), .tmpl_o(t_out),
        .tmpl_bank_i(t_bank), .row_bank_o(row_bank),
        .commit_pulse_o(commit_pulse)
    );

    int errors = 0;
    task automatic chk(string n, longint got, longint exp);
        if (got !== exp) begin $display("[FAIL] %s got=%0h exp=%0h", n, got, exp); errors++; end
        else $display("[ ok ] %s = %0h", n, got);
    endtask
    task automatic chkb(string n, bit ok);
        if (!ok) begin $display("[FAIL] %s", n); errors++; end
        else $display("[ ok ] %s", n);
    endtask

    task automatic csr_write(input logic [ADDR_W-1:0] a, input logic [31:0] d);
        @(posedge clk); wr_en=1; wr_addr=a; wr_data=d;
        @(posedge clk); wr_en=0; wr_addr=0; wr_data=0;
    endtask

    typedef logic [PW_FLOW_WROW_WORDS*32-1:0] wrow_t;
    function automatic wrow_t build(input pw_flow_row_t r);
        logic ok;
        wrow_t w;
        w = pw_sim_flow_wire_row(r, ok);
        if (!ok) begin $display("[FAIL] host builder refused a test row"); errors++; end
        return w;
    endfunction
    // Write the used words of a row, in order -- what the BAR backend does.
    task automatic write_row(input int idx, input wrow_t w);
        for (int i = 0; i < USED; i++)
            csr_write(WIN_BASE + ADDR_W'(idx * PW_FLOW_WROW_BYTES) + ADDR_W'(i*4), w[i*32 +: 32]);
    endtask
    task automatic commit();
        csr_write(COMMIT_AD, 32'h1);
        repeat (WALK) @(posedge clk);
    endtask
    // Compare every template beat of slot `idx` on port `p` against the row.
    task automatic chk_template(input string n, input int p, input int idx, input wrow_t w);
        automatic int bad = 0;
        for (int b = 0; b < PW_FLOW_TMPL_BEATS; b++) begin
            t_addr[p] = {IW'(idx), PW_FLOW_BEAT_AW'(b)};
            t_bank[p] = row_bank[idx];          // the row's live bank
            @(posedge clk); #1;
            if (t_out[p] !== pw_sim_tmpl_beat(w, b)) bad++;
        end
        chk({n, " template beats differing"}, bad, 0);
    endtask

    pw_flow_row_t r1, r3, r31;
    wrow_t        w1, w3, w31, wtmp;

    initial begin
        wr_en=0; wr_addr=0; wr_data=0;
        for (int p=0;p<PORTS;p++) begin rd_addr[p]=0; t_addr[p]=0; t_en[p]=1'b1; end
        repeat (4) @(posedge clk); rst_n=1; @(posedge clk);

        // Row 1: IPIP v4-in-v4 with distinctive fields + modifiers, so the
        // descriptor (lanes, bases) and template (masks, selectors) are non-trivial.
        r1 = '0;
        r1.valid = 1'b1; r1.egress = 4'd1; r1.flow_id = 32'd9;
        r1.dst_mac = 48'h02a5_0200_0002; r1.src_mac = 48'h02a5_0200_0001;
        r1.src_ipv4 = 32'hC000_0201; r1.dst_ipv4 = 32'hC000_0202;
        r1.udp_sp = 16'd49152; r1.udp_dp = 16'd50001;
        r1.tokens_fp = 32'h0400_0000; r1.burst = 16'd256;
        r1.encap_type = 2'd1; r1.outer_ttl = 8'd32;
        r1.outer_src_ipv4 = 32'h0A00_0001; r1.outer_dst_ipv4 = 32'h0A00_0002;
        r1.inner_dst_mac = 48'h02bb_0000_0002; r1.inner_src_mac = 48'h02bb_0000_0001;
        r1.sip_mod = 2'd2; r1.sip_mask = 32'h0000_03FF;        // random low 10 bits
        r1.dp_mod  = 2'd1; r1.dp_mask  = 16'h00FF;             // incrementing port
        r1.frame_len_min = 16'd128; r1.frame_len_max = 16'd256; r1.frame_len_step = 16'd8;
        w1 = build(r1);
        write_row(1, w1);
        commit();

        // Scheduling descriptor for slot 1.
        chk("sched[1].valid",  sched[1].valid, 1);
        chk("sched[1].egress", sched[1].egress, 1);
        chk("sched[1].tokens", sched[1].tokens_fp, 32'h0400_0000);
        chk("sched[1].cap",    sched[1].cap, {16'd256, 16'h0});
        // cost = max(frame_len_min, min legal frame) << 16. IPIP v4-in-v4, no
        // vlan: 14 + outer20 + inner20 + 8 + 32 = 94 < 128.
        chk("sched[1].cost",   sched[1].cost, {16'd128, 16'h0});
        chk("sched[1].ovh",    sched[1].ovh, 62);
        chk("sched[1].len_min",  sched[1].len_min, 128);
        chk("sched[1].len_max",  sched[1].len_max, 256);
        chk("sched[1].len_step", sched[1].len_step, 8);
        chk("sched[1].template", sched[1].frame_template, 0);
        chkb("sched[1] == host row", sched[1] === pw_flow_sched_unpack(pw_sim_desc_words(w1), 1'b1));
        // Unwritten rows must walk in INERT (valid=0).
        chk("sched[0].valid",        sched[0].valid, 0);
        chk("sched[2].valid",        sched[2].valid, 0);
        chk("sched[DEPTH-1].valid",  sched[DEPTH-1].valid, 0);

        // Descriptor read of slot 1 on both ports (1-cycle latency).
        rd_addr[0] = IW'(1); rd_addr[1] = IW'(1);
        @(posedge clk); @(posedge clk); #1;
        chkb("desc[port0] == host row", rd_desc[0] === pw_flow_desc_unpack(pw_sim_desc_words(w1)));
        chkb("desc[port1] == host row", rd_desc[1] === pw_flow_desc_unpack(pw_sim_desc_words(w1)));
        chk("desc.tokens_fp",   rd_desc[0].tokens_fp, 32'h0400_0000);
        chk("desc.lane0 mask (src ip)", rd_desc[0].lane_mask[0], 32'h0000_03FF);
        chk("desc.lane0 rand",  rd_desc[0].lane_rand[0], 1);
        chk("desc.lane4 mask (dst ip, static)", rd_desc[0].lane_mask[4], 0);
        chk("desc.p_mask[1] (dst port)", rd_desc[0].p_mask[1], 16'h00FF);
        chk("desc.p_rand[1]",   rd_desc[0].p_rand[1], 0);
        chk("desc.len_base[0] (outer v4 total)", rd_desc[0].len_base[0], 20 + 20 + 8);
        chk("desc.len_base[1] (inner v4 total)", rd_desc[0].len_base[1], 20 + 8);
        chk("desc.len_base[2] (udp)",            rd_desc[0].len_base[2], 8);
        chk("desc.l4_len_mul (v4 udp: no L4 csum)", rd_desc[0].l4_len_mul, 0);
        chk("desc.l4_add_seq64 (TEST)", rd_desc[0].l4_add_seq64, 1);

        // Template beats on both ports.
        chk_template("port0 slot1", 0, 1, w1);
        chk_template("port1 slot1", 1, 1, w1);
        // First beat by hand: dst MAC + first two src MAC bytes, no patch.
        t_addr[0] = {IW'(1), PW_FLOW_BEAT_AW'(0)};
        @(posedge clk); #1;
        chk("beat0.t", t_out[0].t, 64'ha502_0200_0002_a502);   // bytes 02 a5 02 00 00 02 02 a5
        chk("beat0.m", t_out[0].m, 0);
        chk("beat0.sel", t_out[0].sel, 0);
        // tmpl_en low holds the output while the address moves.
        t_en[0] = 1'b0; t_addr[0] = {IW'(1), PW_FLOW_BEAT_AW'(3)};
        @(posedge clk); @(posedge clk); #1;
        chk("tmpl_en=0 holds beat0", t_out[0].t, 64'ha502_0200_0002_a502);
        t_en[0] = 1'b1;
        @(posedge clk); #1;
        chkb("tmpl_en=1 advances", t_out[0] === pw_sim_tmpl_beat(w1, 3));

        // Last row: fully usable although the commit register is the last dword
        // of its slot; the commit write itself must not be staged as row data.
        r31 = r1; r31.egress = 4'd0; r31.flow_id = 32'd31; r31.encap_type = 2'd0;
        w31 = build(r31);
        write_row(DEPTH-1, w31);
        commit();
        chk("sched[31].valid", sched[DEPTH-1].valid, 1);
        chkb("sched[31] == host row", sched[DEPTH-1] === pw_flow_sched_unpack(pw_sim_desc_words(w31), 1'b1));
        // The generator-facing view: every read port returns the addressed
        // slot's descriptor (all-zero for a slot that is not valid), and mine_o
        // marks exactly the valid slots of each egress port.
        begin
            automatic bit rd_ok = 1'b1, mine_ok = 1'b1;
            automatic int n_valid = 0;
            for (int a = 0; a < DEPTH; a++) begin
                for (int q = 0; q < PORTS*2; q++) s_addr[q] = IW'((a + q * 7) % DEPTH);
                #1;
                for (int q = 0; q < PORTS*2; q++)
                    if (s_out[q] !== sched[(a + q * 7) % DEPTH]) rd_ok = 1'b0;
            end
            for (int s = 0; s < DEPTH; s++) begin
                if (sched[s].valid) n_valid++;
                for (int q = 0; q < PORTS; q++)
                    if (s_mine[q][s] !== (sched[s].valid && (sched[s].egress == 4'(q)))) mine_ok = 1'b0;
            end
            chkb("sched read ports return the addressed slot", rd_ok);
            chkb("mine_o marks the valid slots of each port", mine_ok && n_valid >= 2);
        end
        chk_template("port0 slot31", 0, DEPTH-1, w31);
        chk("row 1 unaffected", sched[1].valid, 1);

        // Fast disable / enable: rewrite only word 0 (valid bit) + commit.
        wtmp = w1; wtmp[0] = 1'b0;
        csr_write(WIN_BASE + ADDR_W'(1 * PW_FLOW_WROW_BYTES), wtmp[31:0]);
        commit();
        chk("word-0 disable", sched[1].valid, 0);
        csr_write(WIN_BASE + ADDR_W'(1 * PW_FLOW_WROW_BYTES), w1[31:0]);
        commit();
        chk("word-0 re-enable", sched[1].valid, 1);

        // Row magic: a row without it is never live.
        wtmp = w1; wtmp[15*32 +: 32] = 32'h0;
        write_row(2, wtmp);
        commit();
        chk("row without magic INERT", sched[2].valid, 0);

        // ---- post-reset staging guard ----
        // Rows 1 and 31 are committed + valid (their bytes now sit in the
        // staging RAM). After a bare reset (which does NOT zero block RAM), write
        // ONLY a different row and commit: the freshly-written row must come up
        // valid, but rows 1 / 31 -- not rewritten since reset -- must be INERT
        // despite their stale staging bytes. This is the contract a single-row
        // tool relies on.
        rst_n = 0; repeat (4) @(posedge clk); rst_n = 1; @(posedge clk);
        r3 = '0;
        r3.valid = 1'b1; r3.egress = 4'd0; r3.flow_id = 32'd77;
        r3.tokens_fp = 32'h0400_0000; r3.burst = 16'd256;
        w3 = build(r3);
        write_row(3, w3);
        commit();
        chk("post-reset row3 valid",   sched[3].valid, 1);
        chk("post-reset row3 egress",  sched[3].egress, 0);
        chk("post-reset row1 INERT",   sched[1].valid, 0);
        chk("post-reset row31 INERT",  sched[DEPTH-1].valid, 0);
        chk_template("post-reset slot3", 1, 3, w3);

        // Partial rewrite after reset: ONLY row 1's word 0 (valid bit set). The
        // rest of the row is stale pre-reset data, so row 1 must stay INERT.
        csr_write(WIN_BASE + ADDR_W'(1 * PW_FLOW_WROW_BYTES), w1[31:0]);
        commit();
        chk("partial-write row1 still INERT", sched[1].valid, 0);
        // ... also when the descriptor is rewritten but not the template,
        for (int i = 0; i < PW_FLOW_DESC_WORDS; i++)
            csr_write(WIN_BASE + ADDR_W'(1 * PW_FLOW_WROW_BYTES) + ADDR_W'(i*4), w1[i*32 +: 32]);
        commit();
        chk("descriptor-only row1 still INERT", sched[1].valid, 0);
        // ... or when every word is written but with a gap in the order.
        for (int i = 0; i < USED; i++)
            if (i != 40)
                csr_write(WIN_BASE + ADDR_W'(1 * PW_FLOW_WROW_BYTES) + ADDR_W'(i*4), w1[i*32 +: 32]);
        commit();
        chk("skipped-word row1 still INERT", sched[1].valid, 0);
        // A complete in-order rewrite brings it back.
        write_row(1, w1);
        commit();
        chk("complete rewrite row1 valid", sched[1].valid, 1);
        chk("row3 still valid", sched[3].valid, 1);

        if (errors == 0) $display("ALL FLOW_TABLE_BRAM SCENARIOS PASS");
        else             $display("FAILED with %0d error(s)", errors);
        $finish;
    end
    initial begin #2000000; $display("WATCHDOG"); $fatal; end
endmodule
`default_nettype wire
