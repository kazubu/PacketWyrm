// FROZEN REFERENCE (simulation only): pw_flow_gen_multi as it was before the
// scheduler state moved from per-slot flip-flops into RAM (every slot's token
// bucket accrues every cycle, in flip-flops). Kept so sim/flow_sched_tb can
// compare the RAM-based scheduler's pacing against it. Do not synthesize.
//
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
// Scheduling (UNCHANGED from the pre-template generator): a slot is eligible
// when its row is valid, targets this egress port, and its bucket holds at
// least one frame's cost. A round-robin pointer picks the next eligible slot at
// each frame boundary, so concurrent flows share the port fairly; each flow's
// average rate is set by its bucket.

`default_nettype none

import pw_axis_pkg::*;

module pw_flow_gen_multi_sref #(
    parameter int EGRESS_PORT       = 0,
    parameter int NUM_SLOTS         = 8
) (
    input  wire           clk,
    input  wire           rst_n,

    input  wire [63:0]    timestamp_i,

    // Compact per-slot scheduling descriptors (all slots, every cycle): used
    // for eligibility / round-robin / token buckets. Slots whose egress !=
    // EGRESS_PORT are ignored here.
    input  pw_flow_sched_t flow_sched_i [NUM_SLOTS],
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

    // This slot belongs to this generator's egress port.
    function automatic logic mine(input pw_flow_sched_t s);
        return s.valid && (s.egress == 4'(EGRESS_PORT));
    endfunction

    // Per-slot state.
    logic [63:0] sequence_q [NUM_SLOTS];
    logic [31:0] tokens_q   [NUM_SLOTS];   // Q16.16
    logic [15:0] cur_len    [NUM_SLOTS];   // current swept total frame length (0 -> use min)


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

    // Per-slot eligibility. Registered before the round-robin pick so the
    // long tokens_q -> compare -> priority-select -> tokens_q deduction path
    // is broken (the pick sees last cycle's eligibility). Safe: between
    // frames a slot's bucket only grows, so a 1-cycle-stale "eligible" is
    // still eligible, and a just-emptied slot is `active` (not re-picked)
    // until its frame finishes, by which point eligible_q has caught up.
    // Per-slot quasi-static fields (registered). flow_sched_i is written once at
    // config time and then held, so pulling `mine` / token `cost` / bucket
    // `cap` into registers takes frame_bytes()/shifts OUT of both the
    // eligibility compare and the pick->deduct path -- the dominant timing
    // path once NUM_SLOTS grows (32 slots blew 156.25 MHz otherwise).
    logic        mine_q [NUM_SLOTS];
    logic [31:0] cost_q [NUM_SLOTS];
    logic [31:0] cap_q  [NUM_SLOTS];
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int s = 0; s < NUM_SLOTS; s++) begin
                mine_q[s] <= 1'b0; cost_q[s] <= '0; cap_q[s] <= '0;
            end
        end else begin
            for (int s = 0; s < NUM_SLOTS; s++) begin
                mine_q[s] <= mine(flow_sched_i[s]);
                cost_q[s] <= flow_sched_i[s].cost;
                cap_q[s]  <= flow_sched_i[s].cap;
            end
        end
    end

    // Eligibility. A slot is eligible when its bucket holds a frame's cost, OR
    // when it is the currently-emitting slot (`active && s==sel`): keeping the
    // active slot "eligible" through its own emit keeps the round-robin pick and
    // the pick->precompute pipeline PRIMED on it, so pick_valid_qq stays high
    // for the whole frame and the next frame can start ~1 cycle after this one
    // ends -- eliminating the per-frame ~5-cycle pipeline-drain bubble that
    // otherwise caps a cap=1 (burst_size:1) small-frame flow below line rate.
    // The speculative term does NOT bypass rate limiting: the real token check
    // moves to the launch decision below (a rate-limited flow waits there). It
    // also does not hurt fairness -- the active slot is the round-robin LAST
    // choice (rr_ptr = sel+1), so any other eligible slot is picked first.
    logic [NUM_SLOTS-1:0] eligible;
    always_comb begin
        for (int s = 0; s < NUM_SLOTS; s++)
            eligible[s] = mine_q[s] && ((tokens_q[s] >= cost_q[s]) ||
                                        (active && (SELW'(s) == sel)));
    end
    logic [NUM_SLOTS-1:0] eligible_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) eligible_q <= '0;
        else        eligible_q <= eligible;
    end

    // Registered per-slot "bucket holds a frame's cost" flag. The launch gate
    // uses tok_ready_q[pick_qq] (a registered lookup) instead of recomputing the
    // token accrue+clamp+compare combinationally -- that arithmetic on the
    // `active`/`byte_off` set path was the dp_clk-critical path. Safe: between
    // frames a slot's bucket only grows, so a 1-cycle-stale "ready" is still
    // ready (and the deduct below re-derives the exact accrued value).
    logic [NUM_SLOTS-1:0] tok_ready_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) tok_ready_q <= '0;
        else for (int s = 0; s < NUM_SLOTS; s++)
            tok_ready_q[s] <= (tokens_q[s] >= cost_q[s]);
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
    // and the pick-indexed wide row mux + token arithmetic land in separate
    // pipeline stages. Safe for the same reason eligible_q is registered:
    // rr_ptr is stable while a frame is active and a picked slot stays
    // eligible (its bucket only grows) until its frame starts, so a
    // 1-cycle-stale pick selects the same slot it would have anyway.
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

    // Effective frame length + L4 payload for the slot being fetched (pick_q):
    // the slot's current sweep position, snapped to len_min on the first frame
    // (cur_len 0) or if it ever falls outside [min,max]. min/max/ovh come from
    // the scheduling descriptor (FF), so this adds no BRAM-latency dependency.
    // Computed here (stage A, otherwise near-empty) rather than in the checksum
    // precompute (stage B) so the dp_clk-critical csum adders see a *registered*
    // length input, not this subtract.
    logic [15:0] sl_min_pk, sl_max_pk, cur_pk, eff_len_a;
    logic [11:0] ovh_pk, paylen_a, floor_pk;
    always_comb begin
        sl_min_pk = flow_sched_i[pick_q].len_min;
        sl_max_pk = flow_sched_i[pick_q].len_max;
        ovh_pk    = flow_sched_i[pick_q].ovh;
        cur_pk    = cur_len[pick_q];
        eff_len_a = (cur_pk < sl_min_pk || cur_pk > sl_max_pk) ? sl_min_pk : cur_pk;
        // Payload = total - header overhead. TEST reserves a 32-byte test-header
        // region as the payload floor; raw templates (L4RAW/L3RAW/L2RAW) carry no
        // test header, so their floor is 0 (enabling a true 64-byte frame). ovh
        // is already template-aware (pw_frame_bytes in the sched descriptor).
        floor_pk  = (flow_sched_i[pick_q].frame_template == 2'd0) ? 12'd32 : 12'd0;
        paylen_a  = (eff_len_a > {4'b0, ovh_pk} + {4'b0, floor_pk})
                    ? 12'(eff_len_a - {4'b0, ovh_pk}) : floor_pk;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pick_l <= '0; pvalid_l <= 1'b0; seq_l <= '0; eff_len_l <= '0; paylen_l <= 12'd32;
            ovh_l <= '0;
        end else begin
            pick_l    <= pick_q;
            pvalid_l  <= pick_valid_q;
            seq_l     <= sequence_q[pick_q];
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
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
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
            for (int s = 0; s < NUM_SLOTS; s++) begin
                sequence_q[s] <= '0;
                tokens_q[s]   <= '0;
                cur_len[s]    <= '0;
            end
        end else begin
            // (A stats clear re-baselines the TX counters -- stat_zero above --
            // but NOT the on-wire sequence_q: that would break RX sequence
            // tracking.)
            // Token buckets: accumulate per active slot, clamp to cap.
            for (int s = 0; s < NUM_SLOTS; s++) begin
                automatic logic [32:0] sum;
                if (!mine_q[s]) begin
                    tokens_q[s] <= '0;
                end else begin
                    sum = {1'b0, tokens_q[s]} + {1'b0, flow_sched_i[s].tokens_fp};
                    if (sum > {1'b0, cap_q[s]}) sum = {1'b0, cap_q[s]};
                    tokens_q[s] <= sum[31:0];
                end
            end

            if (!active) begin
                if (start) begin
                    // Accrue + clamp for the (twice-registered) picked slot.
                    // cost/cap are pre-registered per slot; the descriptor + seq +
                    // checksums come from the precompute stage (pick_qq).
                    automatic logic [31:0] cost = cost_q[pick_qq];
                    automatic logic [31:0] cap  = cap_q[pick_qq];
                    automatic logic [32:0] acc  = {1'b0, tokens_q[pick_qq]} + {1'b0, tokens_fp_qq};
                    automatic logic [31:0] accv = (acc > {1'b0, cap}) ? cap : acc[31:0];
                    automatic logic [16:0] nl = {1'b0, eff_len_qq}
                                              + {1'b0, flow_sched_i[pick_qq].len_step};
                    // Stage the per-frame patch context every start cycle --
                    // UNCONDITIONALLY, so these registers are NOT gated by the
                    // token compare (same structure the header buffer write had).
                    // If we don't launch this cycle, the same slot re-stages next
                    // cycle (harmless). ts is the launch-cycle timestamp.
                    seq_f     <= seq_qq;
                    scrl_f    <= scrl_qq;
                    scrh_f    <= scrh_qq;
                    ts_f      <= timestamp_i;
                    len_f     <= len_qq;
                    csum_f    <= csum_qq;
                    l4_f      <= l4_fold(psa_qq, psb_qq);
                    frame_len <= flen_qq;
                    // Launch (emit) ONLY when the slot's tokens have really accrued
                    // to a frame's cost. pick_valid_qq no longer implies this (the
                    // active slot is kept speculatively eligible to prime the
                    // pipeline), so the token gate lives here -- this preserves rate
                    // limiting + cap=1 pacing. A slot whose pipeline is primed but
                    // whose bucket is not yet refilled simply waits (the accrual
                    // loop above keeps filling it). Only these NARROW control
                    // registers are gated -- not the patch context -- so timing holds.
                    // Gate on the REGISTERED ready flag (tok_ready_q), not a fresh
                    // accrue+compare, to keep the arithmetic off the active path.
                    if (tok_ready_q[pick_qq]) begin
                        // Commit the per-slot sequence/length state AT LAUNCH, not
                        // at the frame's last beat: the precompute pipeline samples
                        // sequence_q/cur_len 3 cycles before a launch, and a primed
                        // back-to-back launch lands only 2-3 cycles after the
                        // previous frame's last beat -- an end-of-frame commit is
                        // still invisible to that sample, so the next frame would
                        // reuse the previous seq (dup on the wire) and skip one at
                        // the next fresh sample. Committing here keeps the writer
                        // >= 8 beats (min frame) ahead of the 3-cycle sample window,
                        // so the pipeline always reads post-commit state. seq_qq is
                        // the value THIS frame emits (modifiers/L4 csum in psb_q were
                        // derived from it), so counter := seq_qq + 1 keeps the wire
                        // and the counter self-consistent by construction.
                        sequence_q[pick_qq] <= seq_qq + 64'd1;
                        // NEXT sweep length (length just consumed + step/max/min).
                        cur_len[pick_qq] <= (nl > {1'b0, flow_sched_i[pick_qq].len_max})
                                            ? flow_sched_i[pick_qq].len_min : nl[15:0];
                        sel      <= pick_qq;
                        active   <= 1'b1;
                        // TEST template (0) carries a stampable test header; raw
                        // templates (1/2/3) must not be touched by pw_ts_insert.
                        frame_stampable <= (tmpl_qq == 2'd0);
                        byte_off <= '0;
                        nbeat    <= BW'(1);   // beat 0 is being read this cycle
                        rr_ptr   <= (pick_qq == SELW'(NUM_SLOTS-1)) ? '0 : pick_qq + 1'b1;
                        tokens_q[pick_qq] <= accv - cost;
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
