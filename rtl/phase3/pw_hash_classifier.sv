// PacketWyrm hash exact-match classifier -- high-count payload-agnostic flows.
//
// Classifies a frame by an EXACT, MASKED match on a WIDE multi-field header key,
// scaling to the checker's NUM_FLOWS without the field classifier's comparator
// cap (and without the test-header flow_id the flow-id map needs -- so the
// payload is free). It is the "exact table" back-end of the generic classifier
// (docs/design/generic-classifier.md), the header-keyed analogue of
// pw_flowid_map.
//
// Key = 11 field-aligned 32-bit words (so HW/SW build them identically, no
// bit-straddling): l3_dst (words 0..3, IPv4 dst in word0), l3_src (4..7),
// {l4_src,l4_dst} (8), {vlan,ethertype} (9), {0,l3_proto} (10).
//
// Two masks select which key bits participate:
//   - every ENTRY carries its own mask, used in the verify: an entry hits when
//     (frame_key ^ stored_key) & entry_mask == 0. Masking out a field excludes it
//     from that flow's match; masking out the bits a generator modifier
//     randomizes lets the flow still classify. Flows may differ in it.
//   - one INDEX mask per card (mask_i) is applied before hashing: the lookup has
//     to find the bucket before it can read any per-entry state, so the bucket
//     can only depend on bits that EVERY entry keys on. SW sets it to the AND of
//     the entry masks, and makes sure no two entries can match the same frame.
//
// Bucketed BRAM hash table (1 read + WAYS masked-key verifies, NOT a NUM_FLOWS-way
// parallel match, so it routes):
//   k32   = CRC-32 of the 11 masked words (reflected 0xEDB88320, init/xorout
//           all-ones; == zlib crc32 over the words as little-endian bytes, word 0
//           first). It only COMPRESSES the 352-bit key to the multiplier's width.
//           A plain XOR of the words was used before: differences in two fields
//           then cancelled (src .1/.3 with dst port 1000/1002), and since the seed
//           only scales k32 those flows shared a bucket for EVERY seed. CRC-32
//           separates any two keys that differ in a few bits.
//   index = (k32 * (seed|1))[31:0] >> (32 - IDX_W)   (Dietzfelbinger multiply-
//           shift; the seed changes the collision pattern, so SW can place the
//           configured keys with at most WAYS per bucket)
//   mem[way][index] = {valid, entry_mask(11 words), stored_key(11 words),
//                      local_flow_id}
//   hit    = any way: valid && ((stored_key ^ frame_key) & entry_mask) == 0
//            (exact on the bits the entry keys on, no misclassify; SW stores
//            key & entry_mask and never lets two entries match one frame)
//
// WAYS (entries per bucket, a power of two, default 1) is the knob for packing
// more flows into the table later: every way is one more copy of the entry RAM
// (the RAM is WIDTH-bound, ~10 RAMB36 per way) and one more 352-bit comparator,
// read at the same index in the same cycle, so the latency does not change. With
// WAYS = 1 this is exactly the direct-indexed table.
//
// Latency is 4 clocks measured from the cycle key_i/key_valid_i are presented
// to the cycle valid_o/local_flow_id_o are valid: cycle 0 captures the masked
// key (mkey_q1 = assemble+mask), cycle 1 registers the XOR-fold (k32_q) and
// carries the frame key (key_q1b), cycle 2 reads the BRAM at the multiply-shifted
// index (rd_q) + holds the key (key_q), cycle 3 verifies + registers the result.
// The two register stages split the dp_clk path
// key->assemble->mask | ->fold | ->multiply->BRAM-address into three short hops
// (fold and multiply no longer share a cone -- that combined cone was the
// dp_clk-critical path). The data plane delays the field classifier + flow-id map
// results so all three classification paths stay aligned (at 4 from key_valid) at
// the precedence mux.

