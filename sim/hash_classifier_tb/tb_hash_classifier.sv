// Unit testbench for pw_hash_classifier: program table entries (computing the
// bucket with the same hash the DUT uses) + check wide masked-key lookup,
// including a key mask that excludes a randomized field.

`default_nettype none

import pw_classifier_pkg::*;

module tb_hash_classifier;
    localparam int NUM_FLOWS = 32;
    localparam int DEPTH = 128;
    localparam int IDX_W = $clog2(DEPTH);
    localparam int LFW   = $clog2(NUM_FLOWS);
    localparam int KW    = 11;
    localparam int KB    = KW * 32;

    logic clk = 0; always #5 clk = ~clk;
    logic rst_n = 0;

    pw_match_key_t            key;
    logic                     key_valid;
    logic [31:0]              seed;
    logic [KB-1:0]            mask;
    logic                     wr_en;
    logic [IDX_W-1:0]         wr_index;
    logic                     wr_valid;
    logic [KB-1:0]            wr_key;
    logic [KB-1:0]            wr_mask;       // the entry's own mask
    logic [LFW-1:0]           wr_lfid;
    logic                     valid_o;
    logic [LFW-1:0]           lfid_o;

    pw_hash_classifier #(.NUM_FLOWS(NUM_FLOWS), .DEPTH(DEPTH)) dut (
        .clk(clk), .rst_n(rst_n), .key_i(key), .key_valid_i(key_valid), .seed_i(seed),
        .mask_i(mask), .wr_en(wr_en), .wr_index(wr_index), .wr_way(1'b0), .wr_valid(wr_valid),
        .wr_key(wr_key), .wr_mask(wr_mask), .wr_lfid(wr_lfid), .valid_o(valid_o), .local_flow_id_o(lfid_o)
    );

    // Second DUT: 2 entries per bucket (64 buckets -> the same 128 slots). Shares
    // the key / seed / mask stimulus; has its own write port.
    localparam int DEPTH2 = 64;
    localparam int IDX2_W = $clog2(DEPTH2);
    logic              wr2_en;
    logic [IDX2_W-1:0] wr2_index;
    logic              wr2_way;
    logic              wr2_valid;
    logic              valid2_o;
    logic [LFW-1:0]    lfid2_o;
    pw_hash_classifier #(.NUM_FLOWS(NUM_FLOWS), .DEPTH(DEPTH2), .WAYS(2)) dut2 (
        .clk(clk), .rst_n(rst_n), .key_i(key), .key_valid_i(key_valid), .seed_i(seed),
        .mask_i(mask), .wr_en(wr2_en), .wr_index(wr2_index), .wr_way(wr2_way), .wr_valid(wr2_valid),
        .wr_key(wr_key), .wr_mask(wr_mask), .wr_lfid(wr_lfid), .valid_o(valid2_o), .local_flow_id_o(lfid2_o)
    );

    int errors = 0;
    task automatic chk(string what, longint got, longint exp);
        if (got !== exp) begin $display("[FAIL] %s: got=%0d exp=%0d", what, got, exp); errors++; end
        else $display("[ ok ] %s: %0d", what, got);
    endtask

    // build the 11-word key (matches the DUT assemble) for a v4 5-tuple
    function automatic logic [KB-1:0] mk_v4(input logic [31:0] dst, input logic [31:0] src,
                                            input logic [15:0] ld, input logic [15:0] ls,
                                            input logic [7:0] proto);
        logic [31:0] w [KW];
        w[0]=dst; w[1]=0; w[2]=0; w[3]=0;
        w[4]=src; w[5]=0; w[6]=0; w[7]=0;
        w[8]={ls, ld};
        w[9]={3'b0,1'b0,12'b0, 16'h0800};      // ethertype IPv4, no vlan
        w[10]={24'b0, proto};
        return {w[10],w[9],w[8],w[7],w[6],w[5],w[4],w[3],w[2],w[1],w[0]};
    endfunction
    function automatic logic [KB-1:0] mk_v6(input logic [127:0] dst, input logic [127:0] src,
                                            input logic [15:0] ld, input logic [15:0] ls,
                                            input logic [7:0] proto);
        logic [31:0] w [KW];
        w[0]=dst[31:0]; w[1]=dst[63:32]; w[2]=dst[95:64]; w[3]=dst[127:96];
        w[4]=src[31:0]; w[5]=src[63:32]; w[6]=src[95:64]; w[7]=src[127:96];
        w[8]={ls, ld};
        w[9]={16'b0, 16'h86DD};
        w[10]={24'b0, proto};
        return {w[10],w[9],w[8],w[7],w[6],w[5],w[4],w[3],w[2],w[1],w[0]};
    endfunction
    // Reference fold, written the plain bit-serial way (the DUT uses precomputed
    // XOR rows): CRC-32, reflected 0xEDB88320, init/xorout all-ones, key bit 0
    // first == zlib crc32 over the words as little-endian bytes.
    function automatic logic [31:0] crc_of(input logic [KB-1:0] mk);
        logic [31:0] c; logic fb;
        c = 32'hFFFF_FFFF;
        for (int i = 0; i < KB; i++) begin
            fb = c[0] ^ mk[i];
            c  = {1'b0, c[31:1]} ^ (fb ? 32'hEDB8_8320 : 32'h0);
        end
        return ~c;
    endfunction
    function automatic logic [31:0] prod_of(input logic [KB-1:0] mk, input logic [31:0] sd);
        return crc_of(mk) * (sd | 32'd1);
    endfunction
    function automatic logic [IDX_W-1:0] idx_of(input logic [KB-1:0] mk, input logic [31:0] sd);
        logic [31:0] prod; prod = prod_of(mk, sd);
        return prod[31 -: IDX_W];
    endfunction
    function automatic logic [IDX2_W-1:0] idx2_of(input logic [KB-1:0] mk, input logic [31:0] sd);
        logic [31:0] prod; prod = prod_of(mk, sd);
        return prod[31 -: IDX2_W];
    endfunction

    task automatic prog(input logic [KB-1:0] k, input int lf);  // k already masked
        @(negedge clk);
        wr_en=1; wr_index=idx_of(k, seed); wr_valid=1; wr_key=k; wr_mask=mask; wr_lfid=lf[LFW-1:0];
        @(negedge clk); wr_en=0;
    endtask
    // An entry with its own mask: stored key = k & em, bucket from k under the
    // index mask (which must be a subset of em).
    task automatic progm(input logic [KB-1:0] k, input logic [KB-1:0] em, input int lf);
        @(negedge clk);
        wr_en=1; wr_index=idx_of(k & mask, seed); wr_valid=1; wr_key=k & em; wr_mask=em; wr_lfid=lf[LFW-1:0];
        @(negedge clk); wr_en=0;
    endtask
    task automatic lookup(input logic [31:0] dst, input logic [31:0] src,
                          input logic [15:0] ld, input logic [15:0] ls, input logic [7:0] proto);
        @(negedge clk);
        key='0; key.is_ipv4=1; key.ipv4_dst=dst; key.ipv4_src=src;
        key.l4_dst=ld; key.l4_src=ls; key.l3_proto=proto; key.ethertype=16'h0800;
        key_valid=1; @(negedge clk); key_valid=0;
        @(negedge clk); @(negedge clk); @(negedge clk);   // latency 4 (k32 fold register stage added)
    endtask

    task automatic prog2(input logic [KB-1:0] k, input int lf, input logic way, input logic v);
        @(negedge clk);
        wr2_en=1; wr2_index=idx2_of(k, seed); wr2_way=way; wr2_valid=v; wr_key=k; wr_mask=mask; wr_lfid=lf[LFW-1:0];
        @(negedge clk); wr2_en=0;
    endtask
    task automatic lookup6(input logic [127:0] dst, input logic [127:0] src,
                           input logic [15:0] ld, input logic [15:0] ls, input logic [7:0] proto);
        @(negedge clk);
        key='0; key.is_ipv6=1; key.ipv6_dst=dst; key.ipv6_src=src;
        key.l4_dst=ld; key.l4_src=ls; key.l3_proto=proto; key.ethertype=16'h86DD;
        key_valid=1; @(negedge clk); key_valid=0;
        @(negedge clk);
        fold_seen = dut.k32_q;                             // the DUT's fold register
        @(negedge clk); @(negedge clk);
    endtask

    logic [31:0]   fold_seen;
    logic [KB-1:0] kA, kB, kC, kD, kE;
    localparam logic [127:0] V6_SRC  = 128'h2001_0db8_0001_0000_0000_0000_0000_0001;
    localparam logic [127:0] V6_DSTC = 128'h2001_0db8_0002_0000_0000_0000_0000_0002;
    // ... and a destination that differs from V6_DSTC by the CRC generator
    // polynomial (33 bits from key bit 0), so the two keys have the SAME CRC-32.
    localparam logic [127:0] V6_DSTD = 128'h2001_0db8_0002_0000_0000_0001_db71_0643;
    initial begin
        wr2_en=0; wr2_index=0; wr2_way=0; wr2_valid=0;
        key='0; key_valid=0; seed=32'h9E3779B1; mask='1;   // full mask = exact 5-tuple
        wr_en=0; wr_index=0; wr_valid=0; wr_key=0; wr_mask='1; wr_lfid=0;
        repeat (3) @(negedge clk); rst_n=1; @(negedge clk);

        // --- exact full 5-tuple ---
        kA = mk_v4(32'hC000_0202, 32'hC000_0201, 16'd50001, 16'd49152, 8'd17);
        prog(kA, 5);
        lookup(32'hC000_0202, 32'hC000_0201, 16'd50001, 16'd49152, 8'd17);
        chk("exact hit", valid_o, 1);
        chk("exact lfid", lfid_o, 5);
        // different SRC IP -> different key -> miss (src IP is in the key now)
        lookup(32'hC000_0202, 32'hC000_02FF, 16'd50001, 16'd49152, 8'd17);
        chk("src-ip differs miss", valid_o, 0);

        // --- key mask: exclude src port (word8 high 16) + src IP (words 4..7) ---
        // so flows differing only in src port / src IP still classify.
        @(negedge clk);
        mask = '1;
        mask[8*32+16 +: 16] = 16'h0000;        // mask out l4_src (word8 [31:16])
        for (int i=4;i<8;i++) mask[i*32 +: 32] = 32'h0; // mask out l3_src
        @(negedge clk);
        kB = mk_v4(32'hC000_0203, 32'h0, 16'd50002, 16'd0, 8'd17) & mask; // src masked off
        prog(kB, 9);
        // lookup with ARBITRARY src ip + src port -> still hits (masked out)
        lookup(32'hC000_0203, 32'hDEAD_BEEF, 16'd50002, 16'hAAAA, 8'd17);
        chk("masked src hit", valid_o, 1);
        chk("masked src lfid", lfid_o, 9);
        // but a different dst port still misses (dst port is kept)
        lookup(32'hC000_0203, 32'hDEAD_BEEF, 16'd59999, 16'hAAAA, 8'd17);
        chk("masked dst-port differs miss", valid_o, 0);

        // --- per-entry masks under that index mask (src address and src port do
        // not pick the bucket). Entry X keys on everything, entry Y ignores the
        // source, entry Z also ignores the low byte of the destination port. ---
        begin
            automatic logic [KB-1:0] emz = mask;
            emz[8*32 +: 8] = 8'h00;
            progm(mk_v4(32'hC000_020A, 32'hC000_0201, 16'd50010, 16'd49152, 8'd17), '1,   21);
            progm(mk_v4(32'hC000_020B, 32'hC000_0201, 16'd50011, 16'd49152, 8'd17), mask, 22);
            // Z: the index mask has to leave out what Z ignores, or Z's frames
            // would land in other buckets -- narrow it, then program Z.
            @(negedge clk); mask = emz; @(negedge clk);
            progm(mk_v4(32'hC000_020C, 32'hC000_0201, 16'hC400, 16'd49152, 8'd17), emz,  23);
            @(negedge clk);
            mask = '1; mask[8*32+16 +: 16] = 16'h0000;
            for (int i=4;i<8;i++) mask[i*32 +: 32] = 32'h0;
            @(negedge clk);
        end
        lookup(32'hC000_020A, 32'hC000_0201, 16'd50010, 16'd49152, 8'd17);
        chk("entry mask: X exact hit", valid_o, 1);  chk("entry mask: X lfid", lfid_o, 21);
        lookup(32'hC000_020A, 32'hC000_02EE, 16'd50010, 16'd49152, 8'd17);
        chk("entry mask: X keys on src ip although the index mask does not", valid_o, 0);
        lookup(32'hC000_020A, 32'hC000_0201, 16'd50010, 16'd40000, 8'd17);
        chk("entry mask: X keys on src port", valid_o, 0);
        lookup(32'hC000_020B, 32'hDEAD_BEEF, 16'd50011, 16'h1234, 8'd17);
        chk("entry mask: Y ignores the source", valid_o, 1);  chk("entry mask: Y lfid", lfid_o, 22);
        lookup(32'hC000_020B, 32'hDEAD_BEEF, 16'd50012, 16'h1234, 8'd17);
        chk("entry mask: Y keys on dst port", valid_o, 0);
        // Z under its own (narrower) index mask
        @(negedge clk); mask[8*32 +: 8] = 8'h00; @(negedge clk);
        lookup(32'hC000_020C, 32'h0A00_0001, 16'hC4A7, 16'h1234, 8'd17);
        chk("entry mask: Z ignores the dst port's low byte", valid_o, 1);  chk("entry mask: Z lfid", lfid_o, 23);
        lookup(32'hC000_020C, 32'h0A00_0001, 16'hC5A7, 16'h1234, 8'd17);
        chk("entry mask: Z keys on the dst port's high byte", valid_o, 0);

        // --- the fold is CRC-32, pinned to zlib values (not just self-consistent) ---
        @(negedge clk); mask = '1; @(negedge clk);
        chk("ref crc: v4 5-tuple", crc_of(kA), 32'h654E_971E);
        chk("ref crc: all-zero key", crc_of('0), 32'h8324_661C);
        chk("ref crc: all-ones key", crc_of('1), 32'h9AC3_8E3D);
        kC = mk_v6(V6_DSTC, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        kD = mk_v6(V6_DSTD, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("ref crc: v6 key C", crc_of(kC), 32'h43C4_C143);
        chk("ref crc: v6 key D (generator apart) equals C", crc_of(kD), 32'h43C4_C143);
        lookup6(V6_DSTC, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("dut fold: v6 key C", fold_seen, 32'h43C4_C143);
        lookup6(V6_DSTD, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("dut fold: v6 key D", fold_seen, 32'h43C4_C143);
        // The pair that cancelled under the old XOR fold (src .1/.3, dst port
        // 1000/1002) now has different folds.
        kE = mk_v4(32'hC633_6402, 32'hC000_0201, 16'd1000, 16'd49152, 8'd17);
        kB = mk_v4(32'hC633_6402, 32'hC000_0203, 16'd1002, 16'd49152, 8'd17);
        chk("xor-cancelling pair separates", (crc_of(kE) != crc_of(kB)) ? 1 : 0, 1);

        // --- direct-indexed table with the new fold: program + hit both v6 keys
        // one at a time (they share a bucket for every seed) ---
        prog(kC, 3);
        lookup6(V6_DSTC, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("1-way: C hits", valid_o, 1);  chk("1-way: C lfid", lfid_o, 3);
        lookup6(V6_DSTD, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("1-way: D (same bucket, other key) misses", valid_o, 0);

        // --- 2 entries per bucket: C and D live in the same bucket, one per way ---
        chk("same bucket (2-way)", (idx2_of(kC, seed) == idx2_of(kD, seed)) ? 1 : 0, 1);
        prog2(kC, 7, 1'b0, 1'b1);
        prog2(kD, 11, 1'b1, 1'b1);
        lookup6(V6_DSTC, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("2-way: C hits", valid2_o, 1); chk("2-way: C lfid", lfid2_o, 7);
        lookup6(V6_DSTD, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("2-way: D hits", valid2_o, 1); chk("2-way: D lfid", lfid2_o, 11);
        lookup6(V6_DSTD, V6_SRC, 16'd50002, 16'd49152, 8'd17);
        chk("2-way: other key misses", valid2_o, 0);
        // a key stored only in way 1
        prog2(kA, 21, 1'b1, 1'b1);
        lookup(32'hC000_0202, 32'hC000_0201, 16'd50001, 16'd49152, 8'd17);
        chk("2-way: way-1-only hit", valid2_o, 1); chk("2-way: way-1-only lfid", lfid2_o, 21);
        // invalidating way 1 of C/D's bucket removes D only
        prog2(kD, 0, 1'b1, 1'b0);
        lookup6(V6_DSTD, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("2-way: D gone after invalidate", valid2_o, 0);
        lookup6(V6_DSTC, V6_SRC, 16'd50001, 16'd49152, 8'd17);
        chk("2-way: C still hits", valid2_o, 1); chk("2-way: C lfid still", lfid2_o, 7);

        if (errors == 0) $display("ALL HASH_CLASSIFIER SCENARIOS PASS");
        else begin $display("FAILED with %0d errors", errors); $fatal; end
        $finish;
    end
    initial begin #200000; $display("WATCHDOG"); $fatal; end
endmodule

`default_nettype wire
