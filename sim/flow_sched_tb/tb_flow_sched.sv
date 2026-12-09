// Scheduler testbench for pw_flow_gen_multi: pacing, rates and bursts of the
// RAM-based scheduler, next to the frozen flip-flop scheduler it replaced.
//
//   u_ref : sim/ref/pw_flow_gen_multi_sref.sv -- every slot's token bucket in
//           flip-flops, accruing every cycle (the generator before the change).
//   u_dut : rtl/phase3/pw_flow_gen_multi.sv   -- buckets evaluated lazily out of
//           RAM by a scan, plus HOT per-cycle units for recently launched slots.
//
// Frame CONTENTS are compared by sim/flow_gen_equiv_tb. Here only WHEN each
// slot launches is recorded, for both, and checked:
//
//   * a single flow is paced to the cycle exactly as before (same launch
//     intervals), at line rate and when rate limited;
//   * every launch conforms to the flow's token bucket: a TB-side bucket of
//     depth cap + (one scan period of accrual, under one frame) filled at the
//     configured rate must hold the frame's cost (so a flow never exceeds its
//     rate);
//   * a flow that waited behind other traffic sends no more than burst_size
//     frames back to back;
//   * with many flows, each flow gets its configured rate (compared with the
//     nominal count and with the old scheduler's count);
//   * a saturated port is shared round-robin and carries what it did before;
//   * a row that is invalidated stops, and resumes with the next sequence
//     number when it comes back;
//   * a flow slower than the stamp range keeps its rate (stamps are re-based).

