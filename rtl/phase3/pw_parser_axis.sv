// PacketWyrm frame parser -- 64-bit AXIS streaming version.
//
// Captures the first HDR_BYTES header bytes of each frame from a 64-bit
// AXIS stream into a packed byte buffer, then runs the same parse as
// pw_parser at end-of-frame to produce a registered pw_match_key_t +
// key_valid pulse. No wide frame bus -- the rest of the payload just
// streams past uncaptured.

`default_nettype none

import pw_classifier_pkg::*;

module pw_parser_axis #(
    // 176 captures the deepest inner test header we can decapsulate: VLAN +
    // IPv6 outer (40) + EtherIP (2) + inner Ethernet (14) + IPv6 inner (40) +
    // TCP (20) + 32-byte test header = 166 bytes. (TCP's 20-byte L4 is the worst
    // case; the deepest UDP header is 154.) Matches the production HDR_BYTES that
    // pw_data_plane_axis passes -- keep the two in step so a standalone/direct
    // instantiation captures the same depth.
    parameter int HDR_BYTES = 176
) (
    input  wire           clk,
    input  wire           rst_n,

    // 64-bit AXIS ingress
    input  wire [63:0]    s_tdata,
    input  wire [7:0]     s_tkeep,
    input  wire           s_tvalid,
    output wire           s_tready,
    input  wire           s_tlast,
    input  wire [3:0]     ingress_port_i,

    // RX ingress wire-timestamp: the free-running counter sampled in the MAC
    // RX clock domain at the frame's wire arrival (board top), constant for the
    // whole frame. Carried through the parse pipeline so it lands aligned with
    // key_valid_o -- the RX checker uses it as the true wire-to-wire RX time
    // (frame-size independent, unlike a dp_clk timestamp taken post-FIFO). Tie
    // to 0 where unused; rx_wire_ts_o then just mirrors it.
    input  wire [63:0]    rx_wire_ts_i,

    output pw_match_key_t key_o,
    output logic          key_valid_o,
    output logic [63:0]   rx_wire_ts_o,  // aligned with key_valid_o
    output logic [15:0]   frame_len_o,   // this frame's L2 byte length, aligned with key_valid_o

    // Captured header byte-window + inner-frame base offset, aligned with
    // key_valid_o, for the generic slice classifier (pw_slice_classifier).
    // window_o[b] is frame byte b (post-capture); base_o = inner L3 start so
    // slice offsets are relative to the decapsulated inner frame.
    output logic [HDR_BYTES-1:0][7:0] window_o,
    output logic [15:0]               base_o
);
    localparam logic [31:0] PW_TEST_HDR_MAGIC   = 32'hA502_7E57;
    localparam logic [15:0] ETHERTYPE_VLAN      = 16'h8100;
    localparam logic [15:0] ETHERTYPE_QINQ_88A8 = 16'h88A8;
    localparam logic [15:0] ETHERTYPE_QINQ_9100 = 16'h9100;
    localparam logic [15:0] ETHERTYPE_IPV4      = 16'h0800;
    localparam logic [15:0] ETHERTYPE_IPV6      = 16'h86DD;
    localparam logic [15:0] ETHERTYPE_ARP       = 16'h0806;
    localparam logic [7:0]  IPV4_PROTO_ICMP     = 8'd1;
    localparam logic [7:0]  IPV4_PROTO_TCP      = 8'd6;
    localparam logic [7:0]  IPV4_PROTO_UDP      = 8'd17;
    localparam logic [7:0]  IPV4_PROTO_OSPF     = 8'd89;
    localparam logic [7:0]  IPV6_NH_ICMP6       = 8'd58;

    assign s_tready = 1'b1;  // checker path never backpressures

    // --- capture header bytes from the stream ------------------------------
    logic [HDR_BYTES-1:0][7:0] hdr;
    logic [15:0]               byte_off;     // bytes captured so far this frame
    logic [15:0]               frame_len_q;  // total bytes of the frame just ended
    logic [3:0]                ingress_q;
    logic                      eof_q;        // parse trigger (1 cycle after tlast)
    logic [63:0]               wts_q;        // RX wire-ts of the frame ending now
                                             // (frame-constant; latched at EOF)

    // Header byte at 14 + 4*k + c (0 beyond the capture; never reached by a
    // read that is used).
    function automatic logic [7:0] hsel(input logic [HDR_BYTES-1:0][7:0] h,
                                        input logic [6:0] k, input int c);
        int idx;
        idx = 14 + 4 * int'(k) + c;
        return (idx < HDR_BYTES) ? h[idx] : 8'h00;
    endfunction

    function automatic int popk(input logic [7:0] kp);
        int n; n = 0;
        for (int i = 0; i < 8; i++) if (kp[i]) n++;
        return n;
    endfunction

    // Header capture. A frame's beats are all full except possibly the last
    // (AXI-Stream as the MAC RX FIFO delivers it), so beat n always carries
    // frame bytes 8n..8n+7: byte b is written from lane b%8 during beat b/8.
    // Each header byte therefore has ONE data source and a write enable -- no
    // per-byte 8:1 data mux and no 16-bit offset compare (the former
    // hdr[byte_off + k] indexing cost ~8 LUTs per captured bit). The beat
    // counter saturates past the capture depth. hdr has no reset (it is not
    // cleared between frames either; the parse stages guard on frame length).
    localparam int CAP_BEATS = (HDR_BYTES + 7) / 8;
    localparam int BEATW     = $clog2(CAP_BEATS + 1);
    logic [BEATW-1:0] beat_q;   // index of the beat arriving now (saturating)

    always_ff @(posedge clk) begin
        if (rst_n && s_tvalid && s_tready)
            for (int b = 0; b < HDR_BYTES; b++)
                if (beat_q == BEATW'(b / 8) && s_tkeep[b % 8])
                    hdr[b] <= s_tdata[(b % 8)*8 +: 8];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            byte_off <= '0; frame_len_q <= '0; eof_q <= 1'b0; ingress_q <= '0;
            wts_q <= '0; beat_q <= '0;
        end else begin
            eof_q <= 1'b0;
            if (s_tvalid && s_tready) begin
                if (s_tlast) begin
                    frame_len_q <= byte_off + 16'(popk(s_tkeep));
                    ingress_q   <= ingress_port_i;
                    eof_q       <= 1'b1;
                    byte_off    <= '0;
                    beat_q      <= '0;
                    // rx_wire_ts_i is frame-constant (held on tuser by the RX
                    // FIFO), so latching it at the EOF beat captures this frame's
                    // wire arrival time unambiguously (no SOF/next-frame race).
                    wts_q       <= rx_wire_ts_i;
                end else begin
                    byte_off <= byte_off + 16'(popk(s_tkeep));
                    if (beat_q != BEATW'(CAP_BEATS)) beat_q <= beat_q + 1'b1;
                end
            end
        end
    end

    // --- parse, pipelined into THREE stages to close dp_clk timing ----------
    // Stage A : L2 framing + encap descent -> eff_off + inner family + L2 key.
    // Stage A2: inner (effective) L3/L4 parse at eff_off -> full key + pay_off.
    // Stage B : test-header field extraction at the payload offset.
    // The encap descent (variable eff_off over the 160-byte header + the
    // flen-guarded length checks) made the old single Stage A ~18 logic levels
    // -- the dp_clk-critical path; splitting the descent (A) from the inner
    // parse (A2) roughly halves it. The extra cycle is self-contained: all
    // downstream alignment (classifier latency, the data plane's SAF decision
    // delay) is relative to key_valid_o.
    pw_match_key_t             keyA;       // L2 fields + is_ipv4/is_ipv6 (inner)
    logic                      validA;     // frame processed (eof_q && len ok)
    logic [15:0]               eff_offA;   // inner L3 start
    // The inner L3 start is always 14 + 4*k: the L2 header is 14 / 18 / 22 bytes,
    // an outer IP header 4*IHL (or 40) and a tunnel header 0 / 4 / 16. Stage A
    // registers k next to eff_off, and the later stages index the held header
    // with it (hsel): a byte at "inner start + c" is then one of the few
    // reachable positions 14 + 4k + c, not any of the HDR_BYTES positions a
    // 16-bit offset could name -- which is what those reads used to synthesize.
    logic [4:0]                eff_kA;     // (eff_offA - 14) / 4
    logic                      inner_v4A, inner_v6A;
    logic [15:0]               flenA;      // frame_len carried to Stage A2
    logic [HDR_BYTES-1:0][7:0] hdrA;       // header snapshot carried forward
    logic [63:0]               wtsA;       // RX wire-ts carried alongside the key

    always_ff @(posedge clk or negedge rst_n) begin
        automatic pw_match_key_t k;
        automatic logic [15:0]   etype0;
        automatic int            l3_off, flen;
        // Encapsulation descent: detect an outer tunnel (IPIP/GRE/EtherIP) and
        // re-base the L3/L4 parse onto the inner frame so the classifier keys on
        // the inner test flow. eff_off = inner L3 start; inner_v4/v6 = inner fam.
        // (The inner L3/L4 parse itself runs in Stage A2 off the registered
        // eff_off, breaking the long descent->parse path.)
        automatic logic          outer_v4, outer_v6, inner_v4, inner_v6;
        automatic logic [7:0]    o_proto;
        automatic logic [1:0]    enc;        // 0 none / 1 ipip / 2 gre / 3 etherip
        automatic int            o_hlen, enc_hlen, eff_off;
        automatic logic [4:0]    l3k, eff_k;   // (l3_off - 14)/4, (eff_off - 14)/4
        automatic logic [15:0]   gre_pt, eip_et;
        automatic logic          gre_flagged;
        automatic logic          proc;       // frame processed -> Stage A2 parses

        if (!rst_n) begin
            keyA <= '0; validA <= 1'b0; eff_offA <= '0; eff_kA <= '0;
            inner_v4A <= 1'b0; inner_v6A <= 1'b0; flenA <= '0; wtsA <= '0;
        end else begin
            k = '0; etype0 = '0; proc = 1'b0;
            l3_off = 14; eff_off = 14; o_proto = '0; enc = 2'd0;
            l3k = 5'd0; eff_k = 5'd0;
            o_hlen = 20; enc_hlen = 0; outer_v4 = 1'b0; outer_v6 = 1'b0;
            inner_v4 = 1'b0; inner_v6 = 1'b0; gre_pt = '0; eip_et = '0;
            gre_flagged = 1'b0;
            flen = int'(frame_len_q);

            if (eof_q && flen >= 14) begin
                proc = 1'b1;
                k.ingress_port = ingress_q;
                etype0 = {hdr[12], hdr[13]};

                if ((etype0 == ETHERTYPE_QINQ_88A8 || etype0 == ETHERTYPE_QINQ_9100)
                        && flen >= 22 && {hdr[16], hdr[17]} == ETHERTYPE_VLAN) begin
                    k.vlan_valid       = 1'b1;
                    k.vlan_id          = {hdr[14][3:0], hdr[15]};
                    k.inner_vlan_valid = 1'b1;
                    k.inner_vlan_id    = {hdr[18][3:0], hdr[19]};
                    k.ethertype        = {hdr[20], hdr[21]};
                    l3_off             = 22;
                    l3k                = 5'd2;
                end else if (etype0 == ETHERTYPE_VLAN && flen >= 18) begin
                    k.vlan_valid = 1'b1;
                    k.vlan_id    = {hdr[14][3:0], hdr[15]};
                    k.ethertype  = {hdr[16], hdr[17]};
                    l3_off       = 18;
                    l3k          = 5'd1;
                end else begin
                    k.ethertype  = etype0;
                    l3_off       = 14;
                end

                k.is_arp = (k.ethertype == ETHERTYPE_ARP);
                outer_v4 = (k.ethertype == ETHERTYPE_IPV4);
                outer_v6 = (k.ethertype == ETHERTYPE_IPV6);

                // ---- encapsulation descent (auto-decap to the inner frame) ----
                // PacketWyrm's RX measures the inner test flow, so when the outer
                // IP carries a recognized tunnel we re-base the L3/L4 parse onto
                // the inner frame. Non-encap traffic keeps eff_off = l3_off and
                // its outer family, so its parse is bit-for-bit unchanged.
                o_proto = 8'h0; enc = 2'd0; o_hlen = 20; eff_off = l3_off;
                eff_k = l3k;
                inner_v4 = outer_v4; inner_v6 = outer_v6;
                if (outer_v6 && flen >= l3_off + 40) begin o_proto = hdr[l3_off + 6]; o_hlen = 40; end
                else if (outer_v4 && flen >= l3_off + 20) begin o_proto = hdr[l3_off + 9]; o_hlen = int'(hdr[l3_off][3:0]) * 4; end
                case (o_proto)
                    8'd4, 8'd41: enc = 2'd1;   // IPIP (v4-in / v6-in)
                    8'd47:       enc = 2'd2;   // GRE
                    8'd97:       enc = 2'd3;   // EtherIP
                    default:     enc = 2'd0;
                endcase
                enc_hlen = (enc == 2'd2) ? 4 : (enc == 2'd3) ? 16 : 0;
                // Descend only when the whole tunnel header is inside THIS
                // frame: flen >= inner start (the same l3_off+o_hlen+enc_hlen
                // adder result as eff_off). All selector bytes read below
                // (GRE protocol-type at +2..3, EtherIP inner ethertype at
                // +14..15) lie within those enc_hlen bytes, so this one
                // compare bounds every access. hdr[] is NOT cleared between
                // frames, so an unguarded read on a truncated encap frame
                // would pick up a PREVIOUS frame's residual bytes and set
                // is_ipv4/is_ipv6 nondeterministically. Guard failed (or
                // flagged GRE, below) -> treat as non-encap: eff_off stays
                // l3_off and the key carries the outer family only.
                if (enc != 2'd0 && (outer_v4 || outer_v6) && o_hlen >= 20
                        && flen >= l3_off + o_hlen + enc_hlen) begin
                    gre_pt  = {hdr[l3_off + o_hlen + 2],  hdr[l3_off + o_hlen + 3]};
                    eip_et  = {hdr[l3_off + o_hlen + 14], hdr[l3_off + o_hlen + 15]};
                    // GRE with any of C/K/S set (byte0 top nibble) or version
                    // != 0 (byte1[2:0]) carries optional fields we don't
                    // parse; a fixed 4-byte descent would land mid-header and
                    // parse garbage as the inner frame. Treat such frames as
                    // non-encap (classify on the outer header only).
                    gre_flagged = (enc == 2'd2) &&
                                  (hdr[l3_off + o_hlen][7:4] != 4'h0 ||
                                   hdr[l3_off + o_hlen + 1][2:0] != 3'b000);
                    if (!gre_flagged) begin
                        eff_off = l3_off + o_hlen + enc_hlen;
                        // o_hlen is 40 or 4*IHL (>= 20 here), enc_hlen 0 / 4 / 16
                        eff_k   = l3k + 5'(o_hlen >> 2) + 5'(enc_hlen >> 2);
                        unique case (enc)
                            2'd1:    begin inner_v6 = (o_proto == 8'd41); inner_v4 = (o_proto == 8'd4); end
                            2'd2:    begin inner_v4 = (gre_pt == ETHERTYPE_IPV4); inner_v6 = (gre_pt == ETHERTYPE_IPV6); end
                            default: begin inner_v4 = (eip_et == ETHERTYPE_IPV4); inner_v6 = (eip_et == ETHERTYPE_IPV6); end
                        endcase
                    end
                end

                // Inner family decided; the inner L3/L4 parse runs in Stage A2.
                k.is_ipv4 = inner_v4;
                k.is_ipv6 = inner_v6;
            end
            keyA       <= k;
            validA     <= proc;
            eff_offA   <= eff_off[15:0];
            eff_kA     <= eff_k;
            inner_v4A  <= inner_v4;
            inner_v6A  <= inner_v6;
            flenA      <= frame_len_q;
            hdrA       <= hdr;
            wtsA       <= wts_q;
        end
    end

    // Stage A2: inner (effective) L3/L4 parse at the registered eff_off.
    pw_match_key_t             keyA2;
    logic                      validA2;
    logic                      test_eligA2;
    logic [15:0]               pay_offA2;
    logic [6:0]                pay_kA2;     // (pay_offA2 - 14) / 4
    logic [15:0]               eff_offA2;   // inner base carried to Stage B
    logic [HDR_BYTES-1:0][7:0] hdrA2;
    logic [63:0]               wtsA2;       // RX wire-ts carried to Stage B
    logic [15:0]               flenA2;      // frame_len carried to Stage B

    always_ff @(posedge clk or negedge rst_n) begin
        automatic pw_match_key_t k;
        automatic int            eff, flen, ip_hlen, pay_off;
        automatic logic          telig, ok;
        automatic logic [3:0]    ihl;
        automatic logic [6:0]    kk, l4k, pay_k;
        if (!rst_n) begin
            keyA2 <= '0; validA2 <= 1'b0; test_eligA2 <= 1'b0; pay_offA2 <= '0; eff_offA2 <= '0;
            pay_kA2 <= '0;
            wtsA2 <= '0; flenA2 <= '0;
        end else begin
            k = keyA; ok = 1'b0; telig = 1'b0; ip_hlen = 20; pay_off = 0;
            eff = int'(eff_offA); flen = int'(flenA);
            kk = 7'(eff_kA); ihl = 4'd5; l4k = '0; pay_k = '0;
            if (validA) begin
                if (inner_v6A && flen >= eff + 40) begin
                    k.l3_proto = hsel(hdrA, kk, 6);
                    for (int i = 0; i < 16; i++) k.ipv6_src[127 - i*8 -: 8] = hsel(hdrA, kk, 8 + i);
                    for (int i = 0; i < 16; i++) k.ipv6_dst[127 - i*8 -: 8] = hsel(hdrA, kk, 24 + i);
                    k.is_tcp = (k.l3_proto == IPV4_PROTO_TCP);
                    k.is_udp = (k.l3_proto == IPV4_PROTO_UDP);
                    k.is_icmp6 = (k.l3_proto == IPV6_NH_ICMP6);
                    ip_hlen = 40;
                    if ((k.is_udp || k.is_tcp) && flen >= eff + ip_hlen + 4) begin
                        k.l4_src = {hsel(hdrA, kk, 40), hsel(hdrA, kk, 41)};
                        k.l4_dst = {hsel(hdrA, kk, 42), hsel(hdrA, kk, 43)};
                        k.udp_src = k.l4_src; k.udp_dst = k.l4_dst;
                    end
                    // Test header sits after the L4 header: UDP +8, TCP +20.
                    if ((k.is_udp || k.is_tcp) && flen >= eff + ip_hlen + (k.is_tcp ? 20 : 8)) begin
                        pay_off = eff + ip_hlen + (k.is_tcp ? 20 : 8);
                        pay_k   = kk + 7'd10 + (k.is_tcp ? 7'd5 : 7'd2);
                        telig   = (flen >= pay_off + 32 && pay_off + 32 <= HDR_BYTES);
                    end
                    ok = 1'b1;
                end else if (inner_v4A && flen >= eff + 20) begin
                    ihl        = 4'(hsel(hdrA, kk, 0));
                    ip_hlen    = int'(ihl) * 4;
                    l4k        = kk + 7'(ihl);          // (inner L4 start - 14) / 4
                    k.l3_proto = hsel(hdrA, kk, 9);
                    k.ipv4_src = {hsel(hdrA, kk, 12), hsel(hdrA, kk, 13), hsel(hdrA, kk, 14), hsel(hdrA, kk, 15)};
                    k.ipv4_dst = {hsel(hdrA, kk, 16), hsel(hdrA, kk, 17), hsel(hdrA, kk, 18), hsel(hdrA, kk, 19)};
                    k.is_icmp = (k.l3_proto == IPV4_PROTO_ICMP);
                    k.is_tcp  = (k.l3_proto == IPV4_PROTO_TCP);
                    k.is_udp  = (k.l3_proto == IPV4_PROTO_UDP);
                    k.is_ospf = (k.l3_proto == IPV4_PROTO_OSPF);
                    if ((k.is_udp || k.is_tcp) && ip_hlen >= 20 && flen >= eff + ip_hlen + 4) begin
                        k.l4_src = {hsel(hdrA, l4k, 0), hsel(hdrA, l4k, 1)};
                        k.l4_dst = {hsel(hdrA, l4k, 2), hsel(hdrA, l4k, 3)};
                        k.udp_src = k.l4_src; k.udp_dst = k.l4_dst;
                    end
                    if ((k.is_udp || k.is_tcp) && ip_hlen >= 20 && flen >= eff + ip_hlen + (k.is_tcp ? 20 : 8)) begin
                        pay_off = eff + ip_hlen + (k.is_tcp ? 20 : 8);
                        pay_k   = l4k + (k.is_tcp ? 7'd5 : 7'd2);
                        telig   = (flen >= pay_off + 32 && pay_off + 32 <= HDR_BYTES);
                    end
                    ok = 1'b1;
                end else if (k.ethertype != 16'h0) begin
                    ok = 1'b1;
                end
            end
            k.valid     = ok;
            keyA2       <= k;
            validA2     <= ok;
            test_eligA2 <= telig;
            pay_offA2   <= pay_off[15:0];
            pay_kA2     <= pay_k;
            eff_offA2   <= eff_offA;
            hdrA2       <= hdrA;
            wtsA2       <= wtsA;
            flenA2      <= flenA;
        end
    end

    // Stage B: extract the test header at the registered offset, finalise key.
    pw_match_key_t key_q;
    logic          key_valid_q;
    logic [63:0]   wts_out_q;
    logic [15:0]   flen_out_q;
    assign key_o        = key_q;
    assign key_valid_o  = key_valid_q;
    assign rx_wire_ts_o = wts_out_q;
    assign frame_len_o  = flen_out_q;

    always_ff @(posedge clk or negedge rst_n) begin
        automatic pw_match_key_t k;
        if (!rst_n) begin
            key_q <= '0; key_valid_q <= 1'b0; window_o <= '0; base_o <= '0;
            wts_out_q <= '0; flen_out_q <= '0;
        end else begin
            k  = keyA2;
            window_o <= hdrA2;
            base_o   <= eff_offA2;
            if (test_eligA2) begin
                k.test_magic    = {hsel(hdrA2, pay_kA2, 0), hsel(hdrA2, pay_kA2, 1), hsel(hdrA2, pay_kA2, 2), hsel(hdrA2, pay_kA2, 3)};
                k.test_flow_id  = {hsel(hdrA2, pay_kA2, 8), hsel(hdrA2, pay_kA2, 9), hsel(hdrA2, pay_kA2, 10), hsel(hdrA2, pay_kA2, 11)};
                k.test_sequence = {hsel(hdrA2, pay_kA2, 12), hsel(hdrA2, pay_kA2, 13), hsel(hdrA2, pay_kA2, 14), hsel(hdrA2, pay_kA2, 15),
                                   hsel(hdrA2, pay_kA2, 16), hsel(hdrA2, pay_kA2, 17), hsel(hdrA2, pay_kA2, 18), hsel(hdrA2, pay_kA2, 19)};
                k.test_tx_timestamp = {hsel(hdrA2, pay_kA2, 20), hsel(hdrA2, pay_kA2, 21), hsel(hdrA2, pay_kA2, 22), hsel(hdrA2, pay_kA2, 23),
                                       hsel(hdrA2, pay_kA2, 24), hsel(hdrA2, pay_kA2, 25), hsel(hdrA2, pay_kA2, 26), hsel(hdrA2, pay_kA2, 27)};
                k.is_test = (k.test_magic == PW_TEST_HDR_MAGIC);
            end
            key_q       <= k;
            key_valid_q <= validA2;
            wts_out_q   <= wtsA2;
            flen_out_q  <= flenA2;
        end
    end

endmodule

`default_nettype wire
