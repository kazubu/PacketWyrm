// RX-checker equivalence: the production pw_test_rx_checker_bram vs the frozen
// reference (sim/ref/pw_test_rx_checker_bram_ref.sv), given the same events,
// compared on every output every cycle.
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
    out_t r, d;

`define CHK_PORTS(o) ( \
        .clk(clk), .rst_n(rst_n), .clear_i(clear), .timestamp_i(ts), .lat_correction_i(corr), \
        .key_i(key), .result_i(res), .event_valid_i(ev), .byte_len_i(blen), \
        .hist_ev_o(o.hist_ev), .hist_flow_o(o.hist_flow), .hist_bucket_o(o.hist_bucket), \
        .lost_event_o(o.lost_event), .rd_addr_i(rd_addr), .rd_en_i(rd_en), .rd_valid_o(o.rd_valid), \
        .rd_rx_frames_o(o.rxf), .rd_rx_bytes_o(o.rxb), .rd_lost_o(o.lost), .rd_duplicate_o(o.dup), \
        .rd_out_of_order_o(o.ooo), .rd_last_seq_o(o.lseq), .rd_min_latency_o(o.minl), \
        .rd_max_latency_o(o.maxl), .rd_sum_latency_o(o.suml), .rd_sample_count_o(o.samp), \
        .rd_jitter_min_o(o.jmin), .rd_jitter_max_o(o.jmax), .rd_jitter_sum_o(o.jsum))
    pw_test_rx_checker_bram_ref #(.NUM_FLOWS(NUM_FLOWS), .NUM_BUCKETS(NUM_BUCKETS)) u_ref `CHK_PORTS(r);
    pw_test_rx_checker_bram     #(.NUM_FLOWS(NUM_FLOWS), .NUM_BUCKETS(NUM_BUCKETS)) u_dut `CHK_PORTS(d);

    int unsigned mism = 0, n_ev = 0, n_same = 0, n_lost = 0;
    logic [AW-1:0] last_flow; logic last_ev = 0;
    always_ff @(posedge clk) if (rst_n) begin
        if (r !== d) begin
            if (mism < 10) $display("[MISMATCH] @%0t", $time);
            mism <= mism + 1;
        end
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
    initial begin
        if (!$value$plusargs("cycles=%d", n_cycles)) n_cycles = 400000;
        if (!$value$plusargs("seed=%d", rng)) rng = 32'h0C0FFEE5;
        if (rng == 0) rng = 1;
        clear = 0; ts = 64'd1000; corr = 0; key = '0; res = '0; ev = 0; blen = 0; rd_addr = 0; rd_en = 0;
        for (int i = 0; i < NUM_FLOWS; i++) seqn[i] = 0;
        for (int c = 0; c < n_cycles; c++) begin
            automatic int unsigned q = rnd();
            automatic int unsigned f;
            automatic int unsigned nfl = ((c / 3000) % 3 == 0) ? 2 : ((c / 3000) % 3 == 1) ? 4 : NUM_FLOWS;
            rst_n = !(c < 4 || (q >> 4) % 40000 == 0);
            clear = ((q >> 8) % 5000 == 0);
            ts    = ts + 64'(1 + (q & 3));
            corr  = ((q >> 12) % 64 == 0) ? 64'(longint'(int'(rnd()) % 2000)) : corr;
            q = rnd();
            f = (q >> 2) % nfl;
            ev = ((c / 500) % 4 == 3) ? (q[0] & q[1]) : 1'b1;      // mostly back to back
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
        if (n_same < 10000 || n_lost < 1000) begin $display("FAIL tb_chk_equiv: stimulus too weak"); $fatal(1); end
        $display("PASS tb_chk_equiv: reference and production checker identical");
        $finish;
    end
endmodule

`default_nettype wire
