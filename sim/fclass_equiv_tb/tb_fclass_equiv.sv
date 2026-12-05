// Field-classifier equivalence: the production pw_field_classifier vs the
// frozen reference (sim/ref/pw_field_classifier_ref.sv), given the same keys,
// header windows and programming writes, compared on result_o every cycle.
//
// Stimulus: random keys / windows / bases (drawn from a small pool so that
// comparators actually match), back-to-back and spaced key_valid; comparator,
// UDF and rule writes interleaved with traffic, including in the same cycle as
// a key; rule priorities from a small range so ties (lowest index wins) and
// re-prioritisation of an existing rule are common; care masks sparse so
// several rules hit at once.
//
//   +cycles=N  (default 400000)     +seed=N

`default_nettype none

import pw_classifier_pkg::*;

module tb_fclass_equiv;
    localparam int HDR_BYTES = 176;
    localparam int NCMP = 12, NUDF = 2, NRULE = 32;
    localparam int KW = $bits(pw_match_key_t);

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    pw_match_key_t         key;
    logic [HDR_BYTES*8-1:0] win;
    logic [15:0]           base;
    logic                  kv;
    logic                  cmp_we; logic [3:0] cmp_idx; logic [4:0] cmp_src; logic [31:0] cmp_mask, cmp_val;
    logic                  udf_we; logic [0:0] udf_idx; logic [15:0] udf_off; logic [31:0] udf_mask, udf_val;
    logic                  rule_we; logic [4:0] rule_idx; logic [NCMP+NUDF-1:0] rule_care;
    logic [2:0]            rule_act; logic [3:0] rule_eg; logic [31:0] rule_lfid, rule_lif;
    logic [7:0]            rule_prio; logic rule_en;
    pw_class_result_t      rres, dres;

`define FC_PORTS(res) ( \
        .clk(clk), .rst_n(rst_n), .key_i(key), .window_i(win), .base_i(base), .key_valid_i(kv), \
        .cmp_wr_en(cmp_we), .cmp_wr_idx(cmp_idx), .cmp_wr_src(cmp_src), .cmp_wr_mask(cmp_mask), \
        .cmp_wr_value(cmp_val), \
        .udf_wr_en(udf_we), .udf_wr_idx(udf_idx), .udf_wr_offset(udf_off), .udf_wr_mask(udf_mask), \
        .udf_wr_value(udf_val), \
        .rule_wr_en(rule_we), .rule_wr_idx(rule_idx), .rule_wr_care(rule_care), \
        .rule_wr_action(rule_act), .rule_wr_egress(rule_eg), .rule_wr_lfid(rule_lfid), \
        .rule_wr_lif(rule_lif), .rule_wr_prio(rule_prio), .rule_wr_enable(rule_en), \
        .result_o(res))
    pw_field_classifier_ref #(.HDR_BYTES(HDR_BYTES), .NCMP(NCMP), .NUDF(NUDF), .NRULE(NRULE)) u_ref `FC_PORTS(rres);
    pw_field_classifier     #(.HDR_BYTES(HDR_BYTES), .NCMP(NCMP), .NUDF(NUDF), .NRULE(NRULE)) u_dut `FC_PORTS(dres);

    int unsigned mism = 0, n_hit = 0, n_key = 0;
    // (entry_index is PW_ENTRY_IDX_W bits wide, narrower than the rule index.)
    localparam int NIDX = 1 << PW_ENTRY_IDX_W;
    int unsigned hit_rule [NIDX];
    logic kv_d1, kv_d2;
    always_ff @(posedge clk) if (rst_n) begin
        kv_d1 <= kv; kv_d2 <= kv_d1;
        if (rres !== dres) begin
            if (mism < 10) $display("[MISMATCH] @%0t ref hit=%0d idx=%0d  dut hit=%0d idx=%0d",
                                    $time, rres.hit, rres.entry_index, dres.hit, dres.entry_index);
            mism <= mism + 1;
        end
        if (kv_d2) n_key <= n_key + 1;
        if (rres.hit) begin n_hit <= n_hit + 1; hit_rule[rres.entry_index] <= hit_rule[rres.entry_index] + 1; end
    end else begin kv_d1 <= 1'b0; kv_d2 <= 1'b0; end

    int unsigned rng;
    function automatic int unsigned rnd();
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
        return rng;
    endfunction
    // Values from a small pool, so masked compares match often.
    function automatic logic [31:0] pool32();
        automatic int unsigned r = rnd();
        case (r % 6)
            0:       return 32'h0;
            1:       return 32'h0000_0001 << ((r >> 8) % 32);
            2:       return 32'hC000_0201;
            3:       return 32'h0000_C351;
            4:       return {4{8'((r >> 8) % 4)}};
            default: return rnd();
        endcase
    endfunction

    int n_cycles;
    initial begin
        automatic int n_dist = 0;
        if (!$value$plusargs("cycles=%d", n_cycles)) n_cycles = 400000;
        if (!$value$plusargs("seed=%d", rng)) rng = 32'h5EED_F00D;
        if (rng == 0) rng = 1;
        key = '0; win = '0; base = '0; kv = 0;
        cmp_we = 0; udf_we = 0; rule_we = 0;
        cmp_idx = 0; cmp_src = 0; cmp_mask = 0; cmp_val = 0;
        udf_idx = 0; udf_off = 0; udf_mask = 0; udf_val = 0;
        rule_idx = 0; rule_care = 0; rule_act = 0; rule_eg = 0; rule_lfid = 0; rule_lif = 0;
        rule_prio = 0; rule_en = 0;
        for (int i = 0; i < NIDX; i++) hit_rule[i] = 0;
        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        for (int c = 0; c < n_cycles; c++) begin
            automatic int unsigned r = rnd();
            // Traffic.
            kv = (r % 3 != 0);
            for (int b = 0; b < KW; b += 32) begin
                automatic logic [31:0] v = pool32();
                for (int i = 0; i < 32 && b + i < KW; i++) key[b + i] = v[i];
            end
            if ((r >> 4) % 4 == 0)
                for (int b = 0; b < HDR_BYTES; b++) win[b*8 +: 8] = ((rnd() % 3) == 0) ? 8'(rnd()) : 8'((b % 4 == 0) ? 8'hC0 : 8'h00);
            base = ((r >> 8) % 16 == 0) ? 16'(rnd()) : 16'(14 + 4 * ((r >> 12) % 24));
            // Programming (a write of each kind roughly every 16 / 64 / 6 cycles
            // for the first part of the run, then sparser so rules stay put).
            cmp_we = 0; udf_we = 0; rule_we = 0;
            r = rnd();
            if (r % ((c < n_cycles / 2) ? 16 : 200) == 0) begin
                cmp_we = 1; cmp_idx = 4'((r >> 8) % NCMP); cmp_src = 5'((r >> 12) % 20);
                cmp_mask = ((r >> 20) % 3 == 0) ? 32'h0 : pool32(); cmp_val = pool32();
            end
            r = rnd();
            if (r % ((c < n_cycles / 2) ? 64 : 500) == 0) begin
                udf_we = 1; udf_idx = r[8]; udf_off = ((r >> 12) % 8 == 0) ? 16'(rnd()) : 16'((r >> 16) % 180);
                udf_mask = ((r >> 24) % 3 == 0) ? 32'h0 : pool32(); udf_val = pool32();
            end
            r = rnd();
            if (r % ((c < n_cycles / 2) ? 6 : 60) == 0) begin
                automatic int unsigned r2 = rnd();
                rule_we = 1; rule_idx = 5'(r >> 8);
                rule_care = (NCMP+NUDF)'(r2) & (NCMP+NUDF)'(r2 >> 14) & (NCMP+NUDF)'(rnd());   // sparse
                rule_act = 3'(r >> 13); rule_eg = 4'(r >> 16);
                rule_lfid = rnd(); rule_lif = rnd();
                rule_prio = ((r >> 20) % 8 == 0) ? 8'(rnd()) : 8'((r >> 24) % 4);            // many ties
                rule_en = ((r >> 28) % 8 != 0);
            end
            @(negedge clk);
            if (rnd() % 50000 == 0) begin rst_n = 1'b0; @(negedge clk); rst_n = 1'b1; end
        end
        kv = 0; cmp_we = 0; udf_we = 0; rule_we = 0;
        repeat (6) @(negedge clk);
        for (int i = 0; i < NIDX; i++) if (hit_rule[i] != 0) n_dist++;
        $display("fclass equivalence: %0d cycles, %0d keys, %0d hits, %0d distinct winning entry indices",
                 n_cycles, n_key, n_hit, n_dist);
        if (mism != 0) begin $display("FAIL tb_fclass_equiv: %0d mismatching cycles", mism); $fatal(1); end
        if (n_hit < 1000 || n_dist < NIDX / 2) begin
            $display("FAIL tb_fclass_equiv: stimulus too weak"); $fatal(1);
        end
        $display("PASS tb_fclass_equiv: reference and production classifier identical");
        $finish;
    end
endmodule

`default_nettype wire
