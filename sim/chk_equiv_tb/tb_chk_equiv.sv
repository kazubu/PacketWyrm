// RX-checker equivalence: the production pw_test_rx_checker_bram vs the frozen
// reference (sim/ref/pw_test_rx_checker_bram_ref.sv), given the same events,
// compared on every output every cycle.
//
// The production checker updates a record one cycle later than the reference
// (its read-modify-write takes two cycles), so its event outputs and the record
// contents trail the reference by exactly one cycle and nothing else differs:
// the reference's outputs are delayed one cycle before the compare, and the
// production checker is given the snapshot read address one cycle late, so
// both read the same record at the same point of its history.
//
// Stimulus: events for a small set of flows so that consecutive events very
// often hit the same flow (the read-modify-write bypass), with sequence
// numbers that advance, repeat, jump and go backwards (loss / duplicate /
// reorder), test and non-test frames, hits and misses, out-of-range flow ids,
// idle gaps, clears and resets in the middle of traffic; the snapshot read
// address roams all flows every cycle.
//
//   +cycles=N (default 400000)     +seed=N

`default_nettype none

import pw_classifier_pkg::*;

module tb_chk_equiv;
    localparam int NUM_FLOWS = 32, NUM_BUCKETS = 16, AW = $clog2(NUM_FLOWS);

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic              clear;
    logic [63:0]       ts, corr;
    pw_match_key_t     key;
    pw_class_result_t  res;
    logic              ev;
    logic [15:0]       blen;
    logic [AW-1:0]     rd_addr;
    logic              rd_en;

    typedef struct packed {
        logic        hist_ev; logic [15:0] hist_flow, hist_bucket; logic lost_event; logic rd_valid;
        logic [63:0] rxf, rxb, lost, dup, ooo, lseq, minl, maxl, suml, samp, jmin, jmax, jsum;
    } out_t;
    out_t r, d, r_d1;
    logic [AW-1:0] rd_addr_d;
    logic          rd_en_d;
    always_ff @(posedge clk) begin
        r_d1 <= r; rd_addr_d <= rd_addr; rd_en_d <= rd_en;
    end

`define CHK_PORTS(o, ra, re) ( \
        .clk(clk), .rst_n(rst_n), .clear_i(clear), .timestamp_i(ts), .lat_correction_i(corr), \
        .key_i(key), .result_i(res), .event_valid_i(ev), .byte_len_i(blen), \
        .hist_ev_o(o.hist_ev), .hist_flow_o(o.hist_flow), .hist_bucket_o(o.hist_bucket), \
        .lost_event_o(o.lost_event), .rd_addr_i(ra), .rd_en_i(re), .rd_valid_o(o.rd_valid), \
        .rd_rx_frames_o(o.rxf), .rd_rx_bytes_o(o.rxb), .rd_lost_o(o.lost), .rd_duplicate_o(o.dup), \
        .rd_out_of_order_o(o.ooo), .rd_last_seq_o(o.lseq), .rd_min_latency_o(o.minl), \
        .rd_max_latency_o(o.maxl), .rd_sum_latency_o(o.suml), .rd_sample_count_o(o.samp), \
        .rd_jitter_min_o(o.jmin), .rd_jitter_max_o(o.jmax), .rd_jitter_sum_o(o.jsum))
    pw_test_rx_checker_bram_ref #(.NUM_FLOWS(NUM_FLOWS), .NUM_BUCKETS(NUM_BUCKETS)) u_ref `CHK_PORTS(r, rd_addr, rd_en);
    pw_test_rx_checker_bram     #(.NUM_FLOWS(NUM_FLOWS), .NUM_BUCKETS(NUM_BUCKETS)) u_dut `CHK_PORTS(d, rd_addr_d, rd_en_d);

    int unsigned mism = 0, n_ev = 0, n_same = 0, n_lost = 0;
    logic [AW-1:0] last_flow; logic last_ev = 0;
    int unsigned n_skip = 0, n_cmp = 0;
    logic cmp_en;                 // off for a few cycles around a reset (see the stimulus)
    always_ff @(posedge clk) if (rst_n) begin
        if (cmp_en && r_d1 !== d) begin
            if (mism < 10)
                $display("[MISMATCH] @%0t hist %0d/%0d flow %0d/%0d bkt %0d/%0d lost_ev %0d/%0d rdv %0d/%0d rxf %0d/%0d lost %0d/%0d dup %0d/%0d ooo %0d/%0d lseq %0d/%0d minl %0d/%0d samp %0d/%0d (ref/dut) addr_d=%0d clearing ref=%0d",
                         $time, r_d1.hist_ev, d.hist_ev, r_d1.hist_flow, d.hist_flow, r_d1.hist_bucket, d.hist_bucket,
                         r_d1.lost_event, d.lost_event, r_d1.rd_valid, d.rd_valid, r_d1.rxf, d.rxf, r_d1.lost, d.lost,
                         r_d1.dup, d.dup, r_d1.ooo, d.ooo, r_d1.lseq, d.lseq, r_d1.minl, d.minl, r_d1.samp, d.samp,
                         rd_addr_d, u_ref.clearing);
            mism <= mism + 1;
        end
        if (cmp_en) n_cmp <= n_cmp + 1;
        if (r.lost_event) n_lost <= n_lost + 1;
        if (ev && res.hit && res.action == PW_ACT_TEST_RX) begin
            n_ev <= n_ev + 1;
            if (last_ev && last_flow == res.local_flow_id[AW-1:0]) n_same <= n_same + 1;
        end
        last_ev   <= ev && res.hit && res.action == PW_ACT_TEST_RX;
        last_flow <= res.local_flow_id[AW-1:0];
    end

    int unsigned rng;
    function automatic int unsigned rnd();
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
        return rng;
    endfunction

    longint unsigned seqn [NUM_FLOWS];
    int n_cycles;
    int rst_ctr = 0;
    localparam int RST_MASK = 12 + NUM_FLOWS + 8;
    // Clears. The reference blanks its records with a walk (NUM_FLOWS + 1
    // cycles) and drops the events that arrive during it; the production
    // checker blanks every record in the cycle of the clear and drops nothing.
    // So around a clear the two are not meant to agree: events stop a few
    // cycles before it (so none is in flight) and until the reference's walk
    // is over, and the comparison is masked for that window (the snapshot port
    // of the reference still shows un-walked records). What the production
    // checker does with events right at a clear is checked on its own below.
    localparam int CLR_MASK = NUM_FLOWS + 10;
    int clr_ctr = 0;
    int d_errors = 0;
    task automatic dchk(input string what, input longint got, input longint exp);
        if (got !== exp) begin $display("[FAIL] %s: got %0d expected %0d", what, got, exp); d_errors++; end
        else $display("[ ok ] %s: %0d", what, got);
    endtask
    int unsigned d_hist;          // hist_ev pulses of the production checker (directed part)
    logic        d_hist_en = 0;
    always_ff @(posedge clk) if (d_hist_en && d.hist_ev) d_hist <= d_hist + 1;
    initial begin
        cmp_en = 0;
        if (!$value$plusargs("cycles=%d", n_cycles)) n_cycles = 400000;
        if (!$value$plusargs("seed=%d", rng)) rng = 32'h0C0FFEE5;
        if (rng == 0) rng = 1;
        clear = 0; ts = 64'd1000; corr = 0; key = '0; res = '0; ev = 0; blen = 0; rd_addr = 0; rd_en = 0;
        for (int i = 0; i < NUM_FLOWS; i++) seqn[i] = 0;
        for (int c = 0; c < n_cycles; c++) begin
            automatic int unsigned q = rnd();
            automatic int unsigned f;
            automatic int unsigned nfl = ((c / 3000) % 3 == 0) ? 2 : ((c / 3000) % 3 == 1) ? 4 : NUM_FLOWS;
            // Resets: the asynchronous reset zeroes the event outputs at once in
            // both, which the one-cycle delay on the reference side cannot
            // mirror, so compare is masked for the reset and a few cycles
            // either side of it. Events stop a few cycles before a reset: one
            // still in flight would be applied by the reference and not by the
            // two-cycle checker (it is one stage further from the RAM) -- a
            // difference in a record that the reset's clear walk is about to
            // blank anyway, but visible to the snapshot port until it does.
            // The mask also covers the clear walk that follows the reset: a
            // reset can cut short a walk already in progress, and the two
            // checkers are then a cycle apart in how far that walk got -- again
            // only until the new walk has blanked every record.
            if (c < 4) rst_ctr = RST_MASK - 6;
            else if (rst_ctr == 0 && (q >> 4) % 40000 == 0) rst_ctr = RST_MASK;
            rst_n  = !(c < 4 || (rst_ctr >= RST_MASK - 7 && rst_ctr <= RST_MASK - 5));
            if (clr_ctr == 0 && rst_ctr == 0 && (q >> 8) % 5000 == 0) clr_ctr = CLR_MASK + 5;
            cmp_en = (rst_ctr == 0) && (c > RST_MASK) && (clr_ctr == 0);
            if (rst_ctr != 0) rst_ctr--;
            clear = (clr_ctr == CLR_MASK);
            if (clr_ctr != 0) clr_ctr--;
            ts    = ts + 64'(1 + (q & 3));
            corr  = ((q >> 12) % 64 == 0) ? 64'(longint'(int'(rnd()) % 2000)) : corr;
            q = rnd();
            f = (q >> 2) % nfl;
            ev = ((c / 500) % 4 == 3) ? (q[0] & q[1]) : 1'b1;      // mostly back to back
            if (rst_ctr != 0) ev = 1'b0;                           // quiet before / during a reset and
                                                                   // the reference's clear walk after it
            if (clr_ctr != 0) ev = 1'b0;                           // quiet around a clear (see above)
            key = '0;
            key.is_test = ((q >> 8) % 16 != 0);
            // sequence: usually next; sometimes repeat / skip / go back
            case ((q >> 12) % 16)
                0:       seqn[f] = seqn[f];                       // duplicate
                1:       seqn[f] = seqn[f] + 64'(2 + (q >> 20) % 5); // loss
                2:       seqn[f] = (seqn[f] > 3) ? seqn[f] - 3 : 0;  // reorder
                default: seqn[f] = seqn[f] + 1;
            endcase
            key.test_sequence     = seqn[f];
            key.test_tx_timestamp = ts - 64'((q >> 16) % 300) + (((q >> 28) == 0) ? 64'd500 : 64'd0);
            res = '0;
            res.hit    = ((q >> 5) % 32 != 0);
            res.action = ((q >> 10) % 32 == 0) ? PW_ACT_DROP : PW_ACT_TEST_RX;
            res.local_flow_id = ((rnd() % 64) == 0) ? 32'(NUM_FLOWS + (q % 7)) : 32'(f);
            blen = 16'(64 + (q >> 6) % 1400);
            q = rnd();
            rd_addr = AW'(q); rd_en = q[8];
            @(negedge clk);
        end
        $display("checker equivalence: %0d cycles, %0d events (%0d back to back on the same flow), %0d lost events",
                 n_cycles, n_ev, n_same, n_lost);
        if (mism != 0) begin $display("FAIL tb_chk_equiv: %0d mismatching cycles", mism); $fatal(1); end
        if (n_cmp < n_cycles - n_cycles / 50) begin $display("FAIL tb_chk_equiv: too many cycles masked"); $fatal(1); end
        if (n_same < 10000 || n_lost < 1000) begin $display("FAIL tb_chk_equiv: stimulus too weak"); $fatal(1); end
        // ---- clears under traffic (production checker only) -----------------------
        // Ten events, one per cycle, on flow 3 (sequence 0..9); the clear is in
        // the cycle event #5 is presented. The event being updated in that cycle
        // is #3 (two stages in), so #0..#3 are from before the clear and #4..#9
        // must all be counted, starting from a blank record: nothing is dropped.
        // Flow 5 has counts from before and no event after: it must read blank
        // in the very next cycle.
        cmp_en = 0; ev = 0; clear = 0;
        repeat (8) @(negedge clk);
        clear = 1; @(negedge clk); clear = 0;
        repeat (4) @(negedge clk);
        key = '0; key.is_test = 1'b1; res = '0; res.hit = 1'b1; res.action = PW_ACT_TEST_RX;
        corr = 0; blen = 16'd100;
        for (int i = 0; i < 6; i++) begin                         // flow 5: 6 frames before the clear
            res.local_flow_id = 32'd5; key.test_sequence = 64'(i);
            key.test_tx_timestamp = ts - 64'd40; ev = 1'b1;
            @(negedge clk); ts = ts + 1;
        end
        ev = 0; repeat (6) @(negedge clk);
        d_hist = 0; d_hist_en = 1;
        for (int i = 0; i < 10; i++) begin
            res.local_flow_id = 32'd3; key.test_sequence = 64'(i);
            key.test_tx_timestamp = ts - 64'(20 + i); ev = 1'b1;   // latency 20 + i
            clear = (i == 5);
            rd_addr = AW'(5); rd_en = 1'b1;
            @(negedge clk); ts = ts + 1;
            if (i == 5) d_hist = 0;                                // count events after the clear cycle
            if (i == 7) dchk("flow 5 reads blank right after the clear (rx_frames)", longint'(d.rxf), 0);
            if (i == 7) dchk("flow 5 reads blank right after the clear (min latency)", longint'(d.minl), 64'hFFFF_FFFF);
        end
        ev = 0; clear = 0;
        repeat (6) @(negedge clk);
        rd_addr = AW'(3); repeat (3) @(negedge clk);
        dchk("flow 3 rx_frames = events from the one before the clear cycle on", longint'(d.rxf), 6);
        dchk("flow 3 sample_count", longint'(d.samp), 6);
        dchk("flow 3 last_seq", longint'(d.lseq), 9);
        dchk("flow 3 lost (first counted frame sets the baseline)", longint'(d.lost), 0);
        dchk("flow 3 min latency (frame #4)", longint'(d.minl), 24);
        dchk("flow 3 max latency (frame #9)", longint'(d.maxl), 29);
        dchk("flow 3 rx_bytes", longint'(d.rxb), 600);
        dchk("histogram events after the clear = counted frames", longint'(d_hist), 6);
        // Two clears in a row, and events right after: still nothing dropped.
        clear = 1; @(negedge clk); @(negedge clk); clear = 0;
        for (int i = 0; i < 3; i++) begin
            res.local_flow_id = 32'd3; key.test_sequence = 64'(100 + i);
            key.test_tx_timestamp = ts - 64'd7; ev = 1'b1;
            @(negedge clk); ts = ts + 1;
        end
        ev = 0; repeat (6) @(negedge clk);
        dchk("flow 3 after back-to-back clears", longint'(d.rxf), 3);
        // An event two cycles before the clear cycle (being updated in it: void)
        // and one in the clear cycle, same flow, none in between: the later one
        // would be forwarded the earlier one's result, which the clear voided.
        for (int i = 0; i < 4; i++) begin                         // give flow 7 some history
            res.local_flow_id = 32'd7; key.test_sequence = 64'(i);
            key.test_tx_timestamp = ts - 64'd9; ev = 1'b1;
            @(negedge clk); ts = ts + 1;
        end
        ev = 0; repeat (6) @(negedge clk);
        for (int i = 0; i < 3; i++) begin
            res.local_flow_id = 32'd7; key.test_sequence = 64'(10 + i);
            key.test_tx_timestamp = ts - 64'd9;
            ev = (i != 1); clear = (i == 2);
            @(negedge clk); ts = ts + 1;
        end
        ev = 0; clear = 0;
        repeat (6) @(negedge clk);
        rd_addr = AW'(7); repeat (3) @(negedge clk);
        dchk("flow 7: only the event in the clear cycle is counted", longint'(d.rxf), 1);
        dchk("flow 7 last_seq", longint'(d.lseq), 12);
        dchk("flow 7 lost", longint'(d.lost), 0);
        if (d_errors != 0) begin $display("FAIL tb_chk_equiv: %0d clear check(s) failed", d_errors); $fatal(1); end
        $display("PASS tb_chk_equiv: production checker = reference, one cycle later");
        $finish;
    end
endmodule

`default_nettype wire
