// Parser equivalence: the production pw_parser_axis vs the frozen reference
// (sim/ref/pw_parser_axis_ref.sv), fed the same AXI-Stream, compared on every
// output every cycle -- key, key_valid, wire timestamp, frame length, the
// captured header window (including bytes left over from earlier frames) and
// the inner base offset.
//
// Stimulus: frames with a protocol-shaped prefix (Ethernet, VLAN / QinQ, IPv4
// with options / IPv6, IPIP / GRE (plain and flagged) / EtherIP tunnels, UDP /
// TCP, PacketWyrm test header) and random lengths that cut the frame anywhere
// (truncated headers included), plus frames of pure random bytes; random
// inter-beat gaps; the last beat's tkeep is usually contiguous, sometimes
// sparse. Beats before the last are always full (the parser's input contract).
//
//   +frames=N  number of frames (default 20000)     +seed=N

`default_nettype none

import pw_classifier_pkg::*;

module tb_parser_equiv;
    localparam int HDR_BYTES = 176;

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic [63:0] td; logic [7:0] tk; logic tv, tl;
    logic [3:0]  ing; logic [63:0] wts;

    pw_match_key_t rk, dk;
    logic          rv, dv;
    logic [63:0]   rts, dts;
    logic [15:0]   rfl, dfl, rb, db;
    logic [HDR_BYTES-1:0][7:0] rw, dw;

    pw_parser_axis_ref #(.HDR_BYTES(HDR_BYTES)) u_ref (
        .clk(clk), .rst_n(rst_n), .s_tdata(td), .s_tkeep(tk), .s_tvalid(tv), .s_tready(),
        .s_tlast(tl), .ingress_port_i(ing), .rx_wire_ts_i(wts),
        .key_o(rk), .key_valid_o(rv), .rx_wire_ts_o(rts), .frame_len_o(rfl),
        .window_o(rw), .base_o(rb));
    pw_parser_axis #(.HDR_BYTES(HDR_BYTES)) u_dut (
        .clk(clk), .rst_n(rst_n), .s_tdata(td), .s_tkeep(tk), .s_tvalid(tv), .s_tready(),
        .s_tlast(tl), .ingress_port_i(ing), .rx_wire_ts_i(wts),
        .key_o(dk), .key_valid_o(dv), .rx_wire_ts_o(dts), .frame_len_o(dfl),
        .window_o(dw), .base_o(db));

    // ---- compare ---------------------------------------------------------------
    int unsigned mism = 0, n_keys = 0, n_test = 0, n_encap = 0;
    longint unsigned n_cycles = 0;
    always_ff @(posedge clk) if (rst_n) begin
        n_cycles <= n_cycles + 1;
        if (rk !== dk || rv !== dv || rts !== dts || rfl !== dfl || rb !== db || rw !== dw) begin
            if (mism < 10)
                $display("[MISMATCH] @%0t key=%0d valid=%0d ts=%0d flen=%0d base=%0d window=%0d",
                         $time, rk !== dk, rv !== dv, rts !== dts, rfl !== dfl, rb !== db, rw !== dw);
            mism <= mism + 1;
        end
        if (rv) begin
            n_keys <= n_keys + 1;
            if (rk.is_test) n_test <= n_test + 1;
            if (rb > 16'd22) n_encap <= n_encap + 1;
        end
    end

    // ---- stimulus ----------------------------------------------------------------
    int unsigned rng;
    function automatic int unsigned rnd();
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
        return rng;
    endfunction

    byte unsigned f [2048];
    int           flen;

    task automatic put(inout int o, input int n, input longint unsigned v);
        for (int i = n - 1; i >= 0; i--) begin f[o] = 8'(v >> (8*i)); o++; end
    endtask
    task automatic put_ip(inout int o, input bit v6, input int unsigned proto);
        if (v6) begin
            put(o, 4, 64'h6000_0000 | (rnd() & 32'h0FFF_FFFF)); put(o, 2, rnd() & 16'hFFFF);
            put(o, 1, proto); put(o, 1, rnd());
            for (int i = 0; i < 32; i++) put(o, 1, rnd());
        end else begin
            // IHL: usually 5; sometimes options (6..15) or an illegal value (<5).
            automatic int unsigned r = rnd() % 16;
            automatic int unsigned ihl = (r < 11) ? 5 : (r < 14) ? (6 + rnd() % 10) : (rnd() % 5);
            put(o, 1, 8'h40 | ihl); put(o, 1, rnd()); put(o, 2, rnd()); put(o, 4, rnd());
            put(o, 1, rnd()); put(o, 1, proto); put(o, 2, rnd());
            put(o, 4, rnd()); put(o, 4, rnd());
            for (int i = 20; i < int'(ihl) * 4; i++) put(o, 1, rnd());
        end
    endtask

    task automatic build_frame();
        automatic int o = 0;
        automatic int unsigned sel, lsel;
        for (int i = 0; i < 2048; i++) f[i] = 8'(rnd());
        sel = rnd() % 16;
        if (sel != 0) begin                       // (sel == 0: pure random bytes)
            automatic bit v6o, v6i;
            automatic int unsigned enc, l4, r;
            o = 12;
            r = rnd() % 8;
            if (r == 0)      begin put(o, 2, (rnd() & 1) ? 16'h88A8 : 16'h9100); put(o, 2, rnd());
                                   put(o, 2, (rnd() % 8) ? 16'h8100 : rnd()); put(o, 2, rnd()); end
            else if (r <= 2) begin put(o, 2, 16'h8100); put(o, 2, rnd()); end
            v6o = rnd() & 1; v6i = rnd() & 1;
            enc = rnd() % 6;  if (enc > 3) enc = 0;     // 0 none (half) / 1 ipip / 2 gre / 3 etherip
            r = rnd() % 16;
            l4 = (r < 7) ? 17 : (r < 13) ? 6 : (r == 13) ? 1 : (r == 14) ? 58 : (rnd() & 8'hFF);
            r = rnd() % 32;
            put(o, 2, (r == 0) ? 16'h0806 : (r == 1) ? (rnd() & 16'hFFFF) : v6o ? 16'h86DD : 16'h0800);
            if (enc != 0) begin
                put_ip(o, v6o, (enc == 1) ? (v6i ? 41 : 4) : (enc == 2) ? 47 : 97);
                if (enc == 2) begin
                    // GRE: mostly plain; sometimes flagged / versioned (must not decap).
                    r = rnd() % 8;
                    put(o, 1, (r == 0) ? (8'h10 << (rnd() % 4)) : 8'h00);
                    put(o, 1, (r == 1) ? (rnd() & 8'h07) : 8'h00);
                    put(o, 2, (rnd() % 16) ? (v6i ? 16'h86DD : 16'h0800) : rnd());
                end else if (enc == 3) begin
                    put(o, 2, 16'h3000);
                    for (int i = 0; i < 12; i++) put(o, 1, rnd());
                    put(o, 2, (rnd() % 16) ? (v6i ? 16'h86DD : 16'h0800) : rnd());
                end
                put_ip(o, v6i, l4);
            end else
                put_ip(o, v6o, l4);
            put(o, 2, rnd()); put(o, 2, rnd());                  // L4 ports
            for (int i = 4; i < ((l4 == 6) ? 20 : 8); i++) put(o, 1, rnd());
            if (rnd() % 8) put(o, 4, 32'hA502_7E57);             // test header magic (mostly)
        end
        // Length: around the header end (cuts through every layer), short, or long.
        lsel = rnd() % 8;
        case (lsel)
            0:       flen = 1 + rnd() % 40;
            1, 2:    flen = (o > 8 ? o - 8 : 1) + rnd() % 48;
            3, 4, 5: flen = 60 + rnd() % 200;
            6:       flen = 1 + rnd() % 300;
            default: flen = 200 + rnd() % 1400;
        endcase
        if (flen < 1) flen = 1;
    endtask

    task automatic send_frame();
        automatic int off = 0;
        automatic int unsigned gap_mode = rnd() % 4;
        while (off < flen) begin
            automatic int n = (flen - off > 8) ? 8 : (flen - off);
            if (gap_mode != 0) begin
                automatic int unsigned g = rnd();
                automatic int gaps = (gap_mode == 1) ? (g % 2) : (gap_mode == 2) ? ((g % 4 == 0) ? 1 : 0) : (g % 6);
                repeat (gaps) begin
                    tv = 1'b0; td = {rnd(), rnd()}; tk = 8'(rnd()); tl = rnd() & 1; @(negedge clk);
                end
            end
            tv = 1'b1; tl = (off + n >= flen);
            for (int k = 0; k < 8; k++) td[k*8 +: 8] = f[off + k];
            if (off + n >= flen) begin
                // Last beat: contiguous keep, or occasionally a sparse one.
                automatic int unsigned sparse = rnd();
                tk = (sparse % 64 == 0 && (sparse[15:8] != 0)) ? sparse[15:8] : 8'((1 << n) - 1);
            end else tk = 8'hFF;
            @(negedge clk);
            off += 8;
        end
        tv = 1'b0; tl = 1'b0;
    endtask

    int n_frames;
    int unsigned gsel;
    initial begin
        if (!$value$plusargs("frames=%d", n_frames)) n_frames = 20000;
        if (!$value$plusargs("seed=%d", rng)) rng = 32'h1234_ABCD;
        if (rng == 0) rng = 1;
        tv = 0; tl = 0; td = 0; tk = 0; ing = 0; wts = 0;
        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        @(negedge clk);
        for (int i = 0; i < n_frames; i++) begin
            build_frame();
            ing = 4'(rnd()); wts = {rnd(), rnd()};
            send_frame();
            // Back-to-back most of the time; sometimes idle; rarely a mid-run reset.
            gsel = rnd();
            if (gsel % 4 == 0) repeat (int'(gsel >> 8) % 6) @(negedge clk);
            if ((gsel >> 16) % 2000 == 0) begin
                rst_n = 1'b0; @(negedge clk); rst_n = 1'b1; @(negedge clk);
            end
        end
        repeat (8) @(negedge clk);
        $display("parser equivalence: %0d frames, %0d cycles, %0d keys (%0d test-header, %0d decapsulated)",
                 n_frames, n_cycles, n_keys, n_test, n_encap);
        if (mism != 0) begin
            $display("FAIL tb_parser_equiv: %0d mismatching cycles", mism);
            $fatal(1);
        end
        $display("PASS tb_parser_equiv: reference and production parser identical");
        $finish;
    end
endmodule

`default_nettype wire
