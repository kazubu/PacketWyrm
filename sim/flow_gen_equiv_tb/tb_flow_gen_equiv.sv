// Equivalence testbench: template + patch generator vs. the pre-template one.
//
//   u_ref : sim/ref/pw_flow_gen_multi_ref.sv  -- the old generator, frozen. Fed
//           the structured pw_flow_row_t rows exactly as before.
//   u_dut : rtl/phase3/pw_flow_gen_multi.sv   -- the new generator. Fed the wire
//           rows the REAL host builder (flow_template.c, via DPI) produces from
//           the same structured rows.
//
// Both see the same scheduling descriptors, backpressure and stats_clear, and
// must emit, FOR EVERY FLOW, THE SAME SEQUENCE OF FRAMES: the k-th frame of a
// slot is bit-identical in both (every beat's tdata / tkeep, and tstampable).
// The two schedule differently -- the old generator keeps every slot's token
// bucket in flip-flops, the new one evaluates buckets lazily out of RAM (see
// pw_flow_gen_multi) -- so WHEN a frame leaves, and how the flows interleave,
// is not compared here; sim/flow_sched_tb checks pacing. To keep the launch
// timestamp comparable, each generator is handed a timestamp that is a
// function of (slot about to launch, how many frames that slot has launched):
// it still changes every frame and must be sampled in the launch cycle for
// the right slot, but no longer depends on when the launch happens.
// The new generator's TX counters must match a count of what it emitted. How
// many frames each flow sends is not compared (rates: sim/flow_sched_tb).
//
// Coverage = a directed matrix (every template x L3 family x L4 x VLAN x encap
// type x outer family, each with static / increment / random modifiers) plus
// random flows (random masks, lengths, rates, bursts, egress, sequence-number
// presets that cross the 16/28/32/48-bit boundaries, random backpressure).
//
// Any scenario with a mismatch is recorded and LISTED at the end; the run then
// fails. +scenarios=N sets the random scenario count, +seed=N the seed.

