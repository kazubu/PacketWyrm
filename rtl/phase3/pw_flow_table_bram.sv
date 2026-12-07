// BRAM-backed flow table for the multi-flow generator (template + patch rows).
//
// The host writes each flow as one PW_FLOW_WROW_WORDS-word row (see
// pw_axis_pkg / csr.h): a 32-word descriptor followed by the header template
// beats. Nothing is decoded here beyond slicing words into their destination:
//
//   * The CSR staging is a 32-bit-word block RAM; the host writes one word per
//     CSR write at offset N*640 + w*4.
//   * On commit, a word-serial walk reads the staging RAM (one word per cycle)
//     and routes each word: descriptor words are collected and, at the end of
//     the row, written to a per-egress-port descriptor RAM plus the SCHEDULING
//     descriptor RAM; template words are collected five at a time and written
//     as one {SEL, M, T} beat into a per-port template RAM.
//   * Each generator knows which slots are its own from mine_o (one bit per
//     slot), reads scheduling descriptors at two addresses of its choice
//     (sched_addr_i -> sched_o, combinational), reads the picked slot's
//     descriptor (rd_addr_i -> rd_desc_o, 1 cycle) and streams the template
//     beats (tmpl_addr_i / tmpl_en_i -> tmpl_o, 1 cycle).
//
// The scheduling descriptors are in a small distributed RAM, not per-slot
// flip-flops; only each slot's valid bit and egress port stay in flip-flops
// (they must reset, and every generator needs all of them at once to know its
// slots). A slot whose valid bit is clear reads as an all-zero descriptor.
//
// A row is live only if its valid bit is set, it carries the row magic, and it
// was written COMPLETELY since the last reset: block RAM keeps its contents
// across a logic reset, so pre-reset bytes must not come back to life on the
// next commit. "Completely" = all used words (descriptor + template), in
// ascending order, which is how the host writes a row; a row that was only
// partly rewritten since reset stays inert rather than mixing in stale words.
// (Once a row is complete, later single-word updates -- e.g. toggling the valid
// bit in word 0 -- are fine.)
//
// Commit transient: the walk takes DEPTH * 160 cycles (~33 us for 32 rows at
// 156.25 MHz). A slot's template beats update as they are walked and its
// descriptor + scheduling entry at the end of its row, so during the walk the
// table is a mix of old and new rows. Configs are committed before a run.