`default_nettype none

module tb_flow_sched;
    import pw_axis_pkg::*;
    import pw_flow_sim_pkg::*;

    localparam int SLOTS = 128;
    localparam int SW    = $clog2(SLOTS);
    localparam int HOT   = 16;
    // worst-flow shortfall allowed in 3b, 1/100 %: 1.73% with the scan period equal
    // to the number of flows; 1.76% when blocks of other ports' slots cost a cycle
    localparam int SHORT_3B = 174;

    logic clk = 1'b0;
    logic rst_n = 1'b0;
    always #5 clk = ~clk;

    logic [63:0] ts = 64'h1;
    always_ff @(posedge clk) ts <= ts + 64'd1;

    pw_flow_row_t   f_rows  [SLOTS];
    pw_flow_sched_t f_sched [SLOTS];

    // Table: the wire rows the host builder makes of f_rows, rebuilt only when a
    // row changes (sync_rows), and read like the real table (registered).
    // f_rows carries the token rate in Q16.16 bytes/cycle, which is what the
    // reference reads; the device under test reads Q8.24, i.e. 256 times the
    // number for the same rate (wrow / f_sched are its view).
    logic [PW_FLOW_WROW_WORDS*32-1:0] wrow     [SLOTS];
    logic [PW_FLOW_WROW_WORDS*32-1:0] wrow_ref [SLOTS];
    pw_flow_sched_t                   f_sched_ref [SLOTS];
    task automatic sync_rows();
        for (int s = 0; s < SLOTS; s++) begin
            automatic logic ok;
            automatic pw_flow_row_t d = f_rows[s];
            d.tokens_fp    = (|f_rows[s].tokens_fp[31:24]) ? 32'hFFFF_FFFF : {f_rows[s].tokens_fp[23:0], 8'h00};
            wrow[s]        = pw_sim_flow_wire_row(d, ok);
            f_sched[s]     = pw_flow_sched_unpack(pw_sim_desc_words(wrow[s]), ok);
            wrow_ref[s]    = pw_sim_flow_wire_row(f_rows[s], ok);
            f_sched_ref[s] = pw_flow_sched_unpack(pw_sim_desc_words(wrow_ref[s]), ok);
        end
    endtask

    // ---- reference ---------------------------------------------------------------
    logic [SW-1:0] ref_rd_addr;  pw_flow_desc_t ref_desc;
    logic [SW+PW_FLOW_BEAT_AW-1:0] ref_taddr;  logic ref_ten;  pw_flow_tmpl_t ref_tmpl;
    logic [SW-1:0] dut_rd_addr;  pw_flow_desc_t dut_desc;
    logic [SW+PW_FLOW_BEAT_AW-1:0] dut_taddr;  logic dut_ten;  pw_flow_tmpl_t dut_tmpl;
    always_ff @(posedge clk) begin
        ref_desc <= pw_flow_desc_unpack(pw_sim_desc_words(wrow_ref[ref_rd_addr]));
        dut_desc <= pw_flow_desc_unpack(pw_sim_desc_words(wrow[dut_rd_addr]));
        if (ref_ten) ref_tmpl <= pw_sim_tmpl_beat(wrow_ref[ref_taddr[PW_FLOW_BEAT_AW +: SW]],
                                                  int'(ref_taddr[PW_FLOW_BEAT_AW-1:0]));
        if (dut_ten) dut_tmpl <= pw_sim_tmpl_beat(wrow[dut_taddr[PW_FLOW_BEAT_AW +: SW]],
                                                  int'(dut_taddr[PW_FLOW_BEAT_AW-1:0]));
    end
    logic ref_tv, ref_tl;
    pw_flow_gen_multi_sref #(.EGRESS_PORT(0), .NUM_SLOTS(SLOTS)) u_ref (
        .clk(clk), .rst_n(rst_n), .timestamp_i(ts),
        .flow_sched_i(f_sched_ref), .rd_addr_o(ref_rd_addr), .rd_desc_i(ref_desc),
        .tmpl_addr_o(ref_taddr), .tmpl_en_o(ref_ten), .tmpl_i(ref_tmpl),
        .row_bank_i('0), .tmpl_bank_o(),
        .stats_clear_i(1'b0), .stats_rd_addr_i('0), .tx_count_o(), .tx_bytes_o(),
        .m_tdata(), .m_tkeep(), .m_tvalid(ref_tv), .m_tready(1'b1),
        .m_tlast(ref_tl), .m_tstampable()
    );

    // ---- device under test -----------------------------------------------------------
    logic dut_tv, dut_tl;
    logic [SW-1:0] tbsa_0, tbpa_0;
    logic [SLOTS-1:0] tbm_0;
    always_comb for (int s = 0; s < SLOTS; s++) tbm_0[s] = f_sched[s].valid && (f_sched[s].egress == 4'd0);
    pw_flow_gen_multi #(.EGRESS_PORT(0), .NUM_SLOTS(SLOTS), .HOT(HOT)) u_dut (
        .clk(clk), .rst_n(rst_n), .timestamp_i(ts),
        .mine_i(tbm_0), .sched_scan_addr_o(tbsa_0), .sched_scan_i(f_sched[tbsa_0]),
        .sched_pick_addr_o(tbpa_0), .sched_pick_i(f_sched[tbpa_0]),
        .rd_addr_o(dut_rd_addr), .rd_desc_i(dut_desc),
        .tmpl_addr_o(dut_taddr), .tmpl_en_o(dut_ten), .tmpl_i(dut_tmpl),
        .row_bank_i('0), .tmpl_bank_o(),
        .stats_clear_i(1'b0), .stats_rd_addr_i('0), .tx_count_o(), .tx_bytes_o(),
        .m_tdata(), .m_tkeep(), .m_tvalid(dut_tv), .m_tready(1'b1),
        .m_tlast(dut_tl), .m_tstampable()
    );

    // ---- launch recording + bucket conformance -------------------------------------------
    longint unsigned cyc;
    int unsigned ref_n [SLOTS];
    int unsigned dut_n [SLOTS];
    longint unsigned ref_t [SLOTS][$];       // launch cycle of each frame
    longint unsigned dut_t [SLOTS][$];
    logic ref_act_q, dut_act_q;
    logic [63:0] dut_seq_last [SLOTS];
    logic        dut_seq_seen [SLOTS];
    int unsigned n_seq_bad;

    // TB bucket per slot (Q16.16, lazily evaluated), for the DUT's launches.
    // LAT covers the cycles between the bucket test inside the generator and
    // the cycle the launch is seen here.
    localparam int LAT = 8;
    longint unsigned bk_lvl [SLOTS];
    longint unsigned bk_t   [SLOTS];
    logic            bk_on  [SLOTS];
    int unsigned     n_conf_bad;
    string           first_conf;

    always_ff @(posedge clk) if (!rst_n) begin
        cyc <= 0; ref_act_q <= 1'b0; dut_act_q <= 1'b0; n_seq_bad <= 0;
        for (int s = 0; s < SLOTS; s++) begin
            ref_n[s] <= 0; dut_n[s] <= 0; ref_t[s].delete(); dut_t[s].delete();
            bk_on[s] <= 1'b0; bk_lvl[s] <= 0; bk_t[s] <= 0;
            dut_seq_seen[s] <= 1'b0;
        end
    end else begin
        cyc <= cyc + 1;
        ref_act_q <= u_ref.active;
        dut_act_q <= u_dut.active;
        // A slot's TB bucket starts (empty) when its row becomes valid for this
        // port, and is forgotten when the row goes away.
        for (int s = 0; s < SLOTS; s++) begin
            automatic logic m = f_sched[s].valid && (f_sched[s].egress == 4'd0);
            if (m && !bk_on[s]) begin bk_on[s] <= 1'b1; bk_lvl[s] <= 0; bk_t[s] <= cyc; end
            if (!m) bk_on[s] <= 1'b0;
        end
        if (u_ref.active && !ref_act_q) begin
            ref_n[u_ref.sel] <= ref_n[u_ref.sel] + 1;
            ref_t[u_ref.sel].push_back(cyc);
        end
        if (u_dut.active && !dut_act_q) begin
            automatic int s = int'(u_dut.sel);
            // Q.24 bytes: rate per cycle, one frame, bucket depth (cap plus an
            // allowance of one scan period of accrual, at most half a frame)
            automatic longint unsigned r    = longint'(f_sched[s].tokens_fp);
            automatic longint unsigned cost = longint'(f_sched[s].cost[31:16]) << 24;
            automatic longint unsigned slk  = (r * SLOTS > cost / 2) ? cost / 2 : r * SLOTS;
            automatic longint unsigned capS = (longint'(f_sched[s].cap[31:16]) << 24) + slk;
            automatic longint unsigned lvl  = bk_lvl[s] + r * (cyc - bk_t[s]);
            if (lvl > capS) lvl = capS;
            dut_n[s] <= dut_n[s] + 1;
            dut_t[s].push_back(cyc);
            if (!bk_on[s] || lvl + r * LAT < cost) begin
                if (n_conf_bad == 0)
                    first_conf = $sformatf("slot %0d launch #%0d at cycle %0d: bucket %0d < cost %0d",
                                           s, dut_n[s], cyc, lvl, cost);
                n_conf_bad <= n_conf_bad + 1;
                bk_lvl[s] <= 0;
            end else begin
                bk_lvl[s] <= (lvl >= cost) ? lvl - cost : 0;
            end
            bk_t[s] <= cyc;
            // sequence numbers of a slot are consecutive
            if (dut_seq_seen[s] && u_dut.seq_f !== dut_seq_last[s] + 64'd1) n_seq_bad <= n_seq_bad + 1;
            dut_seq_last[s] <= u_dut.seq_f;
            dut_seq_seen[s] <= 1'b1;
        end
    end

    // ---- helpers ----------------------------------------------------------------------
    int errors = 0;
    task automatic check(input string what, input bit ok, input string detail);
        if (ok) $display("[ ok ] %s  %s", what, detail);
        else begin $display("[FAIL] %s  %s", what, detail); errors++; end
    endtask

    int unsigned rng = 32'h5EED_1234;
    function automatic int unsigned rnd();
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
        return rng;
    endfunction

    // A plain IPv4/UDP flow. tmpl 1 (L4RAW) has no test header, so len 60 is a
    // true 64-byte wire frame; `burst` is in frames.
    function automatic pw_flow_row_t mk(input int tmpl, input int len, input logic [31:0] tok,
                                        input int burst);
        pw_flow_row_t r;
        int cost_b;
        r = '0;
        r.valid = 1'b1; r.egress = 4'd0;
        r.frame_template = 2'(tmpl);
        r.src_mac = 48'h02_00_00_00_00_01; r.dst_mac = 48'h02_00_00_00_00_02;
        r.src_ipv4 = 32'hC000_0201; r.dst_ipv4 = 32'hC000_0202;
        r.udp_sp = 16'd49152; r.udp_dp = 16'd50001;
        r.ttl = 8'd64; r.l4_proto = 8'd17;
        r.frame_len_min = 16'(len); r.frame_len_max = 16'(len); r.frame_len_step = 16'd1;
        r.tokens_fp = tok;
        cost_b = pw_frame_bytes(r, (tmpl == 0) ? 32 : 0);
        if (len > cost_b) cost_b = len;
        r.burst = 16'(burst * cost_b);
        return r;
    endfunction

    task automatic clear_rows();
        for (int s = 0; s < SLOTS; s++) f_rows[s] = '0;
    endtask
    task automatic restart();
        rst_n = 1'b0;
        clear_rows();
        sync_rows();
        repeat (4) @(posedge clk);
        #1 rst_n = 1'b1;
        n_conf_bad = 0; first_conf = "";
        @(posedge clk); #1;
    endtask
    task automatic run(input int cycles);
        sync_rows();
        repeat (cycles) @(posedge clk);
        #1;
    endtask

    // Nominal frames of slot s in `cycles` cycles.
    function automatic longint nominal(input int s, input longint cycles);
        return (longint'(f_sched[s].tokens_fp) * cycles) / (longint'(f_sched[s].cost[31:16]) << 24);
    endfunction

    // ---- scenarios --------------------------------------------------------------------
    initial begin
        clear_rows();
        sync_rows();

        // ---- 1. one flow, burst 1: paced at its configured rate ----------------------
        // Rates from far above line rate down to a frame every ~4000 cycles, 64-byte
        // and larger frames. Above line rate the flow launches as fast as the
        // pipeline allows, as before (same count as the old scheduler). Below
        // it, every interval between launches is the nominal period (cost / rate
        // cycles) rounded down or up and the frame count is the nominal one, so
        // the rate is the configured one --
        // the old scheduler, whose bucket was exactly one frame deep, dropped
        // what accrued between "full" and the launch and ran a few cycles per
        // frame slow.
        begin
            automatic logic [31:0] toks [8] = '{32'h0100_0000, 32'h0006_1A80, 32'h0005_B6DB, 32'h0003_0000,
                                                32'h0001_2345, 32'h0000_4000, 32'h0000_0D00, 32'h0000_0400};
            automatic int lens [3] = '{60, 128, 1514};
            automatic int n_cmp = 0, n_bad = 0, n_runs = 0, n_fast = 0;
            automatic longint old_short = 0, old_frames = 0;
            automatic string first = "";
            for (int ti = 0; ti < 8; ti++)
                for (int li = 0; li < 3; li++) begin
                    automatic int s = 5 + ((ti * 3 + li) * 11) % (SLOTS - 5);
                    automatic int nr, nd;
                    automatic real per;
                    restart();
                    f_rows[s] = mk((li == 0) ? 1 : 0, lens[li], toks[ti], 1);
                    run(60000);
                    nr = ref_t[s].size(); nd = dut_t[s].size();
                    per = real'(longint'(f_sched[s].cost[31:16]) << 24) / real'(f_sched[s].tokens_fp);
                    n_runs++;
                    // a frame takes ceil(len / 8) cycles and the next can start one cycle later
                    if (per < real'((lens[li] + 7) / 8 + 1)) begin
                        // faster than the port: launch-limited, as before. The scan
                        // looks for the slot a block of eight at a time, so the first
                        // frame can leave up to one cycle per block later.
                        n_fast++;
                        if ((nr > nd ? nr - nd : nd - nr) > 4) begin
                            n_bad++;
                            if (first == "") first = $sformatf("tok=%h len=%0d: %0d vs %0d frames", toks[ti], lens[li], nr, nd);
                        end
                    end else begin
                        automatic longint lo = longint'($floor(per)), hi = longint'($ceil(per));
                        automatic longint nom = longint'(60000.0 / per);
                        // counted from the first frame: the scan finds the slot a block
                        // of eight at a time, so the start is checked on its own below
                        automatic longint t0   = (nd > 0) ? longint'(dut_t[s][0]) : 60000;
                        automatic longint nom1 = longint'((60000.0 - real'(t0)) / per) + 1;
                        for (int i = 3; i < nd; i++) begin
                            automatic longint id = dut_t[s][i] - dut_t[s][i-1];
                            n_cmp++;
                            if (id < lo || id > hi) begin
                                n_bad++;
                                if (first == "")
                                    first = $sformatf("tok=%h len=%0d frame %0d: interval %0d, nominal period %0.2f",
                                                      toks[ti], lens[li], i, id, per);
                            end
                        end
                        if (nd < nom1 - 2 || nd > nom1 + 1) begin
                            n_bad++;
                            if (first == "") first = $sformatf("tok=%h len=%0d: %0d frames, nominal %0d from the first at cycle %0d",
                                                               toks[ti], lens[li], nd, nom1, t0);
                        end
                        // one frame's worth of tokens, then the scan has to come round
                        // to the slot again (a pass over the blocks, twice at worst)
                        if (real'(t0) > per + real'(2 * (SLOTS / 8) + 24)) begin
                            n_bad++;
                            if (first == "") first = $sformatf("tok=%h len=%0d: first frame at cycle %0d, period %0.2f", toks[ti], lens[li], t0, per);
                        end
                        old_short  += nom - nr;
                        old_frames += nom;
                    end
                end
            check("single flow, burst 1: nominal frame count, every interval the nominal period rounded down or up",
                  n_bad == 0 && n_cmp > 5000,
                  $sformatf("(%0d runs, %0d above line rate; %0d intervals checked, %0d outside; the old scheduler sent %0d of %0d nominal frames fewer) %s",
                            n_runs, n_fast, n_cmp, n_bad, old_short, old_frames, first));
            check("single flow: bucket conformance", n_conf_bad == 0, first_conf);
        end

        // ---- 2. one flow, larger bursts: same rate, bursts within burst_size -----------
        begin
            automatic int n_bad = 0;
            automatic string detail = "";
            for (int b = 2; b <= 16; b = b * 2)
                for (int ti = 0; ti < 3; ti++) begin
                    automatic logic [31:0] tok = (ti == 0) ? 32'h0003_0000 : (ti == 1) ? 32'h0000_5555 : 32'h0000_0789;
                    automatic int s = 17 + b + ti;
                    automatic int d;
                    restart();
                    f_rows[s] = mk(0, 200, tok, b);
                    run(120000);
                    d = int'(dut_n[s]) - int'(ref_n[s]);
                    if (d > 1 || d < -1 || n_conf_bad != 0) begin
                        n_bad++;
                        if (detail == "") detail = $sformatf("burst %0d tok %h: ref %0d dut %0d frames, %0d bucket violations (%s)",
                                                             b, tok, ref_n[s], dut_n[s], n_conf_bad, first_conf);
                    end
                end
            check("single flow, burst 2..16: frame count within 1 of the old scheduler, bucket respected",
                  n_bad == 0, detail);
        end

        // ---- 3. many flows, port not saturated: every flow gets its rate ---------------
        // N flows with random rates and frame sizes, total load about half the port.
        // Per flow: never more than nominal + burst + 1 frames, and never fewer than
        // the old scheduler sent, less 2. (Both lose the tokens a flow accrues while
        // it sits at a full bucket -- waiting for the port, or in the launch
        // pipeline -- so both run a little under nominal; the totals are shown.)
        begin
            automatic int ns [3] = '{8, 40, 128};
            for (int ni = 0; ni < 3; ni++) begin
                automatic int N = ns[ni];
                automatic longint T = 400000;
                automatic int n_bad = 0;
                automatic longint tot_nom = 0, tot_ref = 0, tot_dut = 0;
                automatic int worst = 0, worst_ref = 0;
                automatic string detail = "";
                restart();
                for (int i = 0; i < N; i++) begin
                    automatic int s    = (N == SLOTS) ? i : (i * 3 + 1) % SLOTS;
                    automatic int len  = 60 + int'(rnd() % 400);
                    // share of the port: random in [0.25, 1.75] / (2N)  ->  ~50% in total
                    automatic longint share_q16 = (65536 * (25 + longint'(rnd() % 151))) / (100 * 2 * N);
                    // tokens/cycle (Q16.16 bytes) for that share of 8 bytes/cycle
                    automatic longint tok = (8 * share_q16 * (len + 0)) / (len + 20);
                    f_rows[s] = mk(1, len, 32'(tok), 1 + int'(rnd() % 3));
                end
                run(int'(T));
                for (int s = 0; s < SLOTS; s++) if (f_sched[s].valid) begin
                    automatic longint nom = nominal(s, T);
                    automatic int bfr = int'(f_sched[s].cap / f_sched[s].cost);
                    automatic int d   = int'(longint'(dut_n[s]) - nom);
                    automatic int dr  = int'(longint'(ref_n[s]) - nom);
                    tot_nom += nom; tot_ref += longint'(ref_n[s]); tot_dut += longint'(dut_n[s]);
                    if (-d > worst) worst = -d;
                    if (-dr > worst_ref) worst_ref = -dr;
                    if (int'(dut_n[s]) < int'(ref_n[s]) - 2 || d > 1 + bfr) begin
                        n_bad++;
                        if (detail == "") detail = $sformatf("slot %0d: nominal %0d, dut %0d (ref %0d)", s, nom, dut_n[s], ref_n[s]);
                    end
                end
                check($sformatf("%0d flows at ~50%% load: no flow above nominal+burst+1, none more than 2 below the old scheduler", N),
                      n_bad == 0 && n_conf_bad == 0,
                      $sformatf("(frames nominal %0d, new %0d, old %0d; worst shortfall new %0d, old %0d; bucket violations %0d) %s %s",
                                tot_nom, tot_dut, tot_ref, worst, worst_ref, n_conf_bad, detail, first_conf));
            end
        end

        // ---- 3b. half the slots at 80% load, burst 1 ------------------------------------
        // 64 flows of mixed length and rate in slots 64..127 (the other half of the table
        // belongs to the other port), 80% of the port in total. With burst_size 1
        // whatever accrues while a full bucket waits is dropped, so the flows fall
        // short of nominal; how far depends on how soon the scan comes round.
        begin
            localparam longint T = 2000000;
            automatic longint tot_nom = 0, tot_ref = 0, tot_dut = 0;
            automatic int worst_pm = 0;
            restart();
            for (int i = 0; i < 64; i++) begin
                automatic int len = 60 + int'(rnd() % 400);
                // share of the port: random in [0.25, 1.75] x 0.8 / 64
                automatic longint share_q16 = (65536 * 8 * (25 + longint'(rnd() % 151))) / (100 * 10 * 64);
                f_rows[64 + i] = mk(1, len, 32'((8 * share_q16 * len) / (len + 20)), 1);
            end
            run(int'(T));
            for (int s = 0; s < SLOTS; s++) if (f_sched[s].valid) begin
                automatic longint nom = nominal(s, T);
                automatic int pm = int'(((nom - longint'(dut_n[s])) * 10000) / nom);
                tot_nom += nom; tot_ref += longint'(ref_n[s]); tot_dut += longint'(dut_n[s]);
                if (pm > worst_pm) worst_pm = pm;
            end
            check("64 flows in half the table at 80% load, burst 1: shortfall from nominal",
                  worst_pm <= SHORT_3B && tot_dut <= tot_nom + 64 && n_conf_bad == 0,
                  $sformatf("(frames nominal %0d, new %0d, old %0d; total shortfall %0d.%02d%%, worst flow %0d.%02d%%; bucket violations %0d)",
                            tot_nom, tot_dut, tot_ref, ((tot_nom - tot_dut) * 10000 / tot_nom) / 100, ((tot_nom - tot_dut) * 10000 / tot_nom) % 100,
                            worst_pm / 100, worst_pm % 100, n_conf_bad));
        end

        // ---- 4. saturated port: round-robin share, same throughput ----------------------
        begin
            automatic int ns [2] = '{12, 128};
            for (int ni = 0; ni < 2; ni++) begin
                automatic int N = ns[ni];
                automatic longint tot_ref = 0, tot_dut = 0;
                automatic int mn = 1 << 30, mx = 0, rmn = 1 << 30, rmx = 0;
                restart();
                // every flow asks for 3x its fair share of the port
                for (int i = 0; i < N; i++)
                    f_rows[(i * 5 + 2) % SLOTS] = mk(1, 60, 32'((3 * 8 * 65536) / N), 1);
                run(300000);
                for (int s = 0; s < SLOTS; s++) if (f_sched[s].valid) begin
                    tot_ref += longint'(ref_n[s]); tot_dut += longint'(dut_n[s]);
                    if (int'(dut_n[s]) < mn) mn = int'(dut_n[s]);
                    if (int'(dut_n[s]) > mx) mx = int'(dut_n[s]);
                    if (int'(ref_n[s]) < rmn) rmn = int'(ref_n[s]);
                    if (int'(ref_n[s]) > rmx) rmx = int'(ref_n[s]);
                end
                check($sformatf("%0d flows saturating the port: throughput as before, shared round-robin", N),
                      tot_dut * 1000 >= tot_ref * 998 && (mx - mn) <= (rmx - rmn) + 2 && n_conf_bad == 0,
                      $sformatf("(frames new %0d, old %0d; per flow new %0d..%0d, old %0d..%0d; bucket violations %0d) %s",
                                tot_dut, tot_ref, mn, mx, rmn, rmx, n_conf_bad, first_conf));
            end
        end

        // ---- 5. more fast flows than HOT units, plus slow ones --------------------------
        // FAST flows each faster than one frame per scan period, next to 100 slow
        // ones. The fast flows must not do worse than under the old scheduler
        // (both run under nominal here: burst 1, and the port is busy).
        begin
            // Twice: the fast flows 9 slots apart, and 8 apart. The second guards
            // against tying HOT units to slot numbers: with units that a slot may
            // use chosen by slot number modulo 8 (two per set), four fast flows
            // 8 slots apart ran 39.5% under nominal.
            automatic int fasts [3] = '{4, 8, 12};
            for (int fi = 0; fi < 6; fi++) begin
                automatic int F  = fasts[fi % 3];
                automatic int ST = (fi < 3) ? 9 : 8;
                automatic longint T = 400000;
                automatic longint tot_nom = 0, tot_ref = 0, tot_dut = 0;
                automatic int worst_pm = 0, worst_ref_pm = 0;
                restart();
                // fast: together 60% of the port; slow: 100 flows, together 5%
                for (int i = 0; i < F; i++)
                    f_rows[i * ST + 3] = mk(1, 60, 32'((6 * 8 * 65536 * 60) / (10 * F * 80)), 1);
                for (int i = 0; i < 100; i++)
                    f_rows[(i * 9 + 4) % SLOTS].valid |= 1'b0;
                for (int i = 0, k = 0; k < 100 && i < SLOTS; i++)
                    if (!f_rows[i].valid) begin
                        f_rows[i] = mk(1, 60, 32'((5 * 8 * 65536 * 60) / (100 * 100 * 80)), 1);
                        k++;
                    end
                run(int'(T));
                for (int i = 0; i < F; i++) begin
                    automatic int s = i * ST + 3;
                    automatic longint nom = nominal(s, T);
                    automatic int pm  = int'(((nom - longint'(dut_n[s])) * 1000) / nom);
                    automatic int pmr = int'(((nom - longint'(ref_n[s])) * 1000) / nom);
                    tot_nom += nom; tot_ref += longint'(ref_n[s]); tot_dut += longint'(dut_n[s]);
                    if (pm > worst_pm) worst_pm = pm;
                    if (pmr > worst_ref_pm) worst_ref_pm = pmr;
                end
                check($sformatf("%0d fast flows %0d slots apart (60%% of the port) + 100 slow flows: fast flows keep their rate", F, ST),
                      worst_pm <= worst_ref_pm + 5 && tot_dut * 1000 >= tot_ref * 998 && n_conf_bad == 0,
                      $sformatf("(fast frames nominal %0d, new %0d, old %0d; worst fast-flow shortfall new %0d.%0d%%, old %0d.%0d%%; bucket violations %0d) %s",
                                tot_nom, tot_dut, tot_ref, worst_pm / 10, worst_pm % 10, worst_ref_pm / 10, worst_ref_pm % 10,
                                n_conf_bad, first_conf));
            end
        end

        // ---- 5b. bursts after waiting behind other traffic ----------------------------
        // One 128-byte flow at 450 kpps with burst_size b, and 31 flows of 1518-byte
        // frames at 1 kpps each: while a long frame holds the port the target's
        // bucket fills, and when the port frees it sends what it holds. The longest
        // run of target frames less than 1.5 frame times apart must not exceed what a
        // full bucket holds (nor what the old scheduler does, if that is more).
        begin
            automatic int bs [3] = '{1, 4, 16};
            automatic string detail = "";
            automatic int n_bad = 0;
            for (int bi = 0; bi < 3; bi++) begin
                automatic int b = bs[bi];
                automatic int s = 40;
                automatic int run_d = 1, run_r = 1, mx_d = 1, mx_r = 1;
                automatic longint min_d = 1 << 30, min_r = 1 << 30;
                automatic int lim;
                restart();
                // 450 kpps of 128 B: tokens = 128 * 65536 * 450e3 / 156.25e6
                f_rows[s] = mk(0, 128, 32'd24159, b);
                for (int i = 0; i < 31; i++)
                    f_rows[(i < s) ? i : i + 1] = mk(0, 1514, 32'd635, 1);
                run(1500000);
                for (int i = 1; i < dut_t[s].size(); i++) begin
                    automatic longint g = dut_t[s][i] - dut_t[s][i-1];
                    if (g < min_d) min_d = g;
                    run_d = (g < 24) ? run_d + 1 : 1;
                    if (run_d > mx_d) mx_d = run_d;
                end
                for (int i = 1; i < ref_t[s].size(); i++) begin
                    automatic longint g = ref_t[s][i] - ref_t[s][i-1];
                    if (g < min_r) min_r = g;
                    run_r = (g < 24) ? run_r + 1 : 1;
                    if (run_r > mx_r) mx_r = run_r;
                end
                detail = {detail, $sformatf(" [burst %0d: longest run new %0d, old %0d; shortest gap new %0d, old %0d cycles; frames new %0d, old %0d]",
                                            b, mx_d, mx_r, min_d, min_r, dut_n[s], ref_n[s])};
                // What a full bucket allows back to back: burst_size frames' worth,
                // the allowance on top (one scan period of accrual, at most half a
                // frame), and what accrues while the run itself is on the wire. At
                // this rate that is one frame more than burst_size for 16.
                begin
                    automatic real cst = real'(f_sched[s].cost[31:16]);
                    automatic real r   = real'(f_sched[s].tokens_fp) / real'(1 << 24);
                    automatic real alw = (r * SLOTS < cst / 2.0) ? r * SLOTS : cst / 2.0;
                    automatic real lvl = real'(b) * cst + alw;
                    lim = 0;
                    while (lvl >= cst) begin lvl = lvl - cst + r * real'(min_d); lim++; end
                end
                detail = {detail, $sformatf(" (bucket allows %0d)", lim)};
                if (mx_d > lim && mx_d > mx_r) n_bad++;
                if (n_conf_bad != 0) n_bad++;
            end
            check("burst_size 1 / 4 / 16 behind 1518-byte traffic: no run longer than the bucket allows", n_bad == 0, detail);
        end

        // ---- 6. a row goes away and comes back ------------------------------------------
        begin
            automatic int s = 77, o = 20;
            automatic int n_at_off, n_after_off, n_on;
            automatic logic [63:0] seq_before;
            restart();
            f_rows[s] = mk(0, 128, 32'h0001_0000, 1);
            f_rows[o] = mk(0, 128, 32'h0000_8000, 1);
            run(20000);
            f_rows[s].valid = 1'b0;
            run(16);                         // frames already staged may still leave
            n_at_off   = int'(dut_n[s]);
            seq_before = dut_seq_last[s];
            run(20000);
            n_after_off = int'(dut_n[s]);
            f_rows[s].valid = 1'b1;
            run(20000);
            n_on = int'(dut_n[s]);
            check("invalidated row stops within a few cycles", n_after_off == n_at_off && n_at_off > 100,
                  $sformatf("(%0d frames before, %0d while invalid)", n_at_off, n_after_off - n_at_off));
            check("row resumes at its rate with consecutive sequence numbers",
                  n_on - n_after_off >= n_at_off - 3 && n_seq_bad == 0 && n_conf_bad == 0,
                  $sformatf("(%0d frames after re-enable, %0d sequence breaks, other flow %0d frames) %s",
                            n_on - n_after_off, n_seq_bad, dut_n[o], first_conf));
        end

        // ---- 7. slow flows: stamps re-based, rate kept ----------------------------------
        begin
            automatic longint T = 1500000;
            automatic int n_bad = 0;
            automatic string detail = "";
            restart();
            // one frame every ~30000 / ~7000 / ~1100 cycles (the stamp range is 1024)
            f_rows[9]   = mk(0, 128, 32'd280, 1);
            f_rows[64]  = mk(0, 128, 32'd1200, 2);
            f_rows[127] = mk(0, 128, 32'd7600, 1);
            run(int'(T));
            for (int s = 0; s < SLOTS; s++) if (f_sched[s].valid) begin
                automatic longint nom = nominal(s, T);
                automatic int d = int'(dut_n[s]) - int'(ref_n[s]);
                if (d < -1 || longint'(dut_n[s]) > nom + 2) n_bad++;
                detail = {detail, $sformatf(" [slot %0d: nominal %0d, new %0d, old %0d]", s, nom, dut_n[s], ref_n[s])};
            end
            check("slow flows (period 1100 .. 30000 cycles): not above nominal+2, not more than 1 below the old scheduler",
                  n_bad == 0 && n_conf_bad == 0, detail);
        end

        if (errors != 0) $fatal(1, "tb_flow_sched: %0d check(s) failed", errors);
        $display("ALL FLOW_SCHED SCENARIOS PASS");
        $finish;
    end
endmodule

`default_nettype wire