`default_nettype none

module tb_flow_gen_equiv;
    import pw_axis_pkg::*;
    import pw_flow_sim_pkg::*;

    localparam int SLOTS = 8;
    localparam int SW    = $clog2(SLOTS);

    logic clk = 1'b0;
    logic rst_n = 1'b0;
    always #5 clk = ~clk;

    // Launch timestamp = f(slot staged for launch, frames that slot has
    // launched). The odd multipliers make all four 16-bit words move.
    function automatic logic [63:0] ts_of(input int s, input int unsigned k);
        return 64'h0123_4567_89AB_CDEF + 64'(k) * 64'h0000_0013_0001_0F0D
                                       + 64'(s) * 64'h0101_0000_1001_0301;
    endfunction
    int unsigned ref_launched [SLOTS];
    int unsigned dut_launched [SLOTS];
    wire [63:0] ts_ref = ts_of(int'(u_ref.pick_qq), ref_launched[u_ref.pick_qq]);
    wire [63:0] ts_dut = ts_of(int'(u_dut.pick_qq), dut_launched[u_dut.pick_qq]);

    pw_flow_row_t   f_rows  [SLOTS];
    pw_flow_sched_t f_sched [SLOTS];

    // Scheduling descriptors, derived exactly as the pre-template table did
    // (pw_frame_bytes in RTL). Shared by both generators.
    function automatic pw_flow_sched_t legacy_sched(input pw_flow_row_t r);
        pw_flow_sched_t d;
        int test_pl, minl, cfgmin, cost_b;
        test_pl = (r.frame_template == 2'd0) ? 32 : 0;
        minl    = pw_frame_bytes(r, test_pl);
        cfgmin  = int'(r.frame_len_min);
        cost_b  = (cfgmin > minl) ? cfgmin : minl;
        d           = '0;
        d.valid     = r.valid;
        d.egress    = r.egress;
        d.tokens_fp = r.tokens_fp;
        d.cap       = {r.burst, 16'h0};
        d.cost      = {16'(cost_b), 16'h0};
        d.len_min   = r.frame_len_min;
        d.len_max   = r.frame_len_max;
        d.len_step  = r.frame_len_step;
        d.ovh       = 12'(pw_frame_bytes(r, 0));
        d.frame_template = r.frame_template;
        return d;
    endfunction
    always_comb for (int s = 0; s < SLOTS; s++) f_sched[s] = legacy_sched(f_rows[s]);
    // The old generator reads the token rate as Q16.16, the new one as Q8.24:
    // the same rate is 256 times the number (saturating; frame contents do not
    // depend on the rate).
    function automatic logic [31:0] q24(input logic [31:0] q16);
        return (|q16[31:24]) ? 32'hFFFF_FFFF : {q16[23:0], 8'h00};
    endfunction
    pw_flow_row_t   f_rows_dut  [SLOTS];
    pw_flow_sched_t f_sched_dut [SLOTS];
    always_comb for (int s = 0; s < SLOTS; s++) begin
        f_rows_dut[s]            = f_rows[s];
        f_rows_dut[s].tokens_fp  = q24(f_rows[s].tokens_fp);
        f_sched_dut[s]           = f_sched[s];
        f_sched_dut[s].tokens_fp = q24(f_sched[s].tokens_fp);
    end
    logic [SW-1:0] tbsa_0, tbpa_0;
    logic [SLOTS-1:0] tbm_0;
    always_comb for (int s = 0; s < SLOTS; s++) tbm_0[s] = f_sched[s].valid && (f_sched[s].egress == 4'd0);

    logic        tready;
    // stats_clear: random pulses, plus pulses aimed at the cycle a frame's last
    // beat leaves (clear and counter increment in the same cycle: clear wins).
    logic        clr_q, clr_on_last_q;
    logic        stats_clear;

    // ---- reference (old) generator ------------------------------------------
    logic [SW-1:0] ref_rd_addr;
    pw_flow_row_t  ref_rd_row;
    always_ff @(posedge clk) ref_rd_row <= f_rows[ref_rd_addr];
    logic [47:0] ref_txc [SLOTS];
    logic [63:0] ref_txb [SLOTS];
    logic [63:0] ref_td; logic [7:0] ref_tk; logic ref_tv, ref_tl, ref_tu;
    pw_flow_gen_multi_ref #(.EGRESS_PORT(0), .NUM_SLOTS(SLOTS), .FRAME_LEN_PAYLOAD(32)) u_ref (
        .clk(clk), .rst_n(rst_n), .timestamp_i(ts_ref),
        .flow_sched_i(f_sched), .rd_addr_o(ref_rd_addr), .rd_row_i(ref_rd_row),
        .stats_clear_i(stats_clear), .tx_count_o(ref_txc), .tx_bytes_o(ref_txb),
        .m_tdata(ref_td), .m_tkeep(ref_tk), .m_tvalid(ref_tv), .m_tready(tready),
        .m_tlast(ref_tl), .m_tstampable(ref_tu)
    );

    // ---- device under test (new) generator ------------------------------------
    logic [SW-1:0] dut_rd_addr;
    pw_flow_desc_t dut_desc;
    logic [SW+PW_FLOW_BEAT_AW-1:0] dut_taddr;
    logic          dut_ten;
    pw_flow_tmpl_t dut_tmpl;
    pw_flow_table_model #(.SLOTS(SLOTS)) u_tbl (
        .clk(clk), .f_rows_i(f_rows_dut), .flow_sched_o(),
        .rd_addr_i(dut_rd_addr), .rd_desc_o(dut_desc),
        .tmpl_addr_i(dut_taddr), .tmpl_en_i(dut_ten), .tmpl_o(dut_tmpl)
    );
    // The new generator's TX counters are read one slot at a time. Walk the
    // read address over every slot (full-period LCG, so not in step with the
    // round-robin) and compare the addressed slot every cycle; a counter that
    // ever diverges stays different until the next clear, so it is seen.
    logic [SW-1:0] stat_addr;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) stat_addr <= '0; else stat_addr <= SW'(stat_addr * 5 + 3);
    logic [47:0] dut_txc;
    logic [63:0] dut_txb;
    logic [63:0] dut_td; logic [7:0] dut_tk; logic dut_tv, dut_tl, dut_tu;
    pw_flow_gen_multi #(.EGRESS_PORT(0), .NUM_SLOTS(SLOTS)) u_dut (
        .clk(clk), .rst_n(rst_n), .timestamp_i(ts_dut),
        .mine_i(tbm_0), .sched_scan_addr_o(tbsa_0), .sched_scan_i(f_sched_dut[tbsa_0]),
        .sched_pick_addr_o(tbpa_0), .sched_pick_i(f_sched_dut[tbpa_0]),
        .rd_addr_o(dut_rd_addr), .rd_desc_i(dut_desc),
        .tmpl_addr_o(dut_taddr), .tmpl_en_o(dut_ten), .tmpl_i(dut_tmpl),
        .row_bank_i('0), .tmpl_bank_o(),
        .stats_clear_i(stats_clear), .stats_rd_addr_i(stat_addr),
        .tx_count_o(dut_txc), .tx_bytes_o(dut_txb),
        .m_tdata(dut_td), .m_tkeep(dut_tk), .m_tvalid(dut_tv), .m_tready(tready),
        .m_tlast(dut_tl), .m_tstampable(dut_tu)
    );

    // ---- stimulus knobs ---------------------------------------------------------
    int unsigned rng;
    function automatic int unsigned rnd();
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
        return rng;
    endfunction
    function automatic logic [63:0]  rnd64();  return {rnd(), rnd()}; endfunction
    function automatic logic [127:0] rnd128(); return {rnd(), rnd(), rnd(), rnd()}; endfunction
    function automatic logic [31:0] rnd_mask();
        int unsigned csel;
        csel = rnd() % 6;
        case (csel)
            0:       return 32'h0;
            1:       return 32'hFFFF_FFFF;
            2:       return 32'h0000_03FF;
            3:       return 32'hFFFF_0000;
            default: return rnd();
        endcase
    endfunction

    assign stats_clear = clr_q | (clr_on_last_q && ref_tv && ref_tl && tready);

    int          bp_mode;         // 0 always ready, 1 ~50%, 2 ~87%, 3 long stalls
    int unsigned bp_rng = 32'hC0FFEE11;
    int          stall;
    always_ff @(posedge clk) begin
        bp_rng ^= bp_rng << 13; bp_rng ^= bp_rng >> 17; bp_rng ^= bp_rng << 5;
        clr_q         <= rst_n && ((bp_rng[27:16] == 12'h5A5) && (bp_mode != 0));
        clr_on_last_q <= rst_n && ((bp_rng[15:10] == 6'h2B) && (bp_mode != 0));
        case (bp_mode)
            0:       tready <= 1'b1;
            1:       tready <= bp_rng[3];
            2:       tready <= (bp_rng[6:4] != 3'd0);
            default: begin
                if (stall > 0) begin tready <= 1'b0; stall <= stall - 1; end
                else begin
                    tready <= 1'b1;
                    if (bp_rng[12:8] == 5'd0) stall <= int'(bp_rng[19:14]);
                end
            end
        endcase
    end

    // ---- per-flow frame comparison -------------------------------------------------
    // Each generator's frames are folded, per slot, into one hash per frame
    // (every accepted beat's tdata + tkeep, and tstampable); the k-th hashes of a
    // slot must be equal. Kept as queues and compared as soon as both sides have
    // the frame.
    longint unsigned n_frames, n_beats, n_cycles, n_stamp;
    int unsigned     scen_mism;
    int unsigned     scen_frames;
    string           first_mism;

    logic [63:0] ref_fq [SLOTS][$];
    logic [63:0] dut_fq [SLOTS][$];
    int unsigned ref_n  [SLOTS];
    int unsigned dut_n  [SLOTS];
    int unsigned cmp_n  [SLOTS];
    logic [63:0] ref_h, dut_h;
    logic        ref_act_q, dut_act_q;
    // A frame of one or two beats (16 bytes or less) cannot come from the host --
    // it validates 60..1518 -- but the "wild lengths" scenarios produce them (a
    // length past 4095 wraps in the 12-bit length). After such a frame the next
    // launch of the slot can land before the pick pipeline has re-read the
    // slot's sequence / length state, so what it carries depends on launch
    // timing, in the old generator and the new one alike. Slots that emitted
    // one are left out of the frame comparison (and reported).
    logic [SLOTS-1:0] tiny;
    int unsigned      ref_nb, dut_nb;
    int unsigned      slot_mism [SLOTS];
    string            slot_first [SLOTS];

    function automatic logic [63:0] fold(input logic [63:0] h, input logic [63:0] d,
                                         input logic [7:0] k, input logic u);
        logic [63:0] x;
        x = h ^ d ^ {47'h0, u, k, 8'h5A};
        x = x * 64'h9E37_79B9_7F4A_7C15;
        return x ^ (x >> 29);
    endfunction

    // The new generator's TX counters against a count of what it emitted (same
    // rule as the RTL: a clear in the cycle a frame ends wins).
    logic [47:0] mdl_txc [SLOTS];
    logic [63:0] mdl_txb [SLOTS];
    int unsigned dut_fbytes;

    task automatic note(input string why);
        if (scen_mism == 0) first_mism = $sformatf("%s @%0t", why, $time);
        scen_mism = scen_mism + 1;
    endtask

    always_ff @(posedge clk) if (!rst_n) begin
        for (int s = 0; s < SLOTS; s++) begin
            ref_fq[s].delete(); dut_fq[s].delete();
            ref_n[s] <= 0; dut_n[s] <= 0; cmp_n[s] <= 0;
            ref_launched[s] <= 0; dut_launched[s] <= 0;
            mdl_txc[s] <= '0; mdl_txb[s] <= '0;
            slot_mism[s] = 0; slot_first[s] = "";
        end
        tiny <= '0; ref_nb <= 0; dut_nb <= 0;
        ref_h <= '0; dut_h <= '0; ref_act_q <= 1'b0; dut_act_q <= 1'b0; dut_fbytes <= 0;
    end else begin
        n_cycles <= n_cycles + 1;
        // launches (the cycle `active` rises, `sel` names the slot)
        ref_act_q <= u_ref.active;
        dut_act_q <= u_dut.active;
        if (u_ref.active && !ref_act_q) ref_launched[u_ref.sel] <= ref_launched[u_ref.sel] + 1;
        if (u_dut.active && !dut_act_q) dut_launched[u_dut.sel] <= dut_launched[u_dut.sel] + 1;
        // frames
        if (ref_tv && tready) begin
            automatic logic [63:0] h = fold(ref_h, ref_td, ref_tk, ref_tu);
            n_beats <= n_beats + 1;
            ref_nb <= ref_tl ? 0 : ref_nb + 1;
            if (ref_tl && ref_nb < 2) tiny[u_ref.sel] <= 1'b1;
            if (ref_tl) begin
                ref_fq[u_ref.sel].push_back(h);
                ref_n[u_ref.sel] <= ref_n[u_ref.sel] + 1;
                ref_h <= '0;
                n_frames    <= n_frames + 1;
                scen_frames <= scen_frames + 1;
                if (ref_tu) n_stamp <= n_stamp + 1;
            end else ref_h <= h;
        end
        if (dut_tv && tready) begin
            automatic logic [63:0] h = fold(dut_h, dut_td, dut_tk, dut_tu);
            automatic int unsigned nb = dut_fbytes + $countones(dut_tk);
            dut_nb <= dut_tl ? 0 : dut_nb + 1;
            if (dut_tl && dut_nb < 2) tiny[u_dut.sel] <= 1'b1;
            if (dut_tl) begin
                dut_fq[u_dut.sel].push_back(h);
                dut_n[u_dut.sel] <= dut_n[u_dut.sel] + 1;
                dut_h <= '0;
                dut_fbytes <= 0;
            end else begin
                dut_h <= h;
                dut_fbytes <= nb;
            end
        end
        for (int s = 0; s < SLOTS; s++)
            if (ref_fq[s].size() != 0 && dut_fq[s].size() != 0) begin
                automatic logic [63:0] a = ref_fq[s].pop_front();
                automatic logic [63:0] b = dut_fq[s].pop_front();
                if (a !== b) begin
                    if (slot_mism[s] == 0)
                        slot_first[s] = $sformatf("slot %0d frame #%0d differs @%0t", s, cmp_n[s], $time);
                    slot_mism[s] = slot_mism[s] + 1;
                end
                cmp_n[s] <= cmp_n[s] + 1;
            end
        // TX counters
        if (dut_txc !== mdl_txc[stat_addr] || dut_txb !== mdl_txb[stat_addr])
            note($sformatf("tx counters slot %0d: dut %0d/%0d, emitted %0d/%0d", stat_addr,
                           dut_txc, dut_txb, mdl_txc[stat_addr], mdl_txb[stat_addr]));
        if (stats_clear) begin
            for (int s = 0; s < SLOTS; s++) begin mdl_txc[s] <= '0; mdl_txb[s] <= '0; end
        end else if (dut_tv && dut_tl && tready) begin
            mdl_txc[u_dut.sel] <= mdl_txc[u_dut.sel] + 48'd1;
            mdl_txb[u_dut.sel] <= mdl_txb[u_dut.sel] + 64'(dut_fbytes + $countones(dut_tk));
        end
    end

    // ---- flow construction --------------------------------------------------------
    // mods: 0 static, 1 increment, 2 random, 3 independent random choice per field.
    function automatic logic [1:0] pick_mode(input int mods);
        return (mods == 3) ? 2'(rnd() % 3) : 2'(mods);
    endfunction

    function automatic pw_flow_row_t make_row(input int tmpl, input bit v6, input bit tcp,
                                              input bit vlan, input int encap, input bit outer_v6,
                                              input int mods, input bit wild);
        pw_flow_row_t r;
        int minl, lmin;
        int unsigned csel;
        r = '0;
        r.valid   = 1'b1;
        r.egress  = 4'd0;
        r.flow_id = rnd();
        r.src_mac = rnd64()[47:0];  r.dst_mac = rnd64()[47:0];
        r.vlan_en = vlan;           r.vlan_id = rnd()[11:0];
        r.src_ipv4 = rnd();         r.dst_ipv4 = rnd();
        r.udp_sp  = rnd()[15:0];    r.udp_dp  = rnd()[15:0];
        r.dscp    = {2'b00, rnd()[5:0]};
        r.ttl     = rnd()[7:0];
        r.is_v6   = v6;
        r.ipv6_src = rnd128();      r.ipv6_dst = rnd128();
        r.l4_proto  = tcp ? 8'd6 : 8'd17;
        r.tcp_flags = rnd()[7:0];
        r.frame_template = 2'(tmpl);
        r.l2_ethertype   = (rnd() & 1) ? rnd()[15:0] : 16'h0;
        r.encap_type = 2'(encap);
        r.outer_v6   = outer_v6;
        r.rx_tunneled = rnd()[0];
        r.outer_ttl  = rnd()[7:0];
        r.outer_dscp = {2'b00, rnd()[5:0]};
        r.outer_src_ipv4 = rnd();   r.outer_dst_ipv4 = rnd();
        r.outer_ipv6_src = rnd128(); r.outer_ipv6_dst = rnd128();
        r.inner_src_mac = rnd64()[47:0]; r.inner_dst_mac = rnd64()[47:0];
        // Modifiers. mods != 0 with full masks exercises every lane; mods == 3
        // draws mode and mask independently per field.
        r.sip_mod  = pick_mode(mods); r.dip_mod  = pick_mode(mods);
        r.sp_mod   = pick_mode(mods); r.dp_mod   = pick_mode(mods);
        r.smac_mod = pick_mode(mods); r.dmac_mod = pick_mode(mods);
        r.vlan_mod = pick_mode(mods);
        if (mods == 3) begin
            r.sip_mask = rnd_mask(); r.dip_mask = rnd_mask();
            r.sp_mask  = rnd_mask()[15:0]; r.dp_mask = rnd_mask()[15:0];
            r.smac_mask = {rnd_mask()[15:0], rnd_mask()};
            r.dmac_mask = {rnd_mask()[15:0], rnd_mask()};
            r.vlan_mask = {4'b0, rnd_mask()[11:0]};
            if (v6 && (rnd() & 1)) begin
                r.sip_mask_hi = {rnd_mask(), rnd_mask(), rnd_mask()};
                r.dip_mask_hi = {rnd_mask(), rnd_mask(), rnd_mask()};
            end
        end else begin
            r.sip_mask = 32'hFFFF_FFFF; r.dip_mask = 32'hFFFF_FFFF;
            r.sp_mask  = 16'hFFFF;      r.dp_mask  = 16'hFFFF;
            r.smac_mask = 48'hFFFF_FFFF_FFFF; r.dmac_mask = 48'hFFFF_FFFF_FFFF;
            r.vlan_mask = 16'h0FFF;
            if (v6) begin r.sip_mask_hi = '1; r.dip_mask_hi = '1; end
        end
        // Frame length sweep.
        minl = pw_frame_bytes(r, (tmpl == 0) ? 32 : 0);
        csel = rnd() % 8;
        case (csel)
            0:       lmin = 0;                              // sub-minimum: clamps to the floor
            1:       lmin = minl;                           // exactly the smallest frame
            2:       lmin = minl + int'(rnd() % 9);         // tkeep tails
            3:       lmin = 600 + int'(rnd() % 900);        // long frames
            default: lmin = 60 + int'(rnd() % 260);
        endcase
        r.frame_len_min  = 16'(lmin);
        r.frame_len_max  = 16'(lmin + ((rnd() & 3) == 0 ? 0 : int'(rnd() % 200)));
        r.frame_len_step = 16'(1 + rnd() % 61);
        if (wild) begin                                     // out-of-contract lengths
            csel = rnd() % 4;
            case (csel)
                0: begin r.frame_len_min = 16'd300; r.frame_len_max = 16'd100; end   // min > max
                1: begin r.frame_len_step = 16'h0; end
                2: begin r.frame_len_min = 16'(4096 + rnd() % 300); r.frame_len_max = r.frame_len_min + 16'd40; end
                default: begin r.frame_len_max = 16'hFFFF; r.frame_len_step = 16'h7001; end
            endcase
        end
        // Rate / burst.
        csel = rnd() % 6;
        case (csel)
            0:       r.tokens_fp = 32'h0100_0000;           // far above line rate
            1:       r.tokens_fp = 32'h0008_0000;           // 8 B/cycle = line rate
            2:       r.tokens_fp = 32'h0002_0000 + (rnd() & 32'h0001_FFFF);
            3:       r.tokens_fp = 32'h0000_4000 + (rnd() & 32'h0000_FFFF);   // rate-limited
            default: r.tokens_fp = 32'h0004_0000 + (rnd() & 32'h0007_FFFF);
        endcase
        begin
            automatic int cap_b = int'(r.frame_len_max) > minl ? int'(r.frame_len_max) : minl;
            if (int'(r.frame_len_min) > cap_b) cap_b = int'(r.frame_len_min);
            cap_b = cap_b * (1 + int'(rnd() % 3));          // burst_size 1 (strict spacing) .. 3
            r.burst = (cap_b > 65535) ? 16'hFFFF : 16'(cap_b);
        end
        return r;
    endfunction

    function automatic string row_str(input pw_flow_row_t r);
        return $sformatf("tmpl=%0d v%0d %s vlan=%0d encap=%0d/outer_v%0d mods(sip=%0d dip=%0d sp=%0d dp=%0d smac=%0d dmac=%0d vlan=%0d) len=%0d..%0d/%0d egress=%0d valid=%0d tok=%08x burst=%0d",
                         r.frame_template, r.is_v6 ? 6 : 4, (r.l4_proto == 8'd6) ? "tcp" : "udp",
                         r.vlan_en, r.encap_type, r.outer_v6 ? 6 : 4,
                         r.sip_mod, r.dip_mod, r.sp_mod, r.dp_mod, r.smac_mod, r.dmac_mod, r.vlan_mod,
                         r.frame_len_min, r.frame_len_max, r.frame_len_step, r.egress, r.valid,
                         r.tokens_fp, r.burst);
    endfunction

    // ---- checksum carry-boundary flows ----------------------------------------------
    // The new generator adds per-frame deltas to host-PRE-FOLDED base sums, the
    // old one summed every header word and folded once at the end. The two only
    // can differ where the running sum wraps (end-around carry), which a random
    // frame hits rarely -- so these flows tune one free 16-bit header word to
    // put the sum just below 0x10000 and let the swept frame length walk it
    // straight across the wrap.
    function automatic logic [15:0] fold16(input logic [31:0] x);
        logic [31:0] v;
        v = x;
        v = {16'b0, v[15:0]} + {16'b0, v[31:16]};
        v = {16'b0, v[15:0]} + {16'b0, v[31:16]};
        return v[15:0];
    endfunction
    // Value X such that fold16(rest + X) == target.
    function automatic logic [15:0] tune16(input logic [31:0] rest, input logic [15:0] target);
        logic [15:0] f;
        f = fold16(rest);
        return (f <= target) ? (target - f) : (target + 16'hFFFF - f);
    endfunction
    function automatic logic [31:0] sum_words128(input logic [127:0] a);
        logic [31:0] acc;
        acc = '0;
        for (int w = 0; w < 8; w++) acc += {16'b0, a[w*16 +: 16]};
        return acc;
    endfunction
    task automatic make_carry_rows();
        automatic pw_flow_row_t r;
        automatic int ovh;
        for (int s = 0; s < SLOTS; s++) begin stage[s] = '0; seq_preset[s] = '0; end
        // slot 0: inner IPv4 header checksum (v4 UDP, TEST), tuned via dst[15:0].
        r = make_row(0, 1'b0, 1'b0, 1'b0, 0, 1'b0, 0, 1'b0);
        ovh = pw_frame_bytes(r, 0);
        r.frame_len_min = 16'(ovh + 40); r.frame_len_max = 16'(ovh + 90); r.frame_len_step = 16'd1;
        r.dst_ipv4[15:0] = tune16(32'h4500 + {24'b0, r.dscp[5:0], 2'b00} + 32'h4000
                                  + {16'b0, r.ttl, 8'd17} + (20 + 8 + 40)
                                  + {16'b0, r.src_ipv4[31:16]} + {16'b0, r.src_ipv4[15:0]}
                                  + {16'b0, r.dst_ipv4[31:16]}, 16'hFFE8);
        r.tokens_fp = 32'h0100_0000; r.burst = 16'hFFFF;
        stage[0] = r;
        // slot 1: OUTER IPv4 header checksum (GRE in v4), tuned via outer dst[15:0].
        r = make_row(0, 1'b0, 1'b0, 1'b0, 2, 1'b0, 0, 1'b0);
        ovh = pw_frame_bytes(r, 0);
        r.frame_len_min = 16'(ovh + 40); r.frame_len_max = 16'(ovh + 90); r.frame_len_step = 16'd1;
        r.outer_dst_ipv4[15:0] = tune16(32'h4500 + {24'b0, r.outer_dscp[5:0], 2'b00} + 32'h4000
                                  + {16'b0, r.outer_ttl, 8'd47} + (20 + 4 + 20 + 8 + 40)
                                  + {16'b0, r.outer_src_ipv4[31:16]} + {16'b0, r.outer_src_ipv4[15:0]}
                                  + {16'b0, r.outer_dst_ipv4[31:16]}, 16'hFFE8);
        r.tokens_fp = 32'h0100_0000; r.burst = 16'hFFFF;
        stage[1] = r;
        // slot 2: partial L4 checksum (v6 UDP, L4RAW: length counted twice), tuned
        // via the destination port.
        r = make_row(1, 1'b1, 1'b0, 1'b0, 0, 1'b0, 0, 1'b0);
        ovh = pw_frame_bytes(r, 0);
        r.frame_len_min = 16'(ovh + 40); r.frame_len_max = 16'(ovh + 90); r.frame_len_step = 16'd1;
        r.udp_dp = tune16(32'd17 + 2 * (8 + 40) + sum_words128(r.ipv6_src) + sum_words128(r.ipv6_dst)
                          + {16'b0, r.udp_sp}, 16'hFFD0);
        r.tokens_fp = 32'h0100_0000; r.burst = 16'hFFFF;
        stage[2] = r;
    endtask

    // ---- scenario runner ------------------------------------------------------------
    string       bad_list [$];
    int unsigned n_scen, n_bad, n_vacuous, n_slotcfg;
    int unsigned cov_tmpl [4], cov_encap [4], cov_v6, cov_tcp, cov_vlan, cov_outer6;
    int unsigned cov_mode [3];

    // Per-slot frame counts are reported, not checked: the two generators pace
    // differently on purpose (the new one keeps the tokens a full bucket used
    // to drop while waiting), which sim/flow_sched_tb checks.
    int          max_cnt_diff;
    longint      cnt_short, cnt_extra, n_cmp_frames;
    int unsigned n_tiny_slots;

    pw_flow_row_t stage [SLOTS];
    logic [63:0]  seq_preset [SLOTS];

    function automatic logic [63:0] pick_seq();
        int unsigned csel;
        csel = rnd() % 8;
        case (csel)
            0, 1:    return 64'd0;
            2:       return 64'h0000_0000_0000_FFF0;      // 16-bit carry
            3:       return 64'h0000_0000_FFFF_FFF4;      // 32-bit carry
            4:       return 64'h0000_0000_0FFF_FFF8;      // bit-28 carry (v6 lane offsets)
            5:       return 64'h0000_FFFF_FFFF_FFF8;      // 48-bit carry
            6:       return {32'h0, rnd()};
            default: return rnd64();
        endcase
    endfunction

    task automatic run_scenario(input string name, input int cycles);
        automatic bit sched_bad = 1'b0;
        // reset with an empty table
        rst_n = 1'b0;
        for (int s = 0; s < SLOTS; s++) f_rows[s] = '0;
        repeat (4) @(posedge clk);
        #1;
        scen_mism = 0; scen_frames = 0; first_mism = "";
        rst_n = 1'b1;
        @(posedge clk); #1;
        // Preset both generators' sequence counters (identically), table still
        // empty so nothing is in the pipeline yet.
        for (int s = 0; s < SLOTS; s++) begin
            u_ref.sequence_q[s] = seq_preset[s];
            u_dut.sl_mem[s]     = {16'h0, seq_preset[s]};
            u_dut.sl_zero[s]    = 1'b0;
        end
        @(posedge clk); #1;
        for (int s = 0; s < SLOTS; s++) begin
            automatic logic ok;
            automatic logic [PW_FLOW_WROW_WORDS*32-1:0] wrow;
            automatic pw_flow_sched_t hs;
            f_rows[s] = stage[s];
            // The host builder must accept the flow and derive the SAME
            // scheduling descriptor the old RTL table computed.
            wrow = pw_sim_flow_wire_row(stage[s], ok);
            hs   = pw_flow_sched_unpack(pw_sim_desc_words(wrow), 1'b1);
            if (!ok || hs !== legacy_sched(stage[s])) begin
                sched_bad = 1'b1;
                $display("  [sched] %s slot %0d: host row %s (ok=%0d)", name, s,
                         ok ? "scheduling descriptor differs from legacy RTL" : "REFUSED by builder", ok);
            end
            n_slotcfg++;
            if (stage[s].valid && stage[s].egress == 4'd0) begin
                cov_tmpl[stage[s].frame_template]++;
                if (stage[s].frame_template < 2) cov_encap[stage[s].encap_type]++;
                if (stage[s].is_v6) cov_v6++;
                if (stage[s].l4_proto == 8'd6) cov_tcp++;
                if (stage[s].vlan_en) cov_vlan++;
                if (stage[s].encap_type != 0 && stage[s].outer_v6) cov_outer6++;
                cov_mode[stage[s].sip_mod]++;
            end
        end
        repeat (cycles) @(posedge clk);
        #1;
        n_scen++;
        if (scen_frames == 0) n_vacuous++;
        // Per-slot frame counts: both generators ran the same number of cycles.
        for (int s = 0; s < SLOTS; s++) begin
            automatic int d = int'(dut_n[s]) - int'(ref_n[s]);
            automatic int ad = (d < 0) ? -d : d;
            if (ad > max_cnt_diff) max_cnt_diff = ad;
            if (d < 0) cnt_short += longint'(-d); else cnt_extra += longint'(d);
            if (tiny[s]) begin n_tiny_slots++; continue; end
            n_cmp_frames += longint'(cmp_n[s]);
            if (slot_mism[s] != 0) begin
                if (scen_mism == 0) first_mism = slot_first[s];
                scen_mism = scen_mism + slot_mism[s];
            end
        end
        if (scen_mism != 0 || sched_bad) begin
            n_bad++;
            bad_list.push_back($sformatf("%s: %0d mismatches, first: %s", name, scen_mism, first_mism));
            for (int s = 0; s < SLOTS; s++)
                bad_list.push_back($sformatf("      slot %0d seq0=%016x %s", s, seq_preset[s], row_str(stage[s])));
        end
    endtask

    int n_random = 300;
    int seed     = 32'h1BADB002;

    initial begin
        automatic int k;
        void'($value$plusargs("scenarios=%d", n_random));
        void'($value$plusargs("seed=%d", seed));
        rng = (seed == 0) ? 32'h1 : seed;
        tready = 1'b1; clr_q = 1'b0; clr_on_last_q = 1'b0; stall = 0; bp_mode = 0;
        for (int s = 0; s < SLOTS; s++) begin f_rows[s] = '0; stage[s] = '0; seq_preset[s] = '0; end

        // ---- directed matrix ----------------------------------------------------
        // Every legal header shape x {static, increment, random}; packed 8 flows
        // per scenario so the round-robin / pacing is exercised at the same time.
        k = 0;
        for (int mods = 0; mods < 3; mods++)
          for (int tmpl = 0; tmpl < 4; tmpl++)
            for (int v6 = 0; v6 < 2; v6++)
              for (int tcp = 0; tcp < 2; tcp++)
                for (int vlan = 0; vlan < 2; vlan++)
                  for (int enc = 0; enc < 7; enc++) begin
                      // enc 0: none; 1..3: ipip/gre/etherip in v4; 4..6: same in v6.
                      automatic int  et = (enc == 0) ? 0 : ((enc - 1) % 3) + 1;
                      automatic bit  o6 = (enc >= 4);
                      if (tmpl >= 2 && enc != 0) continue;       // raw L2/L3 never carry encap
                      stage[k] = make_row(tmpl, v6[0], tcp[0], vlan[0], et, o6, mods, 1'b0);
                      seq_preset[k] = pick_seq();
                      k++;
                      if (k == SLOTS) begin
                          bp_mode = int'(rnd() % 4);
                          run_scenario($sformatf("directed#%0d(mods=%0d)", n_scen, mods), 6000);
                          k = 0;
                      end
                  end
        if (k != 0) begin
            for (int s = k; s < SLOTS; s++) stage[s] = '0;
            bp_mode = 0;
            run_scenario($sformatf("directed#%0d(tail)", n_scen), 6000);
        end

        // ---- single-flow line-rate priming (the 14.2 Mpps case) ---------------------
        // One 64-byte flow, burst = one frame, tokens far above line rate, no
        // backpressure: launches must stay back to back in both generators.
        for (int t = 0; t < 4; t++) begin
            for (int s = 0; s < SLOTS; s++) begin stage[s] = '0; seq_preset[s] = '0; end
            stage[3] = make_row(t == 3 ? 1 : 0, 1'b0, 1'b0, 1'b0, 0, 1'b0, t % 3, 1'b0);
            stage[3].frame_len_min = 16'd60; stage[3].frame_len_max = 16'd60; stage[3].frame_len_step = 16'd1;
            stage[3].tokens_fp = 32'h0100_0000;
            stage[3].burst = 16'(pw_frame_bytes(stage[3], t == 3 ? 0 : 32) > 60 ? pw_frame_bytes(stage[3], t == 3 ? 0 : 32) : 60);
            bp_mode = 0;
            run_scenario($sformatf("single-flow-linerate#%0d", t), 4000);
        end

        // ---- checksum end-around-carry boundaries -----------------------------------
        for (int t = 0; t < 4; t++) begin
            make_carry_rows();
            bp_mode = t;
            run_scenario($sformatf("csum-carry-boundary#%0d", t), 6000);
        end

        // ---- random ---------------------------------------------------------------------
        for (int n = 0; n < n_random; n++) begin
            automatic bit wild = ((rnd() % 16) == 0);
            for (int s = 0; s < SLOTS; s++) begin
                automatic int  tmpl = ((rnd() % 5) < 2) ? 0 : int'(rnd() % 4);
                automatic int  et   = (tmpl < 2 && (rnd() & 1)) ? 1 + int'(rnd() % 3) : 0;
                stage[s] = make_row(tmpl, rnd()[0], rnd()[1], rnd()[2], et, rnd()[3], 3, wild);
                seq_preset[s] = pick_seq();
                // Some slots belong to the other port, some are disabled.
                if (s != 0 && (rnd() % 8) == 0) stage[s].egress = 4'd1;
                if (s != 0 && (rnd() % 8) == 0) stage[s].valid  = 1'b0;
            end
            // Sometimes only a couple of flows are active (exposes idle gaps).
            if ((rnd() % 4) == 0)
                for (int s = 2; s < SLOTS; s++) stage[s].valid = 1'b0;
            bp_mode = int'(rnd() % 4);
            run_scenario($sformatf("random#%0d(seed=%0d%s)", n, seed, wild ? ",wild-lengths" : ""), 3000);
        end

        // ---- report ---------------------------------------------------------------------
        $display("");
        $display("flow_gen equivalence: %0d scenarios (%0d slot configs), %0d frames / %0d beats / %0d cycles compared",
                 n_scen, n_slotcfg, n_frames, n_beats, n_cycles);
        $display("  coverage (valid egress-0 slots): tmpl TEST=%0d L4RAW=%0d L3RAW=%0d L2RAW=%0d | encap none=%0d ipip=%0d gre=%0d etherip=%0d (outer v6=%0d)",
                 cov_tmpl[0], cov_tmpl[1], cov_tmpl[2], cov_tmpl[3],
                 cov_encap[0], cov_encap[1], cov_encap[2], cov_encap[3], cov_outer6);
        $display("  v6=%0d tcp=%0d vlan=%0d | addr modifier static=%0d increment=%0d random=%0d | stampable frames=%0d",
                 cov_v6, cov_tcp, cov_vlan, cov_mode[0], cov_mode[1], cov_mode[2], n_stamp);
        $display("  %0d frames compared per flow; per-slot frame count dut vs ref: max |diff| %0d, total short %0d, extra %0d",
                 n_cmp_frames, max_cnt_diff, cnt_short, cnt_extra);
        $display("  %0d slot(s) left out of the comparison: they emitted a frame of 16 bytes or less (not a host-legal length)",
                 n_tiny_slots);
        if (n_vacuous != 0) $display("  NOTE: %0d scenario(s) emitted no frame", n_vacuous);
        if (n_bad != 0) begin
            $display("MISMATCHING CONFIGURATIONS (%0d scenario(s)):", n_bad);
            foreach (bad_list[i]) $display("  %s", bad_list[i]);
            $fatal(1, "tb_flow_gen_equiv: %0d scenario(s) differ between old and new generator", n_bad);
        end
        if (n_frames < 10000 || n_cmp_frames < 10000 || n_vacuous != 0)
            $fatal(1, "tb_flow_gen_equiv: comparison was (partly) vacuous");
        $display("PASS tb_flow_gen_equiv: old and new generator emit identical frames per flow");
        $finish;
    end
endmodule

`default_nettype wire
