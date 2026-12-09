// PacketWyrm multi-flow generator -- 64-bit AXIS, N flow slots, one egress
// port. Every flow-table row whose egress == EGRESS_PORT is generated with its
// own sequence counter and Q16.16 token bucket, round-robined onto the single
// AXIS output.
//
// TEMPLATE + PATCH. The generator no longer knows any header format. The host
// compiles each flow into finished header bytes plus patch instructions
// (sw/libpacketwyrm/src/flow_template.c); per frame this module only
//
//   1. computes the handful of values that change per frame -- sequence words,
//      the xorshift32 "random" stream, the launch timestamp, three length
//      fields, and the checksum DELTAS on top of host-folded base sums -- and
//   2. streams the template out of block RAM, overlaying those values at the
//      64-bit beat:   tdata = T ^ (M & D)   where D is, per 16-bit lane, one of
//      PW_PSRC_COUNT sources selected by the template's 5-bit SEL.
//
// There is no header byte buffer and no byte-offset mux: the patch position is
// the template's (beat, lane), so the only per-bit logic is the source select.
// Field modifiers need no per-field state: "random" is xorshift32(seq) XOR a
// constant, and since the overlay is an XOR under a mask the constant (and the
// unmodified bits) simply live in T.
//
// Frame formats, IPv4 header checksums (inner + encap outer) and the partial L4
// checksum (v6 UDP / TCP; finished by pw_ts_insert at egress) are bit-identical
// to the pre-template generator: sim/flow_gen_equiv_tb compares the two cycle
// by cycle (reference kept in sim/ref/pw_flow_gen_multi_ref.sv).
//
// Scheduling: a slot is eligible when its row is valid, targets this egress
// port, and its token bucket holds at least one frame's cost. A round-robin
// pointer picks the next eligible slot at each frame boundary, so concurrent
// flows share the port fairly; each flow's average rate is set by its bucket.
// The per-slot state (sequence number, swept length, bucket) is in RAM; see
// "Scheduler state" below for how buckets are evaluated without touching every
// slot every cycle.