`default_nettype none

import pw_classifier_pkg::*;

module pw_hash_classifier #(
    parameter int NUM_FLOWS = 32,
    parameter int DEPTH     = 128,   // buckets
    parameter int WAYS      = 1      // entries per bucket (power of two)
) (
    input  wire                          clk,
    input  wire                          rst_n,

    input  pw_match_key_t                key_i,
    input  wire                          key_valid_i,
    input  wire [31:0]                   seed_i,        // (seed|1) is the multiplier
    input  wire [351:0]                  mask_i,        // index (hash) mask (11 words)

    // Table programming: mem[wr_way][wr_index] = {wr_valid, wr_mask, wr_key,
    // wr_lfid}. wr_key is the key already ANDed with wr_mask; SW computes
    // wr_index with the same hash over key & mask_i and picks a free way.
    input  wire                          wr_en,
    input  wire [$clog2(DEPTH)-1:0]      wr_index,
    input  wire [((WAYS > 1) ? $clog2(WAYS) : 1)-1:0] wr_way,
    input  wire                          wr_valid,
    input  wire [351:0]                  wr_key,
    input  wire [351:0]                  wr_mask,       // the entry's own mask
    input  wire [$clog2(NUM_FLOWS)-1:0]  wr_lfid,

    output logic                         valid_o,
    output logic [$clog2(NUM_FLOWS)-1:0] local_flow_id_o
);
    localparam int IDX_W = $clog2(DEPTH);
    localparam int LFW   = $clog2(NUM_FLOWS);
    localparam int KW    = 11;                 // key words
    localparam int KB    = KW * 32;            // 352
    localparam int EW    = 1 + KB + KB + LFW;   // {valid, mask, key, lfid}

    // ---- assemble the 11 field-aligned key words from canonical fields ----
    function automatic logic [KB-1:0] assemble(input pw_match_key_t k);
        logic [127:0] l3dst, l3src;
        logic [31:0]  w [KW];
        l3dst = k.is_ipv6 ? k.ipv6_dst : {96'b0, k.ipv4_dst};
        l3src = k.is_ipv6 ? k.ipv6_src : {96'b0, k.ipv4_src};
        w[0]  = l3dst[31:0];   w[1] = l3dst[63:32];  w[2] = l3dst[95:64];  w[3] = l3dst[127:96];
        w[4]  = l3src[31:0];   w[5] = l3src[63:32];  w[6] = l3src[95:64];  w[7] = l3src[127:96];
        w[8]  = {k.l4_src, k.l4_dst};
        w[9]  = {3'b0, k.inner_vlan_valid, k.vlan_id[11:0], k.ethertype};
        w[10] = {24'b0, k.l3_proto};
        return {w[10], w[9], w[8], w[7], w[6], w[5], w[4], w[3], w[2], w[1], w[0]};
    endfunction

    // ---- hash split into two pipelineable halves ----
    // fold: CRC-32 of the masked key, bit 0 of word 0 first. A CRC is affine over
    // GF(2): k32[j] = ^(mkey & FOLD_ROW[j]) ^ FOLD_C[j]. The rows are worked out
    // once at elaboration (the bit-serial CRC of each single key bit), so
    // synthesis sees 32 plain reduction-XORs (balanced trees over about half the
    // key bits each) and no 352-step serial chain.
    localparam logic [31:0] CRC_POLY = 32'hEDB8_8320;   // reflected CRC-32
    // Linear part of the CRC for a key with only bit `pos` set (zero init, no
    // final inversion): the 32 output bits that key bit `pos` toggles.
    function automatic logic [31:0] fold_unit(input int pos);
        logic [31:0] c;
        logic        fb;
        c = 32'h0;
        for (int i = 0; i < KB; i++) begin
            fb = c[0] ^ (i == pos);
            c  = {1'b0, c[31:1]} ^ (fb ? CRC_POLY : 32'h0);
        end
        return c;
    endfunction
    // FOLD_ROW[j*KB + i] = 1 when key bit i feeds output bit j.
    function automatic logic [32*KB-1:0] fold_rows();
        logic [32*KB-1:0] r;
        logic [31:0]      u;
        /* verilator lint_off WIDTHCONCAT */
        r = '0;
        /* verilator lint_on WIDTHCONCAT */
        for (int i = 0; i < KB; i++) begin
            u = fold_unit(i);
            for (int j = 0; j < 32; j++) r[j*KB + i] = u[j];
        end
        return r;
    endfunction
    function automatic logic [31:0] fold_const();        // CRC of the all-zero key
        logic [31:0] c;
        logic        fb;
        c = 32'hFFFF_FFFF;
        for (int i = 0; i < KB; i++) begin
            fb = c[0];
            c  = {1'b0, c[31:1]} ^ (fb ? CRC_POLY : 32'h0);
        end
        return ~c;
    endfunction
    localparam logic [32*KB-1:0] FOLD_ROW = fold_rows();
    localparam logic [31:0]      FOLD_C   = fold_const();
    function automatic logic [31:0] fold(input logic [KB-1:0] mkey);
        logic [31:0] k32;
        for (int j = 0; j < 32; j++) k32[j] = (^(mkey & FOLD_ROW[j*KB +: KB])) ^ FOLD_C[j];
        return k32;
    endfunction
    // mulshift: Dietzfelbinger multiply-shift to IDX_W bits (the 32x32 DSP).
    function automatic logic [IDX_W-1:0] mulshift(input logic [31:0] k32,
                                                  input logic [31:0] seed);
        logic [31:0] prod;
        prod = k32 * (seed | 32'd1);
        return prod[31 -: IDX_W];
    endfunction

    wire [KB-1:0] rkey_c = assemble(key_i);            // frame key (combinational)
    wire [KB-1:0] mkey_c = rkey_c & mask_i;            // ... under the index mask

    // ---- stage 1: register the masked key (assemble[is_ipv6 mux] + mask land
    // here). RESET-LESS pure data pipeline reg, gated downstream by kv1 (which IS
    // reset), so its reset value is don't-care; init '0 = GSR/power-up only. ----
    // The whole key rides along (rkey_q1) for the per-entry verify, which may
    // look at bits the index mask leaves out.
    logic [KB-1:0] mkey_q1 = '0;
    logic [KB-1:0] rkey_q1 = '0;
    logic          kv1;
    always_ff @(posedge clk) begin mkey_q1 <= mkey_c; rkey_q1 <= rkey_c; end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) kv1 <= 1'b0; else kv1 <= key_valid_i;
    end

    // ---- stage 1b: register the fold result (k32_q) on its OWN cycle, and
    // carry the full masked key (key_q1b) + valid (kv1b) alongside. This is the
    // dp_clk timing fix: previously fold+multiply+BRAM-address were one combinational
    // cone (mkey_q1 -> XOR-fold -> 32x32 multiply -> BRAM ADDR) and that was THE
    // dp_clk-critical path (post-route WNS went negative on a full resynth). Splitting
    // the fold off into its own register leaves stage 1b = just the fold's XOR trees
    // and stage 2 = just multiply->BRAM-address, both comfortably short; it also gives
    // the multiply a clean registered A operand (k32_q) so the DSP can pack its input
    // register (clears the DPIR-2 / SYNTH-10 hints). Costs one cycle of latency
    // (3->4); the data plane realigns the field classifier + flow-id map by +1 to
    // match. k32_q / key_q1b are RESET-LESS data pipeline regs (gated by kv1b).
    logic [31:0]   k32_q  = '0;
    logic [KB-1:0] key_q1b = '0;
    logic          kv1b;
    always_ff @(posedge clk) begin k32_q <= fold(mkey_q1); key_q1b <= rkey_q1; end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) kv1b <= 1'b0; else kv1b <= kv1;
    end

    // ---- BRAM table: one entry RAM per way, each with a write port + a
    // registered read port (stage 2). The read address is just the multiply-shift
    // of the registered fold (no fold in this cone), so the path k32_q ->
    // multiply -> BRAM ADDR is short. All ways are read at the same index. ----
    wire [IDX_W-1:0] rd_index = mulshift(k32_q, seed_i);
    logic [EW-1:0]   rd_q [WAYS];
    generate
        genvar gw;
        for (gw = 0; gw < WAYS; gw++) begin : g_way
            (* ram_style = "block" *) logic [EW-1:0] mem [DEPTH];
            initial for (int i = 0; i < DEPTH; i++) mem[i] = '0;
            wire we = wr_en && ((WAYS == 1) || (int'(wr_way) == gw));
            always_ff @(posedge clk) begin
                if (we) mem[wr_index] <= {wr_valid, wr_mask, wr_key, wr_lfid[LFW-1:0]};
                rd_q[gw] <= mem[rd_index];
            end
        end
    endgenerate

    // ---- stage 2: hold the frame key + valid alongside the BRAM read ----
    logic [KB-1:0] key_q;
    logic          kv_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin key_q <= '0; kv_q <= 1'b0; end
        else        begin key_q <= key_q1b; kv_q <= kv1b; end
    end

    // ---- stage 3: verify per way under the entry's own mask + register result.
    // SW never lets two entries match one frame, so at most one way hits and the
    // lfids can be OR-ed. ----
    logic           hit_c;
    logic [LFW-1:0] lfid_c;
    always_comb begin
        hit_c  = 1'b0;
        lfid_c = '0;
        for (int w = 0; w < WAYS; w++)
            if (rd_q[w][EW-1] &&
                (((rd_q[w][LFW +: KB] ^ key_q) & rd_q[w][LFW+KB +: KB]) == '0)) begin
                hit_c  = 1'b1;
                lfid_c = lfid_c | rd_q[w][LFW-1:0];
            end
        // One way: pass the stored lfid straight through (don't-care on a miss),
        // exactly the direct-indexed table's output register.
        if (WAYS == 1) lfid_c = rd_q[0][LFW-1:0];
    end
    initial begin
        if (WAYS < 1 || (WAYS & (WAYS - 1)) != 0) $error("pw_hash_classifier: WAYS must be a power of two");
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin valid_o <= 1'b0; local_flow_id_o <= '0; end
        else begin
            valid_o         <= kv_q && hit_c;
            local_flow_id_o <= lfid_c;
        end
    end

endmodule

`default_nettype wire
