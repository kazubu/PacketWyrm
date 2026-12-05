// Stats-snapshot equivalence: the production pw_stats_snapshot vs the frozen
// reference (sim/ref/pw_stats_snapshot_ref.sv), driven identically, compared on
// rd_data_o and flow_rd_addr_o every cycle.
//
// Stimulus: every counter input changes every cycle (so a row captured one
// cycle early or late is caught); triggers at random, including while a walk is
// in progress and back to back; resets, including mid-walk; the read address
// roams the whole window every cycle -- port block, every flow row (dense
// around valid rows), unaligned addresses, and addresses past the end.
//
//   +cycles=N  (default 300000)     +seed=N

`default_nettype none

module tb_stats_equiv;
    localparam int PORTS = 2, NUM_FLOWS = 32;

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic        trig;
    logic [31:0] port_drops [PORTS], link_up [PORTS], link_down [PORTS], bll [PORTS];
    logic [31:0] unm [PORTS], uctx [PORTS], ufid [PORTS];
    logic [47:0] rxf [PORTS], rxb [PORTS], txf [PORTS], txb [PORTS], fcs [PORTS];
    logic [63:0] f_rx, f_lost, f_dup, f_ooo, f_lseq, f_min, f_max, f_sum, f_samp, f_txb, f_rxb, f_jsum;
    logic [47:0] f_tx;
    logic [31:0] f_jmin, f_jmax;
    logic [15:0] rd_addr;
    logic [31:0] r_data, d_data;
    logic [$clog2(NUM_FLOWS)-1:0] r_fa, d_fa;

`define SS_PORTS(fa, data) ( \
        .clk(clk), .rst_n(rst_n), .trigger_i(trig), \
        .port_drops_i(port_drops), .rx_frames_i(rxf), .rx_bytes_i(rxb), .tx_frames_i(txf), \
        .tx_bytes_i(txb), .rx_fcs_err_i(fcs), .link_up_cnt_i(link_up), .link_down_cnt_i(link_down), \
        .block_lock_loss_i(bll), .rx_unmatched_i(unm), .last_unmatched_ctx_i(uctx), \
        .last_unmatched_fid_i(ufid), \
        .flow_rd_addr_o(fa), .flow_rx_i(f_rx), .flow_lost_i(f_lost), .flow_dup_i(f_dup), \
        .flow_ooo_i(f_ooo), .flow_last_seq_i(f_lseq), .flow_min_lat_i(f_min), .flow_max_lat_i(f_max), \
        .flow_sum_lat_i(f_sum), .flow_samples_i(f_samp), .flow_tx_i(f_tx), .flow_tx_bytes_i(f_txb), \
        .flow_rx_bytes_i(f_rxb), .flow_jit_min_i(f_jmin), .flow_jit_max_i(f_jmax), .flow_jit_sum_i(f_jsum), \
        .rd_addr_i(rd_addr), .rd_data_o(data))
    pw_stats_snapshot_ref #(.PORTS(PORTS), .NUM_FLOWS(NUM_FLOWS)) u_ref `SS_PORTS(r_fa, r_data);
    pw_stats_snapshot     #(.PORTS(PORTS), .NUM_FLOWS(NUM_FLOWS)) u_dut `SS_PORTS(d_fa, d_data);

    int unsigned mism = 0, n_nonzero = 0, n_trig = 0;
    // Compare just before the clock edge: rd_data_o is combinational from
    // rd_addr_i, which the stimulus changes on the falling edge.
    always @(posedge clk) begin
        if (r_data !== d_data || r_fa !== d_fa) begin
            if (mism < 10) $display("[MISMATCH] @%0t addr=%04x ref=%08x dut=%08x  fa ref=%0d dut=%0d",
                                    $time, rd_addr, r_data, d_data, r_fa, d_fa);
            mism <= mism + 1;
        end
        if (rd_addr >= 16'h100 && r_data != 0) n_nonzero <= n_nonzero + 1;
        if (trig && rst_n) n_trig <= n_trig + 1;
    end

    int unsigned rng;
    function automatic int unsigned rnd();
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
        return rng;
    endfunction
    function automatic logic [63:0] r64(); return {rnd(), rnd()}; endfunction

    int n_cycles;
    initial begin
        if (!$value$plusargs("cycles=%d", n_cycles)) n_cycles = 300000;
        if (!$value$plusargs("seed=%d", rng)) rng = 32'hABCD_0123;
        if (rng == 0) rng = 1;
        trig = 0; rd_addr = 0;
        for (int c = 0; c < n_cycles; c++) begin
            automatic int unsigned r = rnd();
            for (int p = 0; p < PORTS; p++) begin
                port_drops[p] = rnd(); link_up[p] = rnd(); link_down[p] = rnd(); bll[p] = rnd();
                unm[p] = rnd(); uctx[p] = rnd(); ufid[p] = rnd();
                rxf[p] = 48'(r64()); rxb[p] = 48'(r64()); txf[p] = 48'(r64()); txb[p] = 48'(r64());
                fcs[p] = 48'(r64());
            end
            f_rx = r64(); f_lost = r64(); f_dup = r64(); f_ooo = r64(); f_lseq = r64();
            f_min = r64(); f_max = r64(); f_sum = r64(); f_samp = r64(); f_txb = r64();
            f_rxb = r64(); f_jsum = r64(); f_tx = 48'(r64()); f_jmin = rnd(); f_jmax = rnd();
            // Triggers: sparse, in bursts (mid-walk retrigger), or back to back.
            case ((c / 2000) % 4)
                0:       trig = (r % 97 == 0);
                1:       trig = (r % 11 == 0);
                2:       trig = (r % 3 == 0);
                default: trig = (r % 400 == 0);
            endcase
            // Reset: at the start, and now and then (often mid-walk).
            rst_n = !(c < 4 || (r >> 8) % 3000 == 0);
            // Read address.
            r = rnd();
            case (r % 8)
                0:       rd_addr = 16'(r >> 8);                              // anywhere, unaligned
                1:       rd_addr = 16'((r >> 8) % 16'h100);                   // port block
                2:       rd_addr = 16'(16'h100 + NUM_FLOWS * 128 - 16 + (r >> 8) % 64);  // around the end
                default: rd_addr = 16'(16'h100 + ((r >> 8) % (NUM_FLOWS * 128)));        // flow rows
            endcase
            @(negedge clk);
        end
        $display("stats equivalence: %0d cycles, %0d triggers, %0d non-zero flow-row reads",
                 n_cycles, n_trig, n_nonzero);
        if (mism != 0) begin $display("FAIL tb_stats_equiv: %0d mismatching cycles", mism); $fatal(1); end
        if (n_nonzero < 10000 || n_trig < 1000) begin $display("FAIL tb_stats_equiv: stimulus too weak"); $fatal(1); end
        $display("PASS tb_stats_equiv: reference and production snapshot identical");
        $finish;
    end
endmodule

`default_nettype wire