`default_nettype none

import pw_axis_pkg::*;

module pw_flow_table_bram #(
    parameter int ADDR_W   = 20,
    parameter int DEPTH    = 32,
    parameter int PORTS    = 2,                 // independent generator read ports
    parameter logic [ADDR_W-1:0] WIN_BASE    = 20'h2_0000,   // rows: WIN_BASE + row * 640
    // The commit register is not part of the row window any more: it stays at
    // its long-standing address in the low register page.
    parameter logic [ADDR_W-1:0] COMMIT_ADDR = 20'h0_9FFC
) (
    input  wire                  clk,
    input  wire                  rst_n,

    input  wire                  wr_en,
    input  wire [ADDR_W-1:0]     wr_addr,
    input  wire [31:0]           wr_data,

    // Scheduling descriptors: two combinational read ports per generator
    // (ports 2p and 2p+1 belong to generator p), and per generator one bit per
    // slot: the slot is valid and targets that generator's egress port.
    input  wire  [$clog2(DEPTH)-1:0] sched_addr_i [PORTS*2],
    output pw_flow_sched_t           sched_o      [PORTS*2],
    output logic [DEPTH-1:0]         mine_o       [PORTS],

    // Per-generator descriptor read port (registered, 1-cycle latency).
    input  wire  [$clog2(DEPTH)-1:0] rd_addr_i [PORTS],
    output pw_flow_desc_t            rd_desc_o [PORTS],

    // Per-generator template read port: address {slot, beat}, registered
    // output that advances only when tmpl_en_i is high (so the generator can
    // hold a beat under backpressure without the address depending on tready).
    input  wire  [$clog2(DEPTH)+PW_FLOW_BEAT_AW-1:0] tmpl_addr_i [PORTS],
    input  wire                                      tmpl_en_i   [PORTS],
    // Template banks. Each row has two template images; row_bank_o[r] is the
    // one its live descriptor belongs to. A commit walk writes a row's new
    // template into the OTHER bank and flips row_bank_o[r] in the same cycle
    // it switches the row's scheduling entry and descriptor, so the generator
    // -- which names the bank it reads (tmpl_bank_i) and keeps it for the whole
    // frame -- never sees a template that is half old and half new.
    input  wire                                      tmpl_bank_i [PORTS],
    output logic [DEPTH-1:0]                         row_bank_o,
    output pw_flow_tmpl_t                            tmpl_o      [PORTS],

    // Pulses for ONE cycle when a commit is ACCEPTED and the walk BEGINS -- NOT
    // when the live table is fully updated.
    output logic                 commit_pulse_o
);
    localparam int IDXW    = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    localparam int ROW_DW  = PW_FLOW_WROW_WORDS;          // 160 words per row
    localparam int NWORDS  = DEPTH * ROW_DW;              // staging depth
    localparam int WADDR_W = $clog2(NWORDS);
    localparam int WCW     = $clog2(ROW_DW);
    localparam int DESCW   = $bits(pw_flow_desc_t);
    localparam int TMPLW   = $bits(pw_flow_tmpl_t);
    localparam int TAW     = IDXW + PW_FLOW_BEAT_AW;
    localparam int TMPL_END = PW_FLOW_DESC_WORDS + PW_FLOW_TMPL_BEATS * PW_FLOW_BEAT_WORDS;

    // --- CSR staging: a 32-bit-word block RAM --------------------------------
    // Flat word index = (addr - WIN_BASE) >> 2 = row * 160 + word.
    (* ram_style = "block" *) logic [31:0] stg [NWORDS];
    initial begin
        for (int i = 0; i < NWORDS; i++) stg[i] = '0;
    end

    wire [ADDR_W-1:0]  rel           = wr_addr - WIN_BASE;
    wire               is_commit_reg = (wr_addr == COMMIT_ADDR);
    wire               is_row        = (wr_addr >= WIN_BASE) &&
                                       (rel < ADDR_W'(DEPTH * PW_FLOW_WROW_BYTES)) &&
                                       !is_commit_reg;
    wire [WADDR_W-1:0] wword         = rel[2 +: WADDR_W];
    // Row / word-in-row of a staging write: word = row * 160 + w, and
    // 160 = 5 * 32, so row = (word >> 5) / 5 and w = {(word >> 5) % 5, word[4:0]}
    // -- constant divide / modulo of an 8-bit value (a small LUT). Only used by
    // the row-completeness tracker below.
    wire [WADDR_W-6:0] wblk          = wword[WADDR_W-1:5];
    wire [IDXW-1:0]    wrow_idx      = IDXW'(wblk / 5);
    wire [2:0]         wblk_mod      = 3'(wblk % 5);
    wire [7:0]         w_in_row      = {wblk_mod, wword[4:0]};

    // --- commit-walk FSM -----------------------------------------------------
    logic               commit_req;
    logic               walking;
    logic [DEPTH-1:0]   row_written;   // row completely written since the last reset
    logic [IDXW-1:0]    trk_row;       // row currently being written in order
    logic [7:0]         trk_next;      // next expected word of trk_row (0xFF = none)
    logic [WADDR_W:0]   rd_ptr;        // 0..NWORDS (NWORDS = all issued)
    logic [31:0]        stg_q;         // registered staging read data
    logic               rd_vld_d;      // stg_q holds a valid staging word
    logic [WCW-1:0]     w_cnt;         // word-in-row of stg_q
    logic [IDXW-1:0]    r_cnt;         // row of stg_q
    logic [2:0]         part;          // word within the current template beat
    logic [PW_FLOW_BEAT_AW-1:0] beat;  // template beat of stg_q

    logic [PW_FLOW_DESC_WORDS-1:0][31:0] desc_acc;   // descriptor words of the row
    logic [3:0][31:0]                    beat_acc;   // T lo, T hi, M lo, M hi
    logic               row_done;      // desc_acc complete (commit it)
    logic [IDXW-1:0]    row_idx;
    logic               tw_en;         // write one template beat
    logic [TAW:0]       tw_addr;       // {bank, row, beat}
    pw_flow_tmpl_t      tw_data;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            commit_req <= 1'b0; walking <= 1'b0; rd_ptr <= '0;
            rd_vld_d <= 1'b0; row_done <= 1'b0; row_idx <= '0;
            commit_pulse_o <= 1'b0; row_written <= '0; row_bank_o <= '0;
            trk_row <= '0; trk_next <= 8'hFF;
            w_cnt <= '0; r_cnt <= '0; part <= '0; beat <= '0; tw_en <= 1'b0;
        end else begin
            commit_pulse_o <= 1'b0;
            row_done       <= 1'b0;
            tw_en          <= 1'b0;
            // The row whose walk finished last cycle goes live now (scheduling
            // entry + descriptor below); its template bank flips with it.
            if (row_done) row_bank_o[row_idx] <= ~row_bank_o[row_idx];

            // Row-completeness tracker: follow one in-order pass over a row's
            // used words; the row becomes eligible when the pass reaches the end.
            if (wr_en && is_row) begin
                if (w_in_row == 8'd0) begin
                    trk_row  <= wrow_idx;
                    trk_next <= 8'd1;
                end else if (wrow_idx == trk_row && w_in_row == trk_next) begin
                    trk_next <= trk_next + 8'd1;
                    if (w_in_row == 8'(TMPL_END - 1)) row_written[wrow_idx] <= 1'b1;
                end else begin
                    trk_next <= 8'hFF;
                end
            end

            // latch a commit request (write-1 to the commit register)
            if (wr_en && is_commit_reg && wr_data[0]) commit_req <= 1'b1;

            // start / advance the walk
            if (!walking) begin
                if (commit_req) begin
                    walking        <= 1'b1;
                    commit_req     <= 1'b0;
                    rd_ptr         <= '0;
                    commit_pulse_o <= 1'b1;
                end
            end else begin
                if (rd_ptr == (WADDR_W+1)'(NWORDS)) walking <= 1'b0;
                else rd_ptr <= rd_ptr + 1'b1;
            end

            // staging read pipeline (1-cycle RAM latency); rd_vld_d gates stg_q.
            stg_q    <= stg[rd_ptr[WADDR_W-1:0]];
            rd_vld_d <= walking && (rd_ptr < (WADDR_W+1)'(NWORDS));
            if (walking && rd_ptr == '0) begin
                w_cnt <= '0; r_cnt <= '0; part <= '0; beat <= '0;
            end

            // route the word that just arrived
            if (rd_vld_d) begin
                if (w_cnt < WCW'(PW_FLOW_DESC_WORDS)) begin
                    desc_acc[w_cnt[$clog2(PW_FLOW_DESC_WORDS)-1:0]] <= stg_q;
                end else if (w_cnt < WCW'(TMPL_END)) begin
                    if (part == 3'd4) begin
                        tw_en   <= 1'b1;
                        tw_addr <= {~row_bank_o[r_cnt], r_cnt, beat};   // the idle bank
                        tw_data.sel <= stg_q[19:0];
                        tw_data.m   <= {beat_acc[3], beat_acc[2]};
                        tw_data.t   <= {beat_acc[1], beat_acc[0]};
                        part <= '0;
                        beat <= beat + 1'b1;
                    end else begin
                        beat_acc[part[1:0]] <= stg_q;
                        part <= part + 1'b1;
                    end
                end
                if (w_cnt == WCW'(ROW_DW - 1)) begin
                    row_done <= 1'b1;            // desc_acc complete next cycle
                    row_idx  <= r_cnt;
                    w_cnt    <= '0;
                    r_cnt    <= r_cnt + 1'b1;
                    part     <= '0;
                    beat     <= '0;
                end else begin
                    w_cnt <= w_cnt + 1'b1;
                end
            end
        end
    end

    // staging write port (host CSR)
    always_ff @(posedge clk) begin
        if (wr_en && is_row) stg[wword] <= wr_data;
    end

    // --- scheduling descriptors ------------------------------------------------
    localparam int SCHW = $bits(pw_flow_sched_t);
    wire pw_flow_sched_t wsched = pw_flow_sched_unpack(desc_acc, row_written[row_idx]);
    logic [SCHW-1:0]  smem [DEPTH];
    logic [DEPTH-1:0] s_valid;
    logic [3:0]       s_egress [DEPTH];
    always_ff @(posedge clk)
        if (row_done) smem[row_idx] <= wsched;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s_valid <= '0;
            for (int s = 0; s < DEPTH; s++) s_egress[s] <= '0;
        end else if (row_done) begin
            s_valid[row_idx]  <= wsched.valid;
            s_egress[row_idx] <= wsched.egress;
        end
    end
    always_comb begin
        for (int q = 0; q < PORTS*2; q++)
            sched_o[q] = s_valid[sched_addr_i[q]] ? pw_flow_sched_t'(smem[sched_addr_i[q]]) : '0;
        for (int p = 0; p < PORTS; p++)
            for (int s = 0; s < DEPTH; s++)
                mine_o[p][s] = s_valid[s] && (s_egress[s] == 4'(p));
    end

    // --- per-port descriptor + template RAMs ----------------------------------
    // Replicated per generator so each gets independent simple-dual-port RAMs
    // (walk writes, generator reads) with no read arbitration.
    wire pw_flow_desc_t   wdesc      = pw_flow_desc_unpack(desc_acc);
    wire [DESCW-1:0]      wdesc_bits = wdesc;
    wire [TMPLW-1:0]      tw_bits    = tw_data;
    generate
        for (genvar p = 0; p < PORTS; p++) begin : g_bank
            (* ram_style = "block" *) logic [DESCW-1:0] dmem [DEPTH];
            (* ram_style = "block" *) logic [TMPLW-1:0] tmem [1 << (TAW + 1)];
            logic [DESCW-1:0] d_q;
            logic [TMPLW-1:0] t_q;
            initial begin
                for (int i = 0; i < DEPTH; i++)      dmem[i] = '0;
                for (int i = 0; i < (1 << (TAW + 1)); i++) tmem[i] = '0;
            end
            always_ff @(posedge clk) begin
                if (row_done) dmem[row_idx] <= wdesc_bits;
                d_q <= dmem[rd_addr_i[p]];
            end
            always_ff @(posedge clk) begin
                if (tw_en) tmem[tw_addr] <= tw_bits;
                if (tmpl_en_i[p]) t_q <= tmem[{tmpl_bank_i[p], tmpl_addr_i[p]}];
            end
            assign rd_desc_o[p] = pw_flow_desc_t'(d_q);
            assign tmpl_o[p]    = pw_flow_tmpl_t'(t_q);
        end
    endgenerate

endmodule

`default_nettype wire