`default_nettype none

import pw_axis_pkg::*;

module pw_flow_gen_multi #(
    parameter int EGRESS_PORT       = 0,
    parameter int NUM_SLOTS         = 8,
    // Slots with a per-cycle token register (the most recently launched ones).
    // With HOT > NUM_SLOTS / (shortest frame in cycles, 8) every flow that can
    // launch more often than once per scan period always has one (see below).
    parameter int HOT               = 16
) (
    input  wire           clk,
    input  wire           rst_n,

    input  wire [63:0]    timestamp_i,

    // Which slots are this generator's (row valid && egress == EGRESS_PORT),
    // one bit per slot.
    input  wire [NUM_SLOTS-1:0] mine_i,
    // Compact scheduling descriptors, read (combinationally) at two indices:
    // the scan position and the picked slot.
    output logic [$clog2(NUM_SLOTS)-1:0] sched_scan_addr_o,
    input  pw_flow_sched_t sched_scan_i,
    output logic [$clog2(NUM_SLOTS)-1:0] sched_pick_addr_o,
    input  pw_flow_sched_t sched_pick_i,
    // Picked slot's arithmetic descriptor (block RAM, 1-cycle latency).
    output logic [$clog2(NUM_SLOTS)-1:0] rd_addr_o,
    input  pw_flow_desc_t  rd_desc_i,
    // Template beats (block RAM, registered output that advances on tmpl_en_o).
    output logic [$clog2(NUM_SLOTS)+PW_FLOW_BEAT_AW-1:0] tmpl_addr_o,
    output logic           tmpl_en_o,
    // Template bank: row_bank_i[s] is the bank slot s's live descriptor belongs
    // to (it flips when a commit replaces the row). A frame reads every beat
    // from the bank that was current when it launched (tmpl_bank_o).
    input  wire [NUM_SLOTS-1:0] row_bank_i,
    output logic           tmpl_bank_o,
    input  pw_flow_tmpl_t  tmpl_i,

    // Per-slot TX frame counter for true loss (tx - rx). Separate from the
    // on-wire sequence number (which must never be cleared); this one is
    // re-baselined by stats_clear_i alongside the RX checkers.
    // The counters live in a small RAM and are read one slot at a time:
    // tx_count_o / tx_bytes_o are the (combinational) counters of slot
    // stats_rd_addr_i.
    input  wire            stats_clear_i,
    input  wire [$clog2(NUM_SLOTS)-1:0] stats_rd_addr_i,
    output logic [47:0]    tx_count_o,
    // Per-slot TX byte counter (emitted L2 frame bytes), same clear semantics as
    // tx_count_o. Feeds per-flow tx_bytes so a client can compute tx bps.
    output logic [63:0]    tx_bytes_o,

    // 64-bit AXIS egress
    output logic [63:0]   m_tdata,
    output logic [7:0]    m_tkeep,
    output logic          m_tvalid,
    input  wire           m_tready,
    output logic          m_tlast,
    // 1 = this frame is a stampable PacketWyrm test frame (TEST template, with
    // the 32-byte test header the egress pw_ts_insert overwrites); 0 = a raw
    // template (L4RAW/L3RAW/L2RAW) with no test header, which pw_ts_insert must
    // leave untouched (no tx_ts overwrite, no L4-csum fixup). Held stable for
    // the whole frame; sampled at SOF downstream.
    output logic          m_tstampable
);
    localparam int SELW = $clog2(NUM_SLOTS);
    localparam int BW   = PW_FLOW_BEAT_AW;
    localparam int TMPL_BYTES = PW_FLOW_TMPL_BEATS * 8;
    localparam int HW   = (HOT > 1) ? $clog2(HOT) : 1;
    // Width of the cycle stamps kept with the lazily evaluated token buckets.
    // The scan visits a slot every NUM_SLOTS cycles (plus the odd stalled
    // cycle) and re-bases a stamp once it is half the range old, so 8x the
    // scan period leaves a wide margin.
    localparam int TW   = SELW + 3;
    localparam logic [TW-1:0] DT_REFRESH = TW'(1) << (TW - 1);

    // Token arithmetic. Rates are Q8.FR bytes per cycle (FR = PW_TOK_FRAC
    // fractional bits: one unit is clock / 2^FR bytes per second); a bucket
    // level is bytes with FR fractional bits, in KW bits (16 integer bits for
    // cap up to 65535 bytes, one more for the allowance on top of it).
    localparam int FR = PW_TOK_FRAC;
    localparam int KW = 16 + FR + 1;
    typedef logic [KW-1:0] tok_t;
    function automatic tok_t tk(input logic [15:0] bytes);
        return {1'b0, bytes, {FR{1'b0}}};
    endfunction
    // A frame's cost is a whole number of bytes, so "holds a frame" and "less
    // one frame" only involve a level's integer bits (17 of the 41).
    function automatic logic holds(input tok_t t, input logic [15:0] bytes);
        return t[KW-1:FR] >= {1'b0, bytes};
    endfunction
    function automatic tok_t less(input tok_t t, input logic [15:0] bytes);
        return {17'(t[KW-1:FR] - {1'b0, bytes}), t[FR-1:0]};
    endfunction
    // Bucket depth: cap plus an allowance of what the flow accrues in one scan
    // period (rate * NUM_SLOTS cycles), at most half a frame.
    //  * It makes up for latency: a bucket exactly one frame deep throws away
    //    whatever accrues between "full" and the launch -- the few cycles of
    //    the launch pipeline, the wait for the port, the scan's delay -- so a
    //    burst_size:1 flow used to run below its rate (-3.5 % at 1 Mpps).
    //  * It is kept small: with nearly a whole frame of it, a flow that waited
    //    sent burst_size frames and one more at once. With at most half a
    //    frame, the frame after a burst follows no sooner than half the flow's
    //    own interval.
    function automatic tok_t depth(input logic [31:0] r, input logic [15:0] cap,
                                   input logic [15:0] cost);
        logic [47:0] acc, half;
        acc  = 48'(r) << SELW;
        half = 48'(tk(cost)) >> 1;
        return tk(cap) + ((acc > half) ? half[KW-1:0] : acc[KW-1:0]);
    endfunction

    // This slot belongs to this generator's egress port.
    function automatic logic mine(input pw_flow_sched_t s);
        return s.valid && (s.egress == 4'(EGRESS_PORT));
    endfunction

    // =====================================================================
    // Scheduler state
    // =====================================================================
    // Per-slot state lives in small RAMs indexed by slot, not in per-slot
    // flip-flops, so the number of slots costs RAM depth instead of logic:
    //
    //   sl_mem  {swept length, sequence number}   read for the picked slot,
    //                                             written at launch
    //   tk_mem  {stamp, tokens}                   the token bucket, LAZY: the
    //           bucket held `tokens` (Q16.16) in cycle `stamp`; its level in a
    //           later cycle t is tokens + rate * (t - stamp), clamped. Nothing
    //           touches a bucket between the cycles it is looked at.
    //
    // Two things look at buckets:
    //
    //   * The SCAN visits one of this port's slots per cycle, round and round
    //     (slots that are not ours are skipped, so the scan period is the number
    //     of flows on the port, not NUM_SLOTS). It evaluates the slot's bucket
    //     (one multiply), and when the bucket has reached a frame's cost it sets
    //     the slot's `ready` bit -- the slot is now a candidate for the
    //     round-robin pick. It also re-bases old stamps and starts a new row's
    //     bucket at 0.
    //
    //   * HOT units. The HOT most recently launched slots each have a token
    //     register that accrues every cycle, exactly like the per-slot
    //     registers this scheduler used to have for every slot. A slot that
    //     keeps transmitting is therefore paced to the cycle, with no scan
    //     latency: this is what holds a single flow at line rate and keeps a
    //     burst_size:1 flow's frames evenly spaced. A slot that has not
    //     launched for a while drops out of the HOT set (least recently
    //     launched first) and is found again by the scan.
    //
    // Which slots need a HOT unit: a frame occupies the port for at least 8
    // cycles, so no more than P/8 launches fit in one scan period P <= NUM_SLOTS.
    // A slot that launches more often than once per scan period is therefore
    // always among the last HOT launches when HOT > NUM_SLOTS/8, i.e. it never
    // loses its unit. Every other slot launches less often than the scan comes
    // round, so the scan finds it less than one of its own periods late.
    //
    // Every bucket -- scanned or HOT -- is `depth()` deep: cap plus a small
    // allowance (see the token arithmetic above). No token is ever created, so
    // a flow never exceeds its configured rate.
    logic [TW-1:0] now_q;                       // free-running cycle stamp

    logic [16+64-1:0]      sl_mem [NUM_SLOTS];
    logic                  sl_we_q;             // registered write (see the write below)
    logic [$clog2(NUM_SLOTS)-1:0] sl_wa_q;
    logic [16+64-1:0]      sl_wd_q;
    logic [NUM_SLOTS-1:0]  sl_zero;             // slot reads as {0, 0} (reset)
    logic [TW+KW-1:0]      tk_mem [NUM_SLOTS];
    logic [NUM_SLOTS-1:0]  fresh;               // no bucket yet: the scan starts it at 0
    logic [NUM_SLOTS-1:0]  ready;               // scanned bucket holds a frame's cost

    // HOT units.
    logic [HOT-1:0]        u_valid;
    logic [SELW-1:0]       u_slot [HOT];
    tok_t                  u_tok  [HOT];
    logic [31:0]           u_r    [HOT];        // rate, Q8.FR bytes / cycle
    logic [15:0]           u_cost [HOT];        // one frame, bytes
    tok_t                  u_capS [HOT];        // bucket depth (cap + allowance)
    logic [HOT-1:0]        u_fix;               // hand-over correction still in the multiplier
    logic [HOT-1:0]        u_rdy_q;             // registered "holds a frame's cost"
    logic [HOT-1:0]        u_newer [HOT];       // u_newer[i][j]: i launched after j

    // In-flight frame: the per-frame patch context latched at frame start.
    logic [63:0]       seq_f;          // sequence number this frame carries
    logic [31:0]       scrl_f;         // xorshift32(seq[31:0])
    logic [15:0]       scrh_f;         // xorshift32(seq[63:32])[15:0]
    logic [63:0]       ts_f;           // launch timestamp
    logic [2:0][15:0]  len_f;          // LEN0..2
    logic [1:0][15:0]  csum_f;         // CSUM0..1 (IPv4 header checksums)
    logic [15:0]       l4_f;           // partial L4 checksum
    logic [11:0]       frame_len;      // total emitted bytes this frame
    logic [SELW-1:0]   sel;
    logic              active;
    logic              frame_stampable; // TEST-template frame in flight
    logic [11:0]       byte_off;
    logic [BW-1:0]     nbeat;          // template beat to read next

    // Eligibility. A HOT slot is eligible when its bucket holds a frame's cost,
    // OR when it is the slot that launched last (`slot == sel`), whether its
    // frame is still going out or not: that keeps the round-robin pick and the
    // pick->precompute pipeline PRIMED on it, so its next frame can start in
    // the cycle its bucket is ready -- one cycle after the previous frame ends
    // for a flow at line rate, and exactly on its period for a slower one.
    // (Priming it only while the frame was active left a flow whose period is
    // a few cycles longer than its frame alternating early and late launches:
    // the pipeline drained in the gap and took four cycles to refill.) The
    // speculative term does NOT bypass rate limiting: the real token check is
    // the launch decision below. It does not hurt fairness either -- that slot
    // is the round-robin LAST choice (rr_ptr = sel+1), so any other eligible
    // slot is picked first.
    // Every other slot is eligible when the scan has marked it ready.
    logic [NUM_SLOTS-1:0] eligible;
    always_comb begin
        eligible = ready;
        for (int k = 0; k < HOT; k++)
            if (u_valid[k] && (holds(u_tok[k], u_cost[k]) || (u_slot[k] == sel)))
                eligible[u_slot[k]] = 1'b1;
    end
    // Registered before the round-robin pick so the compare -> priority-select
    // path is broken (the pick sees last cycle's eligibility). Safe: between
    // frames a bucket only grows, so a 1-cycle-stale "eligible" is still
    // eligible, and a just-emptied slot is `active` (not re-picked) until its
    // frame finishes, by which point eligible_q has caught up.
    logic [NUM_SLOTS-1:0] eligible_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) eligible_q <= '0;
        else        eligible_q <= eligible;
    end

    // Round-robin pick: earliest eligible slot at/after rr_ptr (wrapping).
    logic [SELW-1:0] rr_ptr;
    logic [SELW-1:0] pick;
    logic            pick_valid;
    always_comb begin
        pick       = '0;
        pick_valid = 1'b0;
        for (int i = NUM_SLOTS - 1; i >= 0; i--) begin
            automatic int idx = (int'(rr_ptr) + i) % NUM_SLOTS;
            if (eligible_q[idx]) begin
                pick       = SELW'(idx);
                pick_valid = 1'b1;
            end
        end
    end

    // Register the round-robin pick so the priority select (over NUM_SLOTS)
    // and the pick-indexed reads + arithmetic land in separate pipeline
    // stages. Safe for the same reason eligible_q is registered: rr_ptr is
    // stable while a frame is active and a picked slot stays eligible (its
    // bucket only grows) until its frame starts, so a 1-cycle-stale pick
    // selects the same slot it would have anyway.
    logic [SELW-1:0] pick_q;
    logic            pick_valid_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pick_q       <= '0;
            pick_valid_q <= 1'b0;
        end else begin
            pick_q       <= pick;
            pick_valid_q <= pick_valid;
        end
    end

    wire start = !active && pick_valid_qq;

    wire [11:0] rem  = frame_len - byte_off;
    wire        last = active && (rem <= 12'd8);


    // Per-slot TX counters {bytes[63:0], frames[47:0]}: emitted frames (for
    // tx-rx loss) and emitted L2 bytes (for tx bps). Only one slot changes at a
    // time (the frame that just ended) and only one is read at a time (the
    // stats walk), so they sit in a distributed RAM -- written in a reset-less
    // block, read asynchronously -- instead of NUM_SLOTS x 112 flip-flops with
    // a NUM_SLOTS:1 read mux. A RAM cannot be cleared in one cycle, so a
    // per-slot `stat_zero` flag stands in for the clear: set for every slot by
    // reset and by stats_clear_i, it makes the slot read as 0 until its next
    // increment rewrites the RAM word from 0. Externally this is the same as
    // clearing every counter in the cycle of the clear.
    localparam int STATW = 64 + 48;
    logic [STATW-1:0]     stat_mem [NUM_SLOTS];
    logic [NUM_SLOTS-1:0] stat_zero;
    wire                  stat_we = last && m_tready;   // the frame's last beat is leaving
    logic [STATW-1:0]     stat_cur, stat_rd;
    always_comb begin
        stat_cur   = stat_zero[sel] ? '0 : stat_mem[sel];
        stat_rd    = stat_zero[stats_rd_addr_i] ? '0 : stat_mem[stats_rd_addr_i];
        tx_count_o = stat_rd[47:0];
        tx_bytes_o = stat_rd[STATW-1:48];
    end
    always_ff @(posedge clk)
        if (stat_we)
            stat_mem[sel] <= {stat_cur[STATW-1:48] + 64'(frame_len), stat_cur[47:0] + 48'd1};
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)             stat_zero <= '1;
        else if (stats_clear_i) stat_zero <= '1;       // clear wins over an increment
        else if (stat_we)       stat_zero[sel] <= 1'b0;
    end

    // --- emit: template beat from block RAM, patched per 16-bit lane ---------
    // The template RAM's registered output holds the CURRENT beat. While idle
    // it is pre-reading beat 0 of the slot about to launch (pick_qq), so beat 0
    // is on tmpl_i in the first active cycle; while active it steps to the next
    // beat whenever the current one is accepted. tready only drives the RAM
    // enable, never its address.
    assign tmpl_addr_o = active ? {sel, nbeat} : {pick_qq, BW'(0)};
    assign tmpl_en_o   = !active || m_tready;
    // Row generation tracking. A commit that replaces a slot's row switches its
    // scheduling entry, descriptor and template bank in one cycle (row_bank_i
    // flips). The pick pipeline reads the descriptor RAM, the scheduling entry
    // and the bank at the same clock edge (bank_l is registered alongside the
    // *_l stage values) and carries the bank to the launch (bank_qq), so the
    // values staged for a frame all belong to one generation of the row. The
    // frame then reads every template beat from that bank (bank_f) -- the
    // commit walk only ever writes the other one -- so each frame is wholly the
    // old row or wholly the new one.
    logic bank_l, bank_qq, bank_f;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bank_l <= 1'b0; bank_qq <= 1'b0; bank_f <= 1'b0;
        end else begin
            bank_l  <= row_bank_i[pick_q];
            bank_qq <= bank_l;
            if (!active) bank_f <= bank_qq;
        end
    end
    assign tmpl_bank_o = active ? bank_f : bank_qq;

    // One 16-bit patch source. (22 sources; unused codes read 0.)
    function automatic logic [15:0] psrc(input logic [4:0] s);
        case (s)
            PW_PSRC_SEQ0:   return seq_f[15:0];
            PW_PSRC_SEQ1:   return seq_f[31:16];
            PW_PSRC_SEQ2:   return seq_f[47:32];
            PW_PSRC_SEQ3:   return seq_f[63:48];
            // (seq[31:0] + n<<28)[31:16]: only the top nibble differs.
            PW_PSRC_SEQ1P1: return {seq_f[31:28] + 4'd1, seq_f[27:16]};
            PW_PSRC_SEQ1P2: return {seq_f[31:28] + 4'd2, seq_f[27:16]};
            PW_PSRC_SEQ1P3: return {seq_f[31:28] + 4'd3, seq_f[27:16]};
            PW_PSRC_SCR0:   return scrl_f[15:0];
            PW_PSRC_SCR1:   return scrl_f[31:16];
            PW_PSRC_SCRH0:  return scrh_f;
            PW_PSRC_SCRP:   return scrl_f[18:3];
            PW_PSRC_TS0:    return ts_f[15:0];
            PW_PSRC_TS1:    return ts_f[31:16];
            PW_PSRC_TS2:    return ts_f[47:32];
            PW_PSRC_TS3:    return ts_f[63:48];
            PW_PSRC_LEN0:   return len_f[0];
            PW_PSRC_LEN1:   return len_f[1];
            PW_PSRC_LEN2:   return len_f[2];
            PW_PSRC_CSUM0:  return csum_f[0];
            PW_PSRC_CSUM1:  return csum_f[1];
            PW_PSRC_L4CSUM: return l4_f;
            default:        return 16'h0000;
        endcase
    endfunction

    // Bytes past the template (the payload pad) are zero; tkeep runs out to the
    // total frame_len. Header fields are big-endian, so lane l's value lands
    // high byte first in bytes 2l, 2l+1 of the beat.
    logic [63:0] patch_d;
    logic [63:0] beat_d;
    wire         in_tmpl = (byte_off < 12'(TMPL_BYTES));
    always_comb begin
        for (int l = 0; l < 4; l++) begin
            automatic logic [15:0] d = psrc(tmpl_i.sel[l]);
            patch_d[l*16 +: 16] = {d[7:0], d[15:8]};
        end
        beat_d  = tmpl_i.t ^ (tmpl_i.m & patch_d);
        m_tdata = '0;
        m_tkeep = '0;
        for (int k = 0; k < 8; k++) begin
            automatic logic [11:0] gb = byte_off + k[11:0];
            if (gb < frame_len) begin
                m_tkeep[k]        = 1'b1;
                m_tdata[k*8 +: 8] = in_tmpl ? beat_d[k*8 +: 8] : 8'h00;
            end
        end
    end
    assign m_tvalid = active;
    assign m_tlast  = last;
    assign m_tstampable = frame_stampable;

    // Combine the two registered L4 half-sums -> raw one's-complement partial
    // (~s, no 0xFFFF rule, so ~csum == partial exactly; pw_ts_insert adds the
    // departure timestamp at egress).
    function automatic logic [15:0] l4_fold(input logic [19:0] psa, input logic [21:0] psb);
        logic [22:0] s;
        s = {3'b0, psa} + {1'b0, psb};
        s = {7'b0, s[15:0]} + {16'b0, s[22:16]};
        s = {7'b0, s[15:0]} + {16'b0, s[22:16]};
        return ~s[15:0];
    endfunction
    // IPv4 header checksum = ~fold(host-folded static sum + per-frame delta).
    function automatic logic [15:0] ip_fold(input logic [19:0] x);
        logic [19:0] s;
        s = {4'b0, x[15:0]} + {16'b0, x[19:16]};
        s = {4'b0, s[15:0]} + {16'b0, s[19:16]};
        return ~s[15:0];
    endfunction

    // --- precompute pipeline (two stages after the registered pick_q) -------
    // Everything that varies per frame depends only on the picked slot's
    // descriptor and its sequence number -- both pick-stable -- so it is
    // precomputed off pick_q (NOT the combinational `pick`: that would chain
    // the priority encoder into the adders), in two register stages:
    //
    //   Stage A (fetch): rd_addr_o = pick_q reads the descriptor RAM; the
    //   slot's sequence number and swept frame length are registered alongside.
    //
    //   Stage B (arithmetic): the modifier lanes and the length / checksum
    //   deltas, from the RAM's registered output.
    //
    // The launch then only folds the two L4 half-sums and latches the context.
    assign rd_addr_o = pick_q;
    logic [SELW-1:0]  pick_l;
    logic             pvalid_l;
    logic [63:0]      seq_l;
    logic [15:0]      eff_len_l;           // swept total frame length for this frame
    logic [11:0]      paylen_l;            // payload bytes after the headers
    logic [11:0]      ovh_l;               // header overhead of the picked slot
    // Scheduling fields and bucket of the picked slot, carried to the launch.
    logic             mine_l;
    logic [15:0]      cost_l, cap_l;       // bytes
    logic [31:0]      r_l;
    logic [15:0]      lmin_l, lmax_l, lstep_l;
    tok_t             tok_l;
    logic [TW-1:0]    tl_l;

    // Effective frame length + L4 payload for the slot being fetched (pick_q):
    // the slot's current sweep position, snapped to len_min on the first frame
    // (cur_len 0) or if it ever falls outside [min,max]. min/max/ovh come from
    // the scheduling descriptor (FF), so this adds no BRAM-latency dependency.
    // Computed here (stage A, otherwise near-empty) rather than in the checksum
    // precompute (stage B) so the dp_clk-critical csum adders see a *registered*
    // length input, not this subtract.
    logic [15:0] sl_min_pk, sl_max_pk, cur_pk, eff_len_a;
    logic [11:0] ovh_pk, paylen_a, floor_pk;
    assign sched_pick_addr_o = pick_q;
    wire pw_flow_sched_t pk_sched = sched_pick_i;
    wire [16+64-1:0]     pk_sl    = sl_zero[pick_q] ? '0 : sl_mem[pick_q];
    wire [TW+KW-1:0]     pk_tk    = tk_mem[pick_q];
    always_comb begin
        sl_min_pk = pk_sched.len_min;
        sl_max_pk = pk_sched.len_max;
        ovh_pk    = pk_sched.ovh;
        cur_pk    = pk_sl[64 +: 16];
        eff_len_a = (cur_pk < sl_min_pk || cur_pk > sl_max_pk) ? sl_min_pk : cur_pk;
        // Payload = total - header overhead. TEST reserves a 32-byte test-header
        // region as the payload floor; raw templates (L4RAW/L3RAW/L2RAW) carry no
        // test header, so their floor is 0 (enabling a true 64-byte frame). ovh
        // is already template-aware (pw_frame_bytes in the sched descriptor).
        floor_pk  = (pk_sched.frame_template == 2'd0) ? 12'd32 : 12'd0;
        paylen_a  = (eff_len_a > {4'b0, ovh_pk} + {4'b0, floor_pk})
                    ? 12'(eff_len_a - {4'b0, ovh_pk}) : floor_pk;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pick_l <= '0; pvalid_l <= 1'b0; seq_l <= '0; eff_len_l <= '0; paylen_l <= 12'd32;
            ovh_l <= '0;
            mine_l <= 1'b0; cost_l <= '0; cap_l <= '0; r_l <= '0; lmin_l <= '0; lmax_l <= '0; lstep_l <= '0;
            tok_l <= '0; tl_l <= '0;
        end else begin
            mine_l    <= mine(pk_sched);
            cost_l    <= pk_sched.cost[31:16];
            cap_l     <= pk_sched.cap[31:16];
            r_l       <= pk_sched.tokens_fp;
            lmin_l    <= pk_sched.len_min;
            lmax_l    <= pk_sched.len_max;
            lstep_l   <= pk_sched.len_step;
            tok_l     <= pk_tk[KW-1:0];
            tl_l      <= pk_tk[KW +: TW];
            pick_l    <= pick_q;
            pvalid_l  <= pick_valid_q;
            seq_l     <= pk_sl[63:0];
            eff_len_l <= eff_len_a;
            paylen_l  <= paylen_a;
            ovh_l     <= ovh_pk;
        end
    end

    // Stage B arithmetic.
    logic [31:0]       pc_scrl, pc_scrh;
    logic [2:0][15:0]  pc_len;
    logic [1:0][15:0]  pc_csum;
    logic [19:0]       pc_psa;             // modified address words (L4 pseudo-header)
    logic [21:0]       pc_psb;             // base + length + ports + sequence words
    logic [11:0]       pc_flen;
    always_comb begin
        automatic pw_flow_desc_t d = rd_desc_i;
        automatic logic [15:0] scrp;
        automatic logic [19:0] lane_sum;
        automatic logic [17:0] a4;
        automatic logic [16:0] psum;
        automatic logic [13:0] lmul;
        pc_scrl = pw_xorshift32(seq_l[31:0]);
        pc_scrh = pw_xorshift32(seq_l[63:32]);
        scrp    = pc_scrl[18:3];
        // Modified 32-bit address words, masked to the bits that are patched
        // (their static bits are already in the host-folded bases).
        lane_sum = '0;
        a4       = '0;
        for (int i = 0; i < 8; i++) begin
            automatic logic [31:0] rot, v;
            automatic logic [16:0] h;
            rot = d.lane_rand[i] ? (pc_scrl ^ d.lane_k[i])
                                 : {seq_l[31:28] + {2'b00, d.lane_off[i]}, seq_l[27:0]};
            v   = rot & d.lane_mask[i];
            h   = {1'b0, v[31:16]} + {1'b0, v[15:0]};
            lane_sum += {3'b0, h};
            if (i == 0 || i == 4) a4 += {1'b0, h};     // IPv4 src / dst
        end
        psum = {1'b0, d.p_mask[0] & (d.p_rand[0] ? scrp : seq_l[15:0])}
             + {1'b0, d.p_mask[1] & (d.p_rand[1] ? scrp : seq_l[15:0])};
        for (int n = 0; n < 3; n++)
            pc_len[n] = d.len_base[n] + {4'b0, paylen_l};
        pc_csum[0] = ip_fold({4'b0, d.csum_base[0]} + {8'b0, paylen_l});
        pc_csum[1] = ip_fold({4'b0, d.csum_base[1]} + {8'b0, paylen_l} + {2'b0, a4});
        lmul = (d.l4_len_mul == 2'd0) ? 14'd0
             : (d.l4_len_mul == 2'd1) ? {2'b0, paylen_l}
             :                          {1'b0, paylen_l, 1'b0};
        pc_psa = lane_sum;
        pc_psb = {6'b0, d.l4_base} + {8'b0, lmul} + {5'b0, psum}
               + (d.l4_add_seq64 ? ({6'b0, seq_l[63:48]} + {6'b0, seq_l[47:32]}
                                  + {6'b0, seq_l[31:16]} + {6'b0, seq_l[15:0]}) : 22'd0)
               + (d.l4_add_seq32 ? ({6'b0, seq_l[31:16]} + {6'b0, seq_l[15:0]}) : 22'd0);
        pc_flen = ovh_l + paylen_l;
    end

    // Stage B latch (consumed at launch): picked slot + seq + precomputed values.
    logic [SELW-1:0]   pick_qq;
    logic              pick_valid_qq;
    logic [63:0]       seq_qq;
    logic [31:0]       scrl_qq;
    logic [15:0]       scrh_qq;
    logic [2:0][15:0]  len_qq;
    logic [1:0][15:0]  csum_qq;
    logic [19:0]       psa_qq;
    logic [21:0]       psb_qq;
    logic [11:0]       flen_qq;            // total frame bytes
    logic [15:0]       eff_len_qq;         // total frame length used (drives sweep advance)
    logic [31:0]       tokens_fp_qq;
    logic [1:0]        tmpl_qq;
    logic              mine_qq, tokok_qq;
    logic [15:0]       cost_qq;            // bytes
    tok_t              capS_qq;            // bucket depth of the staged slot
    logic [15:0]       cap_qqb;            // cap, bytes
    logic [15:0]       lmin_qq, lmax_qq, lstep_qq;
    tok_t              tok_qq;
    tok_t              nnew_qq;            // scanned bucket less one frame
    logic [TW-1:0]     tl_qq;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mine_qq <= 1'b0; tokok_qq <= 1'b0; cost_qq <= '0; capS_qq <= '0; cap_qqb <= '0;
            lmin_qq <= '0; lmax_qq <= '0; lstep_qq <= '0; tok_qq <= '0; tl_qq <= '0; nnew_qq <= '0;
            pick_qq <= '0; pick_valid_qq <= 1'b0; seq_qq <= '0;
            scrl_qq <= '0; scrh_qq <= '0; len_qq <= '0; csum_qq <= '0;
            psa_qq <= '0; psb_qq <= '0; flen_qq <= '0; eff_len_qq <= '0;
            tokens_fp_qq <= '0; tmpl_qq <= '0;
        end else begin
            pick_qq       <= pick_l;
            pick_valid_qq <= pvalid_l;
            seq_qq        <= seq_l;
            scrl_qq       <= pc_scrl;
            scrh_qq       <= pc_scrh[15:0];
            len_qq        <= pc_len;
            csum_qq       <= pc_csum;
            psa_qq        <= pc_psa;
            psb_qq        <= pc_psb;
            flen_qq       <= pc_flen;
            eff_len_qq    <= eff_len_l;
            tokens_fp_qq  <= rd_desc_i.tokens_fp;
            tmpl_qq       <= rd_desc_i.frame_template;
            mine_qq       <= mine_l;
            tokok_qq      <= holds(tok_l, cost_l);
            cost_qq       <= cost_l;
            capS_qq       <= depth(r_l, cap_l, cost_l);
            cap_qqb       <= cap_l;
            lmin_qq       <= lmin_l;
            lmax_qq       <= lmax_l;
            lstep_qq      <= lstep_l;
            tok_qq        <= tok_l;
            nnew_qq       <= less(tok_l, cost_l);
            tl_qq         <= tl_l;
        end
    end

    // =====================================================================
    // Launch decision
    // =====================================================================
    // The staged slot (pick_qq) either has a HOT unit -- then the unit's token
    // register and its registered ready flag decide, exactly as the per-slot
    // registers used to -- or it was found by the scan: then its `ready` bit
    // decides and the bucket value is the one read from tk_mem two stages ago.
    logic          hit;
    logic [HW-1:0] hk;
    always_comb begin
        hit = 1'b0; hk = '0;
        for (int k = 0; k < HOT; k++)
            if (u_valid[k] && (u_slot[k] == pick_qq)) begin hit = 1'b1; hk = HW'(k); end
    end
    // Unit to hand to a slot that has none: a free one, else the least
    // recently launched.
    logic          vfree;
    logic [HW-1:0] vk;
    always_comb begin
        vfree = 1'b0; vk = '0;
        for (int k = HOT - 1; k >= 0; k--) begin
            automatic logic oldest = 1'b1;
            for (int j = 0; j < HOT; j++)
                if (j != k && !u_newer[j][k]) oldest = 1'b0;
            if (oldest && !vfree) vk = HW'(k);
        end
        for (int k = HOT - 1; k >= 0; k--)
            if (!u_valid[k]) begin vfree = 1'b1; vk = HW'(k); end
    end

    wire          launch = start && mine_qq &&
                           (hit ? u_rdy_q[hk] : (ready[pick_qq] && tokok_qq));
    // The staged slot stopped being ours (row invalidated / moved to another
    // port): forget it at once so the pick moves on.
    wire          drop   = start && !mine_qq;
    wire [HW-1:0] l_unit = hit ? hk : vk;

    // Token arithmetic is kept OFF the slot -> unit lookup:
    //   * a HOT launch deducts inside the unit (every unit computes
    //     "accrued - cost" each cycle; the launch only selects it), on the
    //     unit's own copies of rate / cap / cost -- the ones its ready flag was
    //     computed from;
    //   * a scanned launch starts its unit from nnew_qq (the bucket as the scan
    //     left it, less one frame, registered a stage earlier); what accrued
    //     between that stamp and now is added a few cycles later (the
    //     hand-over correction below).
    // One cycle of accrual, clamped to the bucket depth. (A unit's level never
    // starts above its depth, so the clamp is on the sum only.)
    function automatic tok_t accrue(input tok_t tok, input logic [31:0] r, input tok_t capS);
        logic [KW:0] sum;
        sum = {1'b0, tok} + {{(KW+1-32){1'b0}}, r};
        return (sum > {1'b0, capS}) ? capS : sum[KW-1:0];
    endfunction

    // =====================================================================
    // Scan + the shared lazy-evaluation multiplier
    // =====================================================================
    // S0 reads a slot's bucket and scheduling entry, S1 multiplies rate by the
    // stamp age, S2 decides. The same pipeline carries the one-off correction
    // of a slot that just got a HOT unit (rate * age of the bucket it came
    // from). A visit that is in the
    // pipeline while its slot launches needs no special care: by the time it
    // reaches (or is retried in) S2 the slot has a HOT unit, and a HOT slot's
    // visit ignores what was read.
    // The scan steps through the slots of this port only. mine_v_q is one bit
    // per slot (valid && egress == this port), registered. The next slot is
    // looked for eight slots at a time: (sb, sr) name a block of eight and the
    // slots of it not visited yet; the lowest of those that is ours is next,
    // and when none is left the search moves to the following block (one idle
    // cycle). A full round is therefore the number of flows on the port plus
    // at most one cycle per block -- finding the next slot among all
    // NUM_SLOTS in one cycle cost a NUM_SLOTS-wide rotating priority encoder.
    // A slot that still has a visit in the pipeline is not visited again until
    // that one is through.
    localparam int NB  = (NUM_SLOTS + 7) / 8;
    localparam int NBW = (NB > 1) ? $clog2(NB) : 1;
    logic [NUM_SLOTS-1:0] mine_v_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) mine_v_q <= '0;
        else        mine_v_q <= mine_i;
    end
    logic [SELW-1:0] sc_idx;                    // slot to visit now (registered)
    logic            sc_any;                    // ... and it was ours when chosen
    logic [NBW-1:0]  sb;                        // block being searched
    logic [7:0]      sr;                        // its slots still to visit
    logic [SELW-1:0] sc_nxt;                    // next of our slots
    logic            sc_nxt_any;
    logic            sc_more;                   // more of ours in the block after it
    logic [7:0]      sc_grp;
    logic [2:0]      sc_bit;
    always_comb begin
        automatic logic [NB*8-1:0] padded = (NB*8)'(mine_v_q);
        sc_grp     = padded[int'(sb)*8 +: 8] & sr;
        sc_nxt_any = |sc_grp;
        sc_bit     = '0;
        for (int i = 7; i >= 0; i--) if (sc_grp[i]) sc_bit = 3'(i);
        sc_nxt     = SELW'(int'(sb) * 8 + int'(sc_bit));
        sc_more    = |(sc_grp & (8'hFE << sc_bit));
    end
    // The block to search next: the next one that holds a slot of ours, so
    // blocks of other ports' slots cost no cycle (one flag per block).
    logic [NB-1:0]  blk_any;
    logic [NBW-1:0] sb_nxt;
    always_comb begin
        automatic logic [NB*8-1:0] padded = (NB*8)'(mine_v_q);
        for (int b = 0; b < NB; b++) blk_any[b] = |padded[b*8 +: 8];
        sb_nxt = (sb == NBW'(NB - 1)) ? '0 : sb + 1'b1;
        for (int k = NB - 1; k >= 1; k--) begin
            automatic int b = (int'(sb) + k) % NB;
            if (blk_any[b]) sb_nxt = NBW'(b);
        end
    end
    assign sched_scan_addr_o = sc_idx;
    wire pw_flow_sched_t sc_sched = sched_scan_i;
    wire [TW+KW-1:0]     sc_rd    = tk_mem[sc_idx];

    logic            fx_v;                      // pending correction request
    logic [SELW-1:0] fx_slot;
    logic [HW-1:0]   fx_unit;
    logic [TW-1:0]   fx_dt;
    logic [31:0]     fx_r;
    logic [15:0]     fx_cap, fx_cost;

    logic            s1_v, s1_fix, s1_mine;
    logic [SELW-1:0] s1_slot;
    logic [HW-1:0]   s1_unit;
    tok_t            s1_tok;
    logic [TW-1:0]   s1_dt, s1_tb;
    logic [31:0]     s1_r;
    logic [15:0]     s1_cap, s1_cost;

    logic            s2_v, s2_fix, s2_mine;
    logic [SELW-1:0] s2_slot;
    logic [HW-1:0]   s2_unit;
    tok_t            s2_tok;
    logic [TW-1:0]   s2_dt, s2_tb;
    logic [31:0]     s2_r;
    logic [15:0]     s2_cap, s2_cost;
    (* use_dsp = "yes" *) logic [32+TW-1:0] s2_p;   // rate * age

    // S2 decision.
    logic            s2_hit;
    logic [HW-1:0]   s2_hk;
    always_comb begin
        s2_hit = 1'b0; s2_hk = '0;
        for (int k = 0; k < HOT; k++)
            if (u_valid[k] && (u_slot[k] == s2_slot)) begin s2_hit = 1'b1; s2_hk = HW'(k); end
    end
    // Level now = tokens + rate * age, clamped to the bucket depth. (48-bit
    // working width: the product is 32 + TW bits, a level KW.)
    wire [47:0]    s2_vu   = 48'(s2_tok) + 48'(s2_p);
    wire tok_t     s2_capS = depth(s2_r, s2_cap, s2_cost);
    wire tok_t     s2_val  = (s2_vu > 48'(s2_capS)) ? s2_capS : s2_vu[KW-1:0];
    wire           s2_rdy  = holds(s2_val, s2_cost);
    wire           s2_old  = (s2_dt >= DT_REFRESH);
    wire           s2_vis  = s2_v && !s2_fix;
    logic            s2_we;
    logic [TW-1:0]   s2_wtl;
    tok_t            s2_wtok;
    always_comb begin
        s2_we = 1'b0; s2_wtl = s2_tb; s2_wtok = s2_val;
        if (s2_vis && s2_mine) begin
            if (s2_hit) begin
                // HOT: the unit is the authority; only keep the stamp young.
                s2_we   = s2_old && !u_fix[s2_hk];
                s2_wtl  = now_q;
                s2_wtok = u_tok[s2_hk];
            end else if (fresh[s2_slot]) begin
                s2_we   = 1'b1;                       // start the bucket at 0
                s2_wtok = '0;
            end else begin
                s2_we   = (s2_rdy && !ready[s2_slot]) || s2_old;
            end
        end
    end
    // tk_mem has one write port. A unit's exact level is written a cycle after
    // it changes other than by accruing (HOT launch, hand-over correction):
    // dw_* names the slot / unit, and that write has priority -- an S2 write in
    // the same cycle holds the scan for that cycle.
    logic            dw_v;
    logic [SELW-1:0] dw_slot;
    logic [HW-1:0]   dw_unit;
    wire             dw_ok = dw_v && u_valid[dw_unit] && (u_slot[dw_unit] == dw_slot);
    // Hand-over correction, one stage after the multiplier.
    logic            fa_v;
    logic [SELW-1:0] fa_slot;
    logic [HW-1:0]   fa_unit;
    tok_t            fa_m;
    tok_t            fa_lim;                    // most the unit can hold after the launch
    wire             fa_ok  = fa_v && u_valid[fa_unit] && u_fix[fa_unit] && (u_slot[fa_unit] == fa_slot);
    // Before the launch the bucket was at most cap + allowance; the launch took
    // one frame, so the unit holds at most cap + allowance - cost afterwards
    // (fa_lim, worked out in S2 from the slot's rate / cap / cost).
    wire [KW:0]      fa_sum = {1'b0, u_tok[fa_unit]} + {1'b0, fa_m};
    wire tok_t       fa_val = (fa_sum > {1'b0, fa_lim}) ? fa_lim : fa_sum[KW-1:0];
    wire sc_stall = s2_we && dw_v;
    // Visit sc_idx now? Not while an earlier visit of it is still in flight.
    wire sc_go    = sc_any && !(s1_v && !s1_fix && (s1_slot == sc_idx))
                           && !(s2_v && !s2_fix && (s2_slot == sc_idx));
    wire s2_fire  = s2_vis && !sc_stall;
    // Correction arriving for a unit that is still the one it was meant for.
    wire s2_fixok = s2_v && s2_fix && u_valid[s2_unit] && u_fix[s2_unit] &&
                    (u_slot[s2_unit] == s2_slot);
    wire [47:0] s2_p48 = 48'(s2_p);
    wire tok_t  s2_m   = (s2_p48 > 48'({KW{1'b1}} >> 1)) ? ({KW{1'b1}} >> 1) : s2_p48[KW-1:0];
    // NEXT sweep length (length just consumed + step, wrapping max -> min).
    wire [16:0] nl      = {1'b0, eff_len_qq} + {1'b0, lstep_qq};
    wire [15:0] cur_nxt = (nl > {1'b0, lmax_qq}) ? lmin_qq : nl[15:0];

    always_ff @(posedge clk) begin
        if (dw_v) begin
            if (dw_ok) tk_mem[dw_slot] <= {now_q, u_tok[dw_unit]};
        end else if (s2_we) tk_mem[s2_slot] <= {s2_wtl, s2_wtok};
    end
    always_ff @(posedge clk)
        if (sl_we_q) sl_mem[sl_wa_q] <= sl_wd_q;
    // The write is registered: one cycle after the launch, so the launch
    // decision is not on the RAM's write-enable path. The pick pipeline samples
    // this state 3 cycles before a launch and a frame lasts at least 8, so the
    // next launch of the slot still reads the committed value.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin sl_we_q <= 1'b0; sl_wa_q <= '0; sl_wd_q <= '0; end
        else begin
            sl_we_q <= launch;
            sl_wa_q <= pick_qq;
            sl_wd_q <= {cur_nxt, seq_qq + 64'd1};
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active   <= 1'b0;
            frame_stampable <= 1'b0;
            byte_off <= '0;
            nbeat    <= '0;
            seq_f <= '0; scrl_f <= '0; scrh_f <= '0; ts_f <= '0;
            len_f <= '0; csum_f <= '0; l4_f <= '0; frame_len <= '0;
            rr_ptr   <= '0;
            sel      <= '0;
            now_q    <= '0;
            sl_zero  <= '1;
            fresh    <= '1;
            ready    <= '0;
            u_valid  <= '0;
            u_fix    <= '0;
            u_rdy_q  <= '0;
            for (int k = 0; k < HOT; k++) begin
                u_slot[k] <= '0; u_tok[k] <= '0; u_r[k] <= '0; u_cost[k] <= '0; u_capS[k] <= '0;
                for (int j = 0; j < HOT; j++) u_newer[k][j] <= (k > j);
            end
            sc_idx <= '0; sc_any <= 1'b0; sb <= '0; sr <= '1;
            dw_v <= 1'b0; dw_slot <= '0; dw_unit <= '0;
            fa_v <= 1'b0; fa_slot <= '0; fa_unit <= '0; fa_m <= '0; fa_lim <= '0;
            fx_v <= 1'b0; fx_slot <= '0; fx_unit <= '0; fx_dt <= '0; fx_r <= '0; fx_cap <= '0; fx_cost <= '0;
            s1_v <= 1'b0; s1_fix <= 1'b0; s1_mine <= 1'b0; s1_slot <= '0; s1_unit <= '0;
            s1_tok <= '0; s1_dt <= '0; s1_tb <= '0; s1_r <= '0; s1_cap <= '0; s1_cost <= '0;
            s2_v <= 1'b0; s2_fix <= 1'b0; s2_mine <= 1'b0; s2_slot <= '0; s2_unit <= '0;
            s2_tok <= '0; s2_dt <= '0; s2_tb <= '0; s2_cap <= '0; s2_cost <= '0; s2_r <= '0; s2_p <= '0;
        end else begin
            now_q <= now_q + 1'b1;
            if (sl_we_q) sl_zero[sl_wa_q] <= 1'b0;   // with the sl_mem write

            // ---- HOT units: accrue every cycle, clamp at cap ----------------
            // (A stats clear re-baselines the TX counters -- stat_zero above --
            // but NOT the on-wire sequence numbers: that would break RX
            // sequence tracking.)
            for (int k = 0; k < HOT; k++) begin
                automatic tok_t acc = accrue(u_tok[k], u_r[k], u_capS[k]);
                automatic tok_t ded = less(acc, u_cost[k]);
                if (launch && u_valid[k] && (u_slot[k] == pick_qq)) begin
                    u_tok[k] <= ded;                  // HOT launch: accrue, deduct
                end else if (fa_ok && (fa_unit == HW'(k))) begin
                    // Hand-over correction: what the bucket accrued between its
                    // stamp and the launch that gave it this unit. (This cycle's
                    // own accrual is skipped.)
                    u_tok[k] <= fa_val;
                    u_fix[k] <= 1'b0;
                end else begin
                    u_tok[k] <= acc;
                end
                u_rdy_q[k] <= holds(u_tok[k], u_cost[k]);
            end
            // Keep a staged HOT slot's rate / cap / cost copies current.
            if (pick_valid_qq && hit && mine_qq) begin
                u_r[hk]    <= tokens_fp_qq;
                u_cost[hk] <= cost_qq;
                u_capS[hk] <= capS_qq;
            end

            // Exact-level write-back requests (see dw_* above).
            fa_v    <= s2_fixok;
            fa_slot <= s2_slot;
            fa_unit <= s2_unit;
            fa_m    <= s2_m;
            fa_lim  <= holds(s2_capS, s2_cost) ? less(s2_capS, s2_cost) : '0;
            dw_v    <= (launch && hit) || fa_ok;
            dw_slot <= fa_ok ? fa_slot : pick_qq;
            dw_unit <= fa_ok ? fa_unit : hk;

            // ---- rows that are not (or no longer) ours ----------------------
            // No bucket and no candidate. (Later assignments in this
            // block override these per bit.)
            // A HOT unit whose row went away is not looked up here (that would
            // be a NUM_SLOTS:1 select per unit): it stays eligible, is picked,
            // and is dropped at the launch decision, which checks the row.
            fresh <= fresh | ~mine_v_q;
            ready <= ready &  mine_v_q;

            // ---- scan pipeline ---------------------------------------------
            if (s2_fire) begin
                if (!s2_mine) begin
                    // Not (or no longer) ours: no bucket, no candidate, no unit.
                    ready[s2_slot] <= 1'b0;
                    fresh[s2_slot] <= 1'b1;
                    if (s2_hit) u_valid[s2_hk] <= 1'b0;
                end else if (s2_hit) begin
                    ready[s2_slot] <= 1'b0;
                end else if (fresh[s2_slot]) begin
                    fresh[s2_slot] <= 1'b0;
                    ready[s2_slot] <= 1'b0;
                end else begin
                    ready[s2_slot] <= s2_rdy;
                end
            end
            if (!sc_stall) begin
                s2_v    <= s1_v;
                s2_fix  <= s1_fix;  s2_mine <= s1_mine; s2_slot <= s1_slot; s2_unit <= s1_unit;
                s2_tok  <= s1_tok;  s2_dt   <= s1_dt;   s2_tb   <= s1_tb;
                s2_cap  <= s1_cap;  s2_cost <= s1_cost; s2_r <= s1_r;
                s2_p    <= s1_r * s1_dt;
                if (fx_v) begin
                    s1_v <= 1'b1; s1_fix <= 1'b1; s1_slot <= fx_slot; s1_unit <= fx_unit;
                    s1_tok <= '0; s1_dt <= fx_dt; s1_r <= fx_r; s1_mine <= 1'b1;
                    s1_cap <= fx_cap; s1_cost <= fx_cost;
                    fx_v <= 1'b0;
                end else begin
                    s1_v    <= sc_go;
                    s1_fix  <= 1'b0;
                    s1_slot <= sc_idx;
                    s1_tok  <= sc_rd[KW-1:0];
                    s1_dt   <= now_q - sc_rd[KW +: TW];
                    s1_tb   <= now_q;
                    s1_r    <= sc_sched.tokens_fp;
                    s1_cap  <= sc_sched.cap[31:16];
                    s1_cost <= sc_sched.cost[31:16];
                    s1_mine <= mine(sc_sched);
                    // Move on once this slot's visit is under way (or there
                    // was nothing to visit); otherwise wait for it.
                    if (sc_go || !sc_any) begin
                        sc_idx <= sc_nxt;
                        sc_any <= sc_nxt_any;
                        if (sc_nxt_any && sc_more) begin
                            sr <= sr & (8'hFE << sc_bit);         // the slots above it
                        end else begin
                            // nothing (more) of ours in this block
                            sb <= sb_nxt;
                            sr <= '1;
                        end
                    end
                end
            end

            // ---- frame launch / emit ---------------------------------------
            if (drop) begin
                if (hit) u_valid[hk] <= 1'b0;
                ready[pick_qq] <= 1'b0;
                fresh[pick_qq] <= 1'b1;
            end
            if (!active) begin
                if (start) begin
                    // Stage the per-frame patch context every start cycle --
                    // UNCONDITIONALLY, so these registers are NOT gated by the
                    // token compare. If we don't launch this cycle, the same
                    // slot re-stages next cycle (harmless). ts is the
                    // launch-cycle timestamp.
                    seq_f     <= seq_qq;
                    scrl_f    <= scrl_qq;
                    scrh_f    <= scrh_qq;
                    ts_f      <= timestamp_i;
                    len_f     <= len_qq;
                    csum_f    <= csum_qq;
                    l4_f      <= l4_fold(psa_qq, psb_qq);
                    frame_len <= flen_qq;
                    // Launch (emit) ONLY when the slot's bucket really holds a
                    // frame's cost. pick_valid_qq does not imply this (the
                    // active slot is kept speculatively eligible to prime the
                    // pipeline), so the token gate lives here. Only NARROW
                    // control state is gated -- not the patch context -- and
                    // the gate is a REGISTERED flag, to keep the arithmetic off
                    // the active path.
                    if (launch) begin
                        // The per-slot sequence / length state is committed AT
                        // LAUNCH (sl_mem above), not at the frame's last beat:
                        // the precompute pipeline samples it 3 cycles before a
                        // launch, and a primed back-to-back launch lands only
                        // 2-3 cycles after the previous frame's last beat -- an
                        // end-of-frame commit would still be invisible to that
                        // sample. seq_qq is the value THIS frame emits, so
                        // counter := seq_qq + 1 keeps the wire and the counter
                        // self-consistent by construction.
                        sel      <= pick_qq;
                        active   <= 1'b1;
                        // TEST template (0) carries a stampable test header; raw
                        // templates (1/2/3) must not be touched by pw_ts_insert.
                        frame_stampable <= (tmpl_qq == 2'd0);
                        byte_off <= '0;
                        nbeat    <= BW'(1);   // beat 0 is being read this cycle
                        rr_ptr   <= (pick_qq == SELW'(NUM_SLOTS-1)) ? '0 : pick_qq + 1'b1;
                        // The launched slot owns unit l_unit from here on (it
                        // keeps its own, or takes a free / the oldest one), and
                        // that unit is now the most recently launched.
                        ready[pick_qq]  <= 1'b0;
                        u_valid[l_unit] <= 1'b1;
                        u_slot[l_unit]  <= pick_qq;
                        if (!hit) u_tok[l_unit] <= nnew_qq;
                        u_r[l_unit]     <= tokens_fp_qq;
                        u_cost[l_unit]  <= cost_qq;
                        u_capS[l_unit]  <= capS_qq;
                        u_rdy_q[l_unit] <= 1'b0;
                        u_fix[l_unit]   <= !hit;
                        for (int j = 0; j < HOT; j++)
                            if (j != int'(l_unit)) begin
                                u_newer[l_unit][j] <= 1'b1;
                                u_newer[j][l_unit] <= 1'b0;
                            end
                        if (!hit) begin
                            // The unit starts from the scanned bucket's value;
                            // ask the multiplier for what accrued since its stamp.
                            fx_v    <= 1'b1;
                            fx_slot <= pick_qq;
                            fx_unit <= vk;
                            fx_dt   <= now_q + 1'b1 - tl_qq;
                            fx_r    <= tokens_fp_qq;
                            fx_cap  <= cap_qqb;
                            fx_cost <= cost_qq;
                        end
                    end
                end
            end else if (m_tready) begin
                if (last) begin
                    // seq/cur_len for this slot were already committed at launch
                    // (see above) -- only the emit bookkeeping happens here.
                    active          <= 1'b0;
                    // (The TX frame + byte counters of slot `sel` advance here:
                    // stat_we.)
                end else begin
                    byte_off <= byte_off + 12'd8;
                    nbeat    <= nbeat + 1'b1;
                end
            end
        end
    end


endmodule

`default_nettype wire
