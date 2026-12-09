// PacketWyrm Phase 3 packet bus.
//
// For the skeleton data plane we carry an entire frame as a single
// wide transaction. The byte payload is a packed array of bytes so
// consumers can use `f.data[12]` as natural byte indexing. That
// sidesteps two problems we hit: the simulator mishandles
// runtime bit-slicing of wide packed vectors, and it cannot pass
// unpacked structs through ports cleanly. Phase 2/3 production RTL
// narrows the bus to 64 bits at 156.25 MHz with proper SOP/EOP.

`ifndef PW_AXIS_PKG_SV
`define PW_AXIS_PKG_SV

package pw_axis_pkg;

    parameter int PW_FRAME_MAX_BYTES = 1536;
    parameter int PW_FRAME_LEN_W     = $clog2(PW_FRAME_MAX_BYTES + 1);

    typedef logic [7:0] pw_byte_t;
    typedef pw_byte_t [PW_FRAME_MAX_BYTES-1:0] pw_frame_data_t;

    typedef struct packed {
        pw_frame_data_t              data;
        logic [PW_FRAME_LEN_W-1:0]   len;
        logic [3:0]                  ingress_port;
    } pw_frame_t;

    function automatic pw_frame_t pw_frame_zero();
        pw_frame_t f;
        f      = '0;
        return f;
    endfunction

    // Fractional bits of the generator's token rate (flow row word
    // PW_FLOW_W_TOKENS, bytes per cycle) and of its bucket levels. Must match
    // PWFPGA_TOKENS_FRAC_BITS in csr.h; announced by PW_CAP_RATE_Q24.
    parameter int PW_TOK_FRAC = 24;

    // Compact per-slot SCHEDULING descriptor. The flow table keeps an array
    // of these in flip-flops (one per slot, all slots visible every cycle) so
    // the generator's eligibility / round-robin pick / token bucket can run
    // without reading the wide row. The wide frame-content fields live in a
    // BRAM read only for the picked slot (see pw_flow_table_bram). cost/cap are
    // Q16.16 (frame_bytes<<16 / burst<<16), precomputed at table-commit time.
    typedef struct packed {
        logic        valid;       // enable && tx_enable
        logic [3:0]  egress;      // egress local port this flow drives
        logic [31:0] tokens_fp;   // Q8.PW_TOK_FRAC bytes/cycle (token refill rate)
        logic [31:0] cap;         // token-bucket cap, Q16.16 (burst<<16)
        logic [31:0] cost;        // one frame's token cost, Q16.16 (bytes<<16)
        // Variable frame length: the generator sweeps the emitted total L2
        // frame length len_min -> len_max by len_step (wrapping). RFC2544 uses
        // a fixed size (min==max); a min<max range gives IMIX/staircase sizing.
        // Held in the (FF) scheduling descriptor so the per-slot sweep needs no
        // BRAM read. 0 / sub-minimum values clamp to the minimum legal frame.
        logic [15:0] len_min;
        logic [15:0] len_max;
        logic [15:0] len_step;
        logic [11:0] ovh;         // header overhead bytes (0-payload frame); the
                                  // generator derives L4 payload = frame_len - ovh
        logic [1:0]  frame_template;  // 0 TEST / 1 L4RAW / 2 L3RAW / 3 L2RAW.
                                  // Selects the per-frame payload floor (TEST
                                  // reserves 32B for the test header; raw = 0)
                                  // in the generator's stage-A length math.
    } pw_flow_sched_t;

    // One generator flow slot, decoded from a flow-window row. The
    // multi-flow generator (pw_flow_gen_multi) holds an array of these per
    // egress port and round-robins the ones whose egress matches.
    typedef struct packed {
        logic        valid;       // enable && tx_enable
        logic [3:0]  egress;      // egress local port this flow drives
        logic [31:0] flow_id;     // emitted test-header flow_id
        logic [31:0] tokens_fp;   // Q16.16 bytes/cycle
        logic [15:0] burst;       // token-bucket cap, bytes
        logic [47:0] src_mac;
        logic [47:0] dst_mac;
        logic        vlan_en;
        logic [11:0] vlan_id;
        logic [31:0] src_ipv4;
        logic [31:0] dst_ipv4;
        logic [15:0] udp_sp;
        logic [15:0] udp_dp;
        logic [7:0]  dscp;      // 6-bit DSCP in [7:2]; emitted as IPv4 TOS /
                                // IPv6 traffic class (no effect on UDP csum).
        logic [7:0]  ttl;       // IPv4 TTL / IPv6 hop limit.
        // Variable total L2 frame length: emitted length sweeps min->max by
        // step (wrapping). min==max gives a fixed size (RFC2544). The L4 payload
        // is (frame_len - headers); the pad beyond the 32-byte test header is
        // zero, so it adds nothing to the UDP checksum (only the length fields
        // change). Sub-minimum values clamp to the smallest legal frame.
        logic [15:0] frame_len_min;
        logic [15:0] frame_len_max;
        logic [15:0] frame_len_step;
        // Per-field modifiers (commercial-gen "field modifier"): vary the
        // masked bits of a header field per emitted frame so one slot looks
        // like many flows to the DUT. mode: 0=static, 1=increment, 2=random.
        // Rotated bits are driven by the slot's per-frame sequence number
        // (increment = seq, random = scrambled seq) -> no extra per-slot
        // state. The test header (magic/flow_id/seq/ts) is NOT modified, so
        // RX loss/latency measurement is unaffected; the IPv4/IPv6 checksums
        // are recomputed from the modified addresses. The src/dst address
        // modifiers apply to the flow's active family: the 32-bit IPv4 address
        // for v4 flows, or the low 32 bits of the IPv6 address for v6 flows
        // (the host/interface-ID portion -- enough for DUT hashing / ECMP).
        logic [1:0]  sip_mod;   logic [31:0] sip_mask;
        logic [1:0]  dip_mod;   logic [31:0] dip_mask;
        // Full 128-bit IPv6 address modifiers: sip_mask/dip_mask hold address
        // bits [31:0] (also the IPv4 mask); these *_mask_hi hold bits [127:32].
        // The full v6 mask = {*_mask_hi, *_mask}. Zero (default) = low-32-only
        // (back-compatible with the original v6 host-ID rotation).
        logic [95:0] sip_mask_hi;
        logic [95:0] dip_mask_hi;
        // L4 protocol: 17 = UDP (default), 6 = TCP (stateless segment gen).
        // tcp_flags is the fixed TCP flags byte (default 0x02 = SYN); ignored
        // for UDP. seq/ack/window are fixed-form (see pw_flow_gen_multi).
        logic [7:0]  l4_proto;
        logic [7:0]  tcp_flags;
        logic [1:0]  sp_mod;    logic [15:0] sp_mask;
        logic [1:0]  dp_mod;    logic [15:0] dp_mask;
        // MAC / VLAN modifiers (same scheme; not in any checksum -- the
        // generator just rewrites the Ethernet header bytes).
        logic [1:0]  smac_mod;  logic [47:0] smac_mask;
        logic [1:0]  dmac_mod;  logic [47:0] dmac_mask;
        logic [1:0]  vlan_mod;  logic [15:0] vlan_mask;   // low 12 bits used
        // IPv6: when is_v6, the slot emits an IPv6/UDP frame (0x86DD, 40-byte
        // header, correct non-zero UDP checksum) using these addresses.
        logic         is_v6;
        logic [127:0] ipv6_src;
        logic [127:0] ipv6_dst;
        // Encapsulation: wrap the inner frame in an outer L3 + tunnel header.
        // encap_type 0=none/1=ipip/2=gre/3=etherip; outer_v6 selects the outer
        // L3 family (independent of is_v6). rx_tunneled is informational.
        logic [1:0]   encap_type;
        logic         outer_v6;
        logic         rx_tunneled;
        logic [7:0]   outer_ttl;
        logic [7:0]   outer_dscp;
        logic [31:0]  outer_src_ipv4;
        logic [31:0]  outer_dst_ipv4;
        logic [127:0] outer_ipv6_src;
        logic [127:0] outer_ipv6_dst;
        // EtherIP inner-Ethernet MAC (compiler fills from inner_l2 or the flow
        // MAC). Not modified by the field modifiers.
        logic [47:0]  inner_src_mac;
        logic [47:0]  inner_dst_mac;
        // Frame template: which layers the generator emits (see
        // enum pwfpga_frame_template). 0 TEST (full + 32B test hdr) / 1 L4RAW
        // (full headers, raw payload, no test hdr) / 2 L3RAW (Eth[+vlan]+IP+
        // payload) / 3 L2RAW (Eth[+vlan]+ethertype+payload). Raw templates
        // never carry encap. l2_ethertype overrides the L2RAW ethertype (0 =>
        // IP-family default: 0x0800 v4 / 0x86DD v6, per is_v6); ignored for
        // other templates.
        logic [1:0]   frame_template;
        logic [15:0]  l2_ethertype;
    } pw_flow_row_t;

    parameter int PW_FLOW_ROW_BYTES = 256;   // wire stride (struct pwfpga_flow_config)

    // Decode one 256-byte flow-table wire row (byte k in row[k*8 +: 8]) into the
    // generator's pw_flow_row_t. Single source of truth shared by the legacy
    // pw_flow_window decode and the BRAM-backed pw_flow_table_bram commit walk.
    function automatic pw_flow_row_t pw_decode_flow_row(input logic [PW_FLOW_ROW_BYTES*8-1:0] row);
        pw_flow_row_t f;
        f = '0;
        f.valid     = row[0*8 +: 8] & row[90*8 +: 8];      // enable && tx_enable
        f.egress    = row[1*8 +: 4];
        f.flow_id   = {row[5*8 +: 8], row[4*8 +: 8], row[3*8 +: 8], row[2*8 +: 8]};
        f.tokens_fp = {row[78*8 +: 8], row[77*8 +: 8], row[76*8 +: 8], row[75*8 +: 8]};
        f.burst     = {row[80*8 +: 8], row[79*8 +: 8]};
        f.src_mac   = {row[20*8 +: 8], row[21*8 +: 8], row[22*8 +: 8],
                       row[23*8 +: 8], row[24*8 +: 8], row[25*8 +: 8]};
        f.dst_mac   = {row[14*8 +: 8], row[15*8 +: 8], row[16*8 +: 8],
                       row[17*8 +: 8], row[18*8 +: 8], row[19*8 +: 8]};
        f.vlan_en   = row[26*8 +: 1];
        f.vlan_id   = {row[28*8 +: 4], row[27*8 +: 8]};
        f.src_ipv4  = {row[34*8 +: 8], row[33*8 +: 8], row[32*8 +: 8], row[31*8 +: 8]};
        f.dst_ipv4  = {row[38*8 +: 8], row[37*8 +: 8], row[36*8 +: 8], row[35*8 +: 8]};
        f.udp_sp    = {row[42*8 +: 8], row[41*8 +: 8]};
        f.udp_dp    = {row[44*8 +: 8], row[43*8 +: 8]};
        f.dscp      = row[39*8 +: 8];
        f.ttl       = row[40*8 +: 8];
        f.frame_len_min  = {row[46*8 +: 8], row[45*8 +: 8]};
        f.frame_len_max  = {row[48*8 +: 8], row[47*8 +: 8]};
        f.frame_len_step = {row[50*8 +: 8], row[49*8 +: 8]};
        f.sip_mod   = row[92*8 +: 2];
        f.sip_mask  = {row[96*8 +: 8], row[95*8 +: 8], row[94*8 +: 8], row[93*8 +: 8]};
        f.dip_mod   = row[97*8 +: 2];
        f.dip_mask  = {row[101*8 +: 8], row[100*8 +: 8], row[99*8 +: 8], row[98*8 +: 8]};
        f.sp_mod    = row[102*8 +: 2];
        f.sp_mask   = {row[104*8 +: 8], row[103*8 +: 8]};
        f.dp_mod    = row[105*8 +: 2];
        f.dp_mask   = {row[107*8 +: 8], row[106*8 +: 8]};
        f.smac_mod  = row[140*8 +: 2];
        f.smac_mask = {row[141*8 +: 8], row[142*8 +: 8], row[143*8 +: 8],
                       row[144*8 +: 8], row[145*8 +: 8], row[146*8 +: 8]};
        f.dmac_mod  = row[147*8 +: 2];
        f.dmac_mask = {row[148*8 +: 8], row[149*8 +: 8], row[150*8 +: 8],
                       row[151*8 +: 8], row[152*8 +: 8], row[153*8 +: 8]};
        f.vlan_mod  = row[154*8 +: 2];
        f.vlan_mask = {row[156*8 +: 8], row[155*8 +: 8]};
        f.is_v6     = (row[30*8 +: 8] == 8'd6);
        for (int b = 0; b < 16; b++) begin
            f.ipv6_src[127 - b*8 -: 8] = row[(108+b)*8 +: 8];
            f.ipv6_dst[127 - b*8 -: 8] = row[(124+b)*8 +: 8];
        end
        f.encap_type    = row[157*8 +: 2];
        f.outer_v6      = (row[158*8 +: 8] == 8'd6);
        f.rx_tunneled   = row[159*8 +: 1];
        f.outer_ttl     = row[160*8 +: 8];
        f.outer_dscp    = row[161*8 +: 8];
        f.outer_src_ipv4 = {row[165*8 +: 8], row[164*8 +: 8], row[163*8 +: 8], row[162*8 +: 8]};
        f.outer_dst_ipv4 = {row[169*8 +: 8], row[168*8 +: 8], row[167*8 +: 8], row[166*8 +: 8]};
        for (int b = 0; b < 16; b++) begin
            f.outer_ipv6_src[127 - b*8 -: 8] = row[(170+b)*8 +: 8];
            f.outer_ipv6_dst[127 - b*8 -: 8] = row[(186+b)*8 +: 8];
        end
        f.inner_dst_mac = {row[202*8 +: 8], row[203*8 +: 8], row[204*8 +: 8],
                           row[205*8 +: 8], row[206*8 +: 8], row[207*8 +: 8]};
        f.inner_src_mac = {row[208*8 +: 8], row[209*8 +: 8], row[210*8 +: 8],
                           row[211*8 +: 8], row[212*8 +: 8], row[213*8 +: 8]};
        // IPv6 mask high 96 bits (address [127:32]); little-endian like sip_mask
        // (low byte = address bit 32). Bytes 214..225 (src), 226..237 (dst).
        for (int b = 0; b < 12; b++) begin
            f.sip_mask_hi[b*8 +: 8] = row[(214+b)*8 +: 8];
            f.dip_mask_hi[b*8 +: 8] = row[(226+b)*8 +: 8];
        end
        // L4 protocol (byte 238): normalize 6 -> TCP, anything else -> UDP (so a
        // zero from an old/short row means UDP, never "protocol 0").
        f.l4_proto  = (row[238*8 +: 8] == 8'd6) ? 8'd6 : 8'd17;
        f.tcp_flags = row[239*8 +: 8];
        // Frame template (byte 240, low 2 bits) + L2RAW ethertype (bytes
        // 242..243, little-endian like the other 16-bit fields).
        f.frame_template = row[240*8 +: 2];
        f.l2_ethertype   = {row[243*8 +: 8], row[242*8 +: 8]};
        return f;
    endfunction

    // On-wire frame length (bytes) of a decoded row, accounting for VLAN, inner
    // L3 family, encapsulation and the frame template. `payload` is the raw
    // bytes after the last emitted header (for TEST that region begins with the
    // 32-byte test header). Mirrors pw_flow_gen_multi's build() layout (the
    // generator's token cost / overhead). The Ethernet header (14 B) includes
    // the 2-byte ethertype for all templates. Raw L2/L3 templates never carry
    // encapsulation (validator-enforced).
    function automatic int pw_frame_bytes(input pw_flow_row_t r, input int payload);
        int inner, enc_hdr, l2;
        l2 = 14 + (r.vlan_en ? 4 : 0);
        // L2RAW: Ethernet [+VLAN] + raw payload.
        if (r.frame_template == 2'd3)
            return l2 + payload;
        // L3RAW: Ethernet [+VLAN] + inner IP + raw payload (no L4).
        if (r.frame_template == 2'd2)
            return l2 + (r.is_v6 ? 40 : 20) + payload;
        // TEST (0) / L4RAW (1): full inner IP + L4 (+ optional encap).
        inner = (r.is_v6 ? 40 : 20) + (r.l4_proto == 8'd6 ? 20 : 8) + payload;
        case (r.encap_type)
            2'd2:    enc_hdr = 4;
            2'd3:    enc_hdr = 16;
            default: enc_hdr = 0;
        endcase
        if (r.encap_type == 2'd0)
            return l2 + inner;
        else
            return l2 + (r.outer_v6 ? 40 : 20) + enc_hdr + inner;
    endfunction

    // =====================================================================
    // Template + patch flow rows (the generator's wire format).
    //
    // The host compiles each flow into finished header bytes (the template),
    // a per-16-bit-lane patch instruction, and pre-folded length / checksum
    // bases (sw/libpacketwyrm/src/flow_template.c; layout in csr.h). The FPGA
    // never lays out a header: per beat it reads {T, M, SEL} from block RAM
    // and emits  T ^ (M & D[SEL])  -- see pw_flow_gen_multi.
    //
    // One wire row = PW_FLOW_WROW_WORDS little-endian 32-bit words:
    //   words 0..31   descriptor (scheduling + per-frame arithmetic operands)
    //   words 32..151 PW_FLOW_TMPL_BEATS template beats x 5 words
    //                 {T[31:0], T[63:32], M[31:0], M[63:32], SEL[19:0]}
    //   words 152..159 unused (row 31's last word is the commit register)
    // (pw_flow_row_t / pw_decode_flow_row above are the PRE-template structured
    // row; kept for the legacy pw_flow_window and the simulation reference.)
    // =====================================================================
    parameter int PW_FLOW_WROW_WORDS   = 160;
    parameter int PW_FLOW_WROW_BYTES   = PW_FLOW_WROW_WORDS * 4;
    parameter int PW_FLOW_DESC_WORDS   = 32;
    parameter int PW_FLOW_TMPL_BEATS   = 24;     // 192 template bytes
    parameter int PW_FLOW_BEAT_WORDS   = 5;
    parameter int PW_FLOW_BEAT_AW      = 5;      // beat index width in the template RAM
    parameter logic [31:0] PW_FLOW_ROW_MAGIC = 32'h5057_5431;   // "PWT1", word 15

    // Patch sources (5-bit SEL per 16-bit lane). Must match enum pwfpga_patch_src.
    parameter logic [4:0] PW_PSRC_NONE   = 5'd0;
    parameter logic [4:0] PW_PSRC_SEQ0   = 5'd1;   // seq[15:0]
    parameter logic [4:0] PW_PSRC_SEQ1   = 5'd2;   // seq[31:16]
    parameter logic [4:0] PW_PSRC_SEQ2   = 5'd3;   // seq[47:32]
    parameter logic [4:0] PW_PSRC_SEQ3   = 5'd4;   // seq[63:48]
    parameter logic [4:0] PW_PSRC_SEQ1P1 = 5'd5;   // (seq[31:0] + 1<<28)[31:16]
    parameter logic [4:0] PW_PSRC_SEQ1P2 = 5'd6;   // (seq[31:0] + 2<<28)[31:16]
    parameter logic [4:0] PW_PSRC_SEQ1P3 = 5'd7;   // (seq[31:0] + 3<<28)[31:16]
    parameter logic [4:0] PW_PSRC_SCR0   = 5'd8;   // xorshift32(seq[31:0])[15:0]
    parameter logic [4:0] PW_PSRC_SCR1   = 5'd9;   // xorshift32(seq[31:0])[31:16]
    parameter logic [4:0] PW_PSRC_SCRH0  = 5'd10;  // xorshift32(seq[63:32])[15:0]
    parameter logic [4:0] PW_PSRC_SCRP   = 5'd11;  // xorshift32(seq[31:0])[18:3]
    parameter logic [4:0] PW_PSRC_TS0    = 5'd12;  // launch timestamp[15:0] .. [63:48]
    parameter logic [4:0] PW_PSRC_TS1    = 5'd13;
    parameter logic [4:0] PW_PSRC_TS2    = 5'd14;
    parameter logic [4:0] PW_PSRC_TS3    = 5'd15;
    parameter logic [4:0] PW_PSRC_LEN0   = 5'd16;  // len_base[n] + payload length
    parameter logic [4:0] PW_PSRC_LEN1   = 5'd17;
    parameter logic [4:0] PW_PSRC_LEN2   = 5'd18;
    parameter logic [4:0] PW_PSRC_CSUM0  = 5'd19;  // ~fold(csum_base[0] + paylen)
    parameter logic [4:0] PW_PSRC_CSUM1  = 5'd20;  // ~fold(csum_base[1] + paylen + addr lanes 0,4)
    parameter logic [4:0] PW_PSRC_L4CSUM = 5'd21;  // partial L4 checksum
    parameter int         PW_PSRC_COUNT  = 22;

    // Per-flow operands of the per-frame arithmetic (block RAM, read for the
    // picked slot only). No header field appears here -- only what the length
    // and checksum deltas need.
    typedef struct packed {
        logic [31:0]      tokens_fp;      // Q8.PW_TOK_FRAC bytes/cycle
        logic [1:0]       frame_template; // 0 TEST (stampable) / raw
        // Checksum lanes: each is one modified 32-bit address word that feeds
        // the L4 pseudo-header sum (lanes 0 and 4 also the inner IPv4 header
        // checksum). value = (rand ? xorshift32(seq) ^ k : seq + off<<28) & mask.
        logic [7:0][31:0] lane_mask;
        logic [7:0][31:0] lane_k;
        logic [7:0]       lane_rand;
        logic [7:0][1:0]  lane_off;
        // L4 port modifiers (16-bit): value = (rand ? scr[18:3] : seq[15:0]) & mask.
        logic [1:0][15:0] p_mask;
        logic [1:0]       p_rand;
        logic [2:0][15:0] len_base;       // LENn = len_base[n] + payload length
        logic [1:0][15:0] csum_base;      // folded static IPv4 header sums
        logic [15:0]      l4_base;        // folded static L4 partial sum
        logic [1:0]       l4_len_mul;     // payload length counted 0/1/2 times
        logic             l4_add_seq64;   // + the four seq words (test header)
        logic             l4_add_seq32;   // + seq[31:0] words (TCP sequence)
    } pw_flow_desc_t;

    // One template beat: 8 header bytes, their patch mask, and the source of
    // each of the four 16-bit lanes (lane l = bytes 2l, 2l+1; big-endian value).
    typedef struct packed {
        logic [3:0][4:0] sel;
        logic [63:0]     m;
        logic [63:0]     t;
    } pw_flow_tmpl_t;

    // Descriptor words (word i in w[i]) -> generator descriptor.
    function automatic pw_flow_desc_t pw_flow_desc_unpack(
            input logic [PW_FLOW_DESC_WORDS-1:0][31:0] w);
        pw_flow_desc_t d;
        d = '0;
        d.tokens_fp      = w[1];
        d.frame_template = w[0][9:8];
        for (int i = 0; i < 8; i++) begin
            d.lane_mask[i] = w[16 + i];
            d.lane_k[i]    = w[24 + i];
            d.lane_rand[i] = w[9][i];
            d.lane_off[i]  = w[9][8 + 2*i +: 2];
        end
        d.p_mask[0]    = w[8][15:0];
        d.p_mask[1]    = w[8][31:16];
        d.p_rand       = w[9][25:24];
        d.len_base[0]  = w[5][15:0];
        d.len_base[1]  = w[5][31:16];
        d.len_base[2]  = w[6][15:0];
        d.csum_base[0] = w[7][15:0];
        d.csum_base[1] = w[7][31:16];
        d.l4_base      = w[4][31:16];
        d.l4_len_mul   = w[9][27:26];
        d.l4_add_seq64 = w[9][28];
        d.l4_add_seq32 = w[9][29];
        return d;
    endfunction

    // Descriptor words -> scheduling descriptor. `ok` gates validity (row magic
    // present and the row was written since reset).
    function automatic pw_flow_sched_t pw_flow_sched_unpack(
            input logic [PW_FLOW_DESC_WORDS-1:0][31:0] w, input logic ok);
        pw_flow_sched_t s;
        s = '0;
        s.valid          = w[0][0] && ok && (w[15] == PW_FLOW_ROW_MAGIC);
        s.egress         = w[0][7:4];
        s.frame_template = w[0][9:8];
        s.ovh            = w[0][27:16];
        s.tokens_fp      = w[1];
        s.cap            = {w[2][15:0],  16'h0};
        s.cost           = {w[2][31:16], 16'h0};
        s.len_min        = w[3][15:0];
        s.len_max        = w[3][31:16];
        s.len_step       = w[4][15:0];
        return s;
    endfunction

    // xorshift32 -- the "random" modifier stream (bit-exact with the host).
    function automatic logic [31:0] pw_xorshift32(input logic [31:0] x);
        logic [31:0] v;
        v = x ^ (x << 13);
        v = v ^ (v >> 17);
        v = v ^ (v << 5);
        return v;
    endfunction

endpackage : pw_axis_pkg


`endif
