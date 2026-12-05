// Behavioral tb for pw_dma_slowpath: exercises the custom header insert/strip
// + the taxi async-FIFO+adapter across the two clock domains.
//   1. inject: push an H2C frame (256 b, first 8 B = {egress} header + payload);
//      expect the header stripped, payload on m_inj (64 b), egress latched.
//   2. punt: push an s_punt frame (64 b + tuser); expect an 8 B header beat
//      ({lif_id,ingress,byte_len,flags}) prepended, then the payload padded to
//      a whole beat, then an 8 B rx_ts trailer, on m_c2h (256 b).
//   Also: the inject TX timestamp latched at the first payload beat.
`timescale 1ns / 1ps
`default_nettype none

module tb_dma_slowpath;
    localparam int XD = 256, DP = 64;

    logic axi_clk = 0, axi_rst = 1;
    logic dp_clk  = 0, dp_rst  = 1;      // dp_rst also models the CSR soft reset
    logic dp_fifo_rst = 1;                // power-on only
    always #2.0 axi_clk = ~axi_clk;   // 250 MHz
    always #3.2 dp_clk  = ~dp_clk;    // ~156.25 MHz

    // H2C in (inject source)
    logic [XD-1:0] s_h2c_tdata; logic [XD/8-1:0] s_h2c_tkeep;
    logic s_h2c_tvalid, s_h2c_tlast; wire s_h2c_tready;
    // C2H out (punt sink)
    wire [XD-1:0] m_c2h_tdata; wire [XD/8-1:0] m_c2h_tkeep;
    wire m_c2h_tvalid, m_c2h_tlast; logic m_c2h_tready;
    // inject out
    wire [DP-1:0] m_inj_tdata; wire [DP/8-1:0] m_inj_tkeep;
    wire m_inj_tvalid, m_inj_tlast; logic m_inj_tready; wire [3:0] m_inj_egress;
    // punt in
    logic [DP-1:0] s_punt_tdata; logic [DP/8-1:0] s_punt_tkeep;
    logic s_punt_tvalid, s_punt_tlast; wire s_punt_tready; logic [99:0] s_punt_tuser;

    // free-running timestamp counter + the inject TX timestamp under test
    logic [63:0] ts = 64'h0000_0001_0000_0000;
    always @(posedge dp_clk) ts <= ts + 64'd1;
    wire [63:0] inj_tx_ts;
    logic [63:0] inj_sof_ts;       // counter value at each inject frame's first beat
    logic        inj_sof = 1;

    // PORT_COUNT=8: existing scenarios use egress ids 2/3/5 (valid), the
    // invalid-egress scenario uses ids >= 8.
    pw_dma_slowpath #(.PORT_COUNT(8)) dut (
        .axi_clk(axi_clk), .axi_rst(axi_rst),
        .s_h2c_tdata(s_h2c_tdata), .s_h2c_tkeep(s_h2c_tkeep),
        .s_h2c_tvalid(s_h2c_tvalid), .s_h2c_tready(s_h2c_tready), .s_h2c_tlast(s_h2c_tlast),
        .m_c2h_tdata(m_c2h_tdata), .m_c2h_tkeep(m_c2h_tkeep),
        .m_c2h_tvalid(m_c2h_tvalid), .m_c2h_tready(m_c2h_tready), .m_c2h_tlast(m_c2h_tlast),
        .dp_clk(dp_clk), .dp_rst(dp_rst), .dp_fifo_rst(dp_fifo_rst),
        .timestamp_i(ts), .inj_tx_ts_o(inj_tx_ts),
        .m_inj_tdata(m_inj_tdata), .m_inj_tkeep(m_inj_tkeep),
        .m_inj_tvalid(m_inj_tvalid), .m_inj_tready(m_inj_tready), .m_inj_tlast(m_inj_tlast),
        .m_inj_egress(m_inj_egress),
        .s_punt_tdata(s_punt_tdata), .s_punt_tkeep(s_punt_tkeep),
        .s_punt_tvalid(s_punt_tvalid), .s_punt_tready(s_punt_tready),
        .s_punt_tlast(s_punt_tlast), .s_punt_tuser(s_punt_tuser)
    );

    int errors = 0;
    task automatic check(string n, logic cond);
        if (cond) $display("[ ok ] %s", n);
        else      begin $display("[FAIL] %s", n); errors++; end
    endtask

    // collectors
    logic [7:0] inj_bytes [$];
    logic [3:0] inj_egr_seen;
    int         inj_frames = 0;
    always @(posedge dp_clk) begin
        if (m_inj_tvalid && m_inj_tready) begin
            for (int b = 0; b < DP/8; b++)
                if (m_inj_tkeep[b]) inj_bytes.push_back(m_inj_tdata[b*8 +: 8]);
            inj_egr_seen = m_inj_egress;
            if (inj_sof) inj_sof_ts = ts;
            inj_sof = m_inj_tlast;
            if (m_inj_tlast) inj_frames++;
        end
    end
    // Accept counter, used by the punt driver to advance beats race-free.
    int punt_accepts = 0;
    always @(posedge dp_clk) if (s_punt_tvalid && s_punt_tready) punt_accepts++;
    logic [7:0] c2h_bytes [$];
    int         c2h_frames = 0;
    always @(posedge axi_clk) begin
        if (m_c2h_tvalid && m_c2h_tready) begin
            for (int b = 0; b < XD/8; b++)
                if (m_c2h_tkeep[b]) c2h_bytes.push_back(m_c2h_tdata[b*8 +: 8]);
            if (m_c2h_tlast) c2h_frames++;
        end
    end

    // Drive one punt frame of `nbytes` bytes over 64-b beats (last beat partial
    // tkeep when nbytes%8). Byte value pattern = (index & 0xFF). Advances
    // beat-by-beat on the accept counter (same race-free scheme as Test 2).
    task automatic drive_punt(int nbytes);
        int full  = nbytes / 8;
        int rem   = nbytes % 8;
        int beats = full + (rem ? 1 : 0);
        int idx   = 0;
        for (int bt = 0; bt < beats; bt++) begin
            logic [DP-1:0]   d = '0;
            logic [DP/8-1:0] k = '0;
            int nb   = (bt == full) ? rem : 8;
            int prev;
            for (int j = 0; j < nb; j++) begin
                d[j*8 +: 8] = 8'(idx & 8'hFF);
                k[j]        = 1'b1;
                idx++;
            end
            @(negedge dp_clk);
            s_punt_tdata = d; s_punt_tkeep = k;
            s_punt_tvalid = 1; s_punt_tlast = (bt == beats - 1);
            prev = punt_accepts; wait (punt_accepts == prev + 1);
        end
        @(negedge dp_clk);
        s_punt_tvalid = 0; s_punt_tlast = 0; s_punt_tkeep = '0;
    endtask

    initial begin
        s_h2c_tdata='0; s_h2c_tkeep='0; s_h2c_tvalid=0; s_h2c_tlast=0;
        s_punt_tdata='0; s_punt_tkeep='0; s_punt_tvalid=0; s_punt_tlast=0; s_punt_tuser='0;
        m_inj_tready=1; m_c2h_tready=1;
        repeat (20) @(posedge axi_clk);
        axi_rst=0; dp_rst=0; dp_fifo_rst=0;
        repeat (20) @(posedge axi_clk);

        // ---- Test 1: inject one frame ----
        // 256-bit beat: bytes[0]=egress(=2), bytes[1..7]=rsv, bytes[8..23]=payload 0x01..0x10
        begin
            logic [XD-1:0] d = '0;
            d[7:0] = 8'd2;                        // egress header
            for (int i = 0; i < 16; i++) d[(8+i)*8 +: 8] = 8'(i+1);  // payload
            @(posedge axi_clk);
            s_h2c_tdata = d;
            s_h2c_tkeep = {8'h0, 24'hFFFFFF};     // 24 valid bytes (8 hdr + 16 payload)
            s_h2c_tvalid = 1; s_h2c_tlast = 1;
            do @(posedge axi_clk); while (!s_h2c_tready);
            s_h2c_tvalid = 0; s_h2c_tlast = 0; s_h2c_tkeep='0;
        end
        // wait for m_inj to drain into the dp domain
        repeat (400) @(posedge dp_clk);
        check("inject: one frame emitted", inj_frames == 1);
        check("inject: egress latched = 2", inj_egr_seen == 4'd2);
        check("inject: 16 payload bytes (header stripped)", inj_bytes.size() == 16);
        if (inj_bytes.size() == 16) begin
            logic ok = 1;
            for (int i = 0; i < 16; i++) if (inj_bytes[i] != 8'(i+1)) ok = 0;
            check("inject: payload bytes correct", ok);
        end
        check("inject: TX timestamp = counter at the first payload beat",
              inj_tx_ts == inj_sof_ts && inj_tx_ts != 64'd0);

        // ---- Test 2: punt one frame ----
        // s_punt frame: 16 bytes payload over two 64-b beats; tuser lif=0x1234, ingress=1
        s_punt_tuser = {64'h1122_3344_5566_7788, 4'd1, 32'h0000_1234};  // {rx_ts, ingress[3:0], lif_id[31:0]}
        begin
            // Drive beats on the negedge (mid-cycle) and advance only when the
            // always@(posedge) accept-counter confirms the beat was consumed --
            // decouples the driver from the accept edge (no data/ready race).
            int prev;
            @(negedge dp_clk);
            s_punt_tdata = {8'h08,8'h07,8'h06,8'h05,8'h04,8'h03,8'h02,8'h01};
            s_punt_tkeep = 8'hFF; s_punt_tvalid = 1; s_punt_tlast = 0;
            prev = punt_accepts; wait (punt_accepts == prev + 1);   // beat0 accepted
            @(negedge dp_clk);
            s_punt_tdata = {8'h10,8'h0F,8'h0E,8'h0D,8'h0C,8'h0B,8'h0A,8'h09};
            s_punt_tkeep = 8'hFF; s_punt_tvalid = 1; s_punt_tlast = 1;
            prev = punt_accepts; wait (punt_accepts == prev + 1);   // beat1 accepted
            @(negedge dp_clk);
            s_punt_tvalid = 0; s_punt_tlast = 0; s_punt_tkeep='0;
        end
        repeat (400) @(posedge axi_clk);
        check("punt: one frame emitted", c2h_frames == 1);
        // expect 8 (header) + 16 (payload) + 8 (rx_ts trailer) = 32 bytes
        check("punt: 32 bytes (8 hdr + 16 payload + 8 rx_ts)", c2h_bytes.size() == 32);
        if (c2h_bytes.size() == 32) begin
            // header: lif_id[31:0] little-endian in bytes 0..3, ingress in byte 4
            logic [31:0] lif = {c2h_bytes[3],c2h_bytes[2],c2h_bytes[1],c2h_bytes[0]};
            check("punt: header lif_id = 0x1234", lif == 32'h0000_1234);
            check("punt: header ingress = 1", c2h_bytes[4] == 8'd1);
            // byte_len (bytes 5-6, LE) = the 16-byte frame the SAF measured.
            check("punt: header byte_len = 16",
                  ({c2h_bytes[6], c2h_bytes[5]}) == 16'd16);
            check("punt: payload byte[0]=0x01", c2h_bytes[8] == 8'h01);
            check("punt: payload byte[15]=0x10", c2h_bytes[23] == 8'h10);
            check("punt: header flags = trailer present", c2h_bytes[7] == 8'h01);
            check("punt: rx_ts trailer",
                  {c2h_bytes[31], c2h_bytes[30], c2h_bytes[29], c2h_bytes[28],
                   c2h_bytes[27], c2h_bytes[26], c2h_bytes[25], c2h_bytes[24]}
                  == 64'h1122_3344_5566_7788);
        end

        // ---- Test 3: header-only H2C frame must be dropped, no FSM desync ----
        // A malformed/empty inject: tlast on the single header beat, no payload.
        // It must produce NO m_inj output, and the strip FSM must still parse the
        // NEXT frame's header correctly (regression for the S_HDR-tlast bug where
        // the FSM latched into S_PAY and mis-read the next header as payload).
        inj_bytes = {}; inj_frames = 0;
        begin
            logic [XD-1:0] d;
            // (a) header-only frame: egress=3, tlast on the lone header beat
            @(posedge axi_clk);
            d = '0; d[7:0] = 8'd3;
            s_h2c_tdata = d; s_h2c_tkeep = {24'h0, 8'hFF};   // 8 header bytes only
            s_h2c_tvalid = 1; s_h2c_tlast = 1;
            do @(posedge axi_clk); while (!s_h2c_tready);
            s_h2c_tvalid = 0; s_h2c_tlast = 0; s_h2c_tkeep='0;
            // (b) a normal frame right after: egress=5, 16 payload bytes 0xA0..0xAF
            @(posedge axi_clk);
            d = '0; d[7:0] = 8'd5;
            for (int i = 0; i < 16; i++) d[(8+i)*8 +: 8] = 8'(8'hA0 + i);
            s_h2c_tdata = d; s_h2c_tkeep = {8'h0, 24'hFFFFFF};
            s_h2c_tvalid = 1; s_h2c_tlast = 1;
            do @(posedge axi_clk); while (!s_h2c_tready);
            s_h2c_tvalid = 0; s_h2c_tlast = 0; s_h2c_tkeep='0;
        end
        repeat (400) @(posedge dp_clk);
        check("inject hdr-only: exactly one payload frame (empty dropped)", inj_frames == 1);
        check("inject hdr-only: next egress = 5 (no desync)", inj_egr_seen == 4'd5);
        check("inject hdr-only: 16 payload bytes", inj_bytes.size() == 16);
        if (inj_bytes.size() == 16) begin
            logic ok = 1;
            for (int i = 0; i < 16; i++) if (inj_bytes[i] != 8'(8'hA0 + i)) ok = 0;
            check("inject hdr-only: next payload correct", ok);
        end

        // ---- Test 4: larger punt frame + partial tkeep + C2H backpressure ----
        // Exercises the store-and-forward byte counter on a multi-beat frame
        // whose length is not a multiple of 8 (partial tkeep on the last beat),
        // while the C2H sink de-asserts ready 1-in-4. byte_len must equal the
        // exact frame length and the payload must survive the backpressure. This
        // is the guard the summary review asked for (a max-length case here would
        // trip any host DMA-buffer cap that is < MAC max + header).
        c2h_bytes = {}; c2h_frames = 0;
        s_punt_tuser = {64'hA5A5_0000_DEAD_BEEF, 4'd2, 32'h0000_00AA};  // lif=0xAA, ingress=2
        fork
            drive_punt(100);                          // 12 full beats + 4-byte tail
            begin : bp                                // backpressure the C2H sink
                for (int k = 0; k < 250; k++) begin
                    @(posedge axi_clk);
                    m_c2h_tready = (k % 4 != 0);
                end
                m_c2h_tready = 1;
            end
        join
        repeat (200) @(posedge axi_clk);
        check("punt big: one frame emitted", c2h_frames == 1);
        check("punt big: 120 bytes (8 hdr + 100 payload + 4 pad + 8 rx_ts)", c2h_bytes.size() == 120);
        if (c2h_bytes.size() == 120) begin
            logic [31:0] lif = {c2h_bytes[3],c2h_bytes[2],c2h_bytes[1],c2h_bytes[0]};
            logic ok = 1;
            check("punt big: header lif = 0xAA", lif == 32'h0000_00AA);
            check("punt big: header ingress = 2", c2h_bytes[4] == 8'd2);
            check("punt big: byte_len = 100 (partial-tkeep counted)",
                  ({c2h_bytes[6], c2h_bytes[5]}) == 16'd100);
            for (int i = 0; i < 100; i++) if (c2h_bytes[8+i] != 8'(i & 8'hFF)) ok = 0;
            check("punt big: payload pattern intact under backpressure", ok);
            check("punt big: pad bytes after the frame are zero",
                  {c2h_bytes[111], c2h_bytes[110], c2h_bytes[109], c2h_bytes[108]} == 32'd0);
            check("punt big: rx_ts trailer at 8 + roundup8(len)",
                  {c2h_bytes[119], c2h_bytes[118], c2h_bytes[117], c2h_bytes[116],
                   c2h_bytes[115], c2h_bytes[114], c2h_bytes[113], c2h_bytes[112]}
                  == 64'hA5A5_0000_DEAD_BEEF);
        end

        // ---- Test 5: oversize punt frame is dropped without desync ----
        // A frame longer than PSAF_BEATS*8 bytes must be swallowed by the SAF
        // (PS_DROP: no C2H output, psaf_wr never indexes past the BRAM), and the
        // NEXT frame must still parse correctly. Guards the #4 oversize path.
        c2h_bytes = {}; c2h_frames = 0;
        s_punt_tuser = {64'd0, 4'd3, 32'h0000_00BB};
        drive_punt(10248);                            // 1281 beats > PSAF_BEATS (1280)
        repeat (200) @(posedge axi_clk);
        check("punt oversize: dropped (no C2H frame)", c2h_frames == 0);
        s_punt_tuser = {64'd0, 4'd1, 32'h0000_00CC};
        drive_punt(24);                               // a normal frame right after
        repeat (300) @(posedge axi_clk);
        check("punt oversize: next frame emitted (no desync)", c2h_frames == 1);
        check("punt oversize: next frame 40 bytes (8 hdr + 24 + 8 rx_ts)", c2h_bytes.size() == 40);
        if (c2h_bytes.size() == 40)
            check("punt oversize: next byte_len = 24",
                  ({c2h_bytes[6], c2h_bytes[5]}) == 16'd24);

        // ---- Test 6: out-of-range egress id must be swallowed, no wedge ----
        // An inject header with egress >= PORT_COUNT would never be drained by
        // any TX arbiter: without the in-module drop, m_inj_tvalid would stay
        // high forever and wedge the whole H2C channel. Push two bad frames
        // (one plainly out of range, one whose LOW 4 bits alias to a valid
        // port -- the full header byte must be validated, not the truncation),
        // then a valid frame; only the valid one may appear on m_inj.
        inj_bytes = {}; inj_frames = 0;
        begin
            logic [XD-1:0] d;
            // (a) bad egress = 0x0C (>= PORT_COUNT=8), 16 payload bytes
            @(posedge axi_clk);
            d = '0; d[7:0] = 8'h0C;
            for (int i = 0; i < 16; i++) d[(8+i)*8 +: 8] = 8'(8'h30 + i);
            s_h2c_tdata = d; s_h2c_tkeep = {8'h0, 24'hFFFFFF};
            s_h2c_tvalid = 1; s_h2c_tlast = 1;
            do @(posedge axi_clk); while (!s_h2c_tready);
            s_h2c_tvalid = 0; s_h2c_tlast = 0; s_h2c_tkeep='0;
            // (b) bad egress = 0x11: low nibble (1) is a valid port, but the
            // full byte is out of range and must NOT alias to port 1.
            @(posedge axi_clk);
            d = '0; d[7:0] = 8'h11;
            for (int i = 0; i < 16; i++) d[(8+i)*8 +: 8] = 8'(8'h50 + i);
            s_h2c_tdata = d; s_h2c_tkeep = {8'h0, 24'hFFFFFF};
            s_h2c_tvalid = 1; s_h2c_tlast = 1;
            do @(posedge axi_clk); while (!s_h2c_tready);
            s_h2c_tvalid = 0; s_h2c_tlast = 0; s_h2c_tkeep='0;
            // (c) valid frame right after: egress=4, 16 payload bytes 0xC0..
            @(posedge axi_clk);
            d = '0; d[7:0] = 8'd4;
            for (int i = 0; i < 16; i++) d[(8+i)*8 +: 8] = 8'(8'hC0 + i);
            s_h2c_tdata = d; s_h2c_tkeep = {8'h0, 24'hFFFFFF};
            s_h2c_tvalid = 1; s_h2c_tlast = 1;
            do @(posedge axi_clk); while (!s_h2c_tready);
            s_h2c_tvalid = 0; s_h2c_tlast = 0; s_h2c_tkeep='0;
        end
        repeat (400) @(posedge dp_clk);
        check("inject bad-egress: exactly one frame (bad ones swallowed)", inj_frames == 1);
        check("inject bad-egress: egress = 4 (no alias to low nibble)", inj_egr_seen == 4'd4);
        check("inject bad-egress: 16 payload bytes", inj_bytes.size() == 16);
        if (inj_bytes.size() == 16) begin
            logic ok = 1;
            for (int i = 0; i < 16; i++) if (inj_bytes[i] != 8'(8'hC0 + i)) ok = 0;
            check("inject bad-egress: payload is the valid frame's", ok);
        end

        // ---- Test 7: dp-side soft reset mid-frame, bridge must recover ----
        // The top level now folds the CSR dp_soft_rst into this module's
        // dp_rst (the data plane it feeds resets on it too). The taxi async
        // FIFO synchronizes a one-side reset into the other domain and drops
        // partial frames, so a dp-only pulse mid-frame must flush cleanly and
        // the next frame must flow with no desync. Model it: stall m_inj
        // mid-payload, pulse dp_rst (axi_rst stays low), then verify a fresh
        // frame passes intact.
        begin
            logic [XD-1:0] d;
            // frame with 32 payload bytes = header + 4 dp beats, stalled
            m_inj_tready = 0;
            @(posedge axi_clk);
            d = '0; d[7:0] = 8'd1;
            for (int i = 0; i < 24; i++) d[(8+i)*8 +: 8] = 8'(8'h70 + i);
            s_h2c_tdata = d; s_h2c_tkeep = {32{1'b1}};
            s_h2c_tvalid = 1; s_h2c_tlast = 0;
            do @(posedge axi_clk); while (!s_h2c_tready);
            d = '0;
            for (int i = 0; i < 8; i++) d[i*8 +: 8] = 8'(8'h88 + i);
            s_h2c_tdata = d; s_h2c_tkeep = {24'h0, 8'hFF};
            s_h2c_tvalid = 1; s_h2c_tlast = 1;
            do @(posedge axi_clk); while (!s_h2c_tready);
            s_h2c_tvalid = 0; s_h2c_tlast = 0; s_h2c_tkeep='0;
            // let the header + first payload beats reach the (stalled) dp side
            repeat (100) @(posedge dp_clk);
            // dp-side soft-reset pulse mid-frame
            @(posedge dp_clk); dp_rst = 1;
            repeat (2) @(posedge dp_clk); dp_rst = 0;
            m_inj_tready = 1;
            // settle: reset must propagate into the axi domain and back
            repeat (200) @(posedge dp_clk);
            inj_bytes = {}; inj_frames = 0;
            // fresh frame after the reset: egress=6, 16 payload bytes 0xE0..
            @(posedge axi_clk);
            d = '0; d[7:0] = 8'd6;
            for (int i = 0; i < 16; i++) d[(8+i)*8 +: 8] = 8'(8'hE0 + i);
            s_h2c_tdata = d; s_h2c_tkeep = {8'h0, 24'hFFFFFF};
            s_h2c_tvalid = 1; s_h2c_tlast = 1;
            do @(posedge axi_clk); while (!s_h2c_tready);
            s_h2c_tvalid = 0; s_h2c_tlast = 0; s_h2c_tkeep='0;
        end
        repeat (400) @(posedge dp_clk);
        check("dp reset mid-frame: exactly one clean frame after reset", inj_frames == 1);
        check("dp reset mid-frame: egress = 6 (header re-sync)", inj_egr_seen == 4'd6);
        check("dp reset mid-frame: 16 payload bytes", inj_bytes.size() == 16);
        if (inj_bytes.size() == 16) begin
            logic ok = 1;
            for (int i = 0; i < 16; i++) if (inj_bytes[i] != 8'(8'hE0 + i)) ok = 0;
            check("dp reset mid-frame: payload correct", ok);
        end

        // ---- Test 8: a soft reset must not replay punt frames already delivered ----
        // Found on hardware: after DP_RESET, frames that had already gone to the
        // host reappeared on C2H (a dp-side-only reset of the frame-mode async
        // FIFO zeroes its read pointer but not the synchronized commit pointer,
        // so the old RAM contents are read out again). Send several frames, let
        // them all drain, pulse the soft reset: nothing may come out.
        begin
            int c2h_base;
            for (int f = 0; f < 6; f++) begin
                s_punt_tuser = {64'h0, 4'd1, 32'(32'h100 + f)};
                drive_punt(120 + 8 * f);
            end
            repeat (600) @(posedge dp_clk);
            c2h_base = c2h_frames; c2h_bytes = {};
            for (int r = 0; r < 3; r++) begin
                @(posedge dp_clk); dp_rst = 1;
                repeat (2) @(posedge dp_clk); dp_rst = 0;
                repeat (400) @(posedge dp_clk);
            end
            check("soft reset: no punt frame replayed", c2h_frames == c2h_base);
            check("soft reset: no stray C2H bytes", c2h_bytes.size() == 0);
            // ... and the path still works: one new frame arrives whole.
            s_punt_tuser = {64'h0, 4'd0, 32'h0000_0777};
            drive_punt(100);
            repeat (400) @(posedge dp_clk);
            check("soft reset: next frame delivered once", c2h_frames == c2h_base + 1);
            check("soft reset: next frame is header + 100 bytes (+ pad, trailer)", c2h_bytes.size() == 120);
            if (c2h_bytes.size() == 120) begin
                logic ok = 1;
                if ({c2h_bytes[3], c2h_bytes[2], c2h_bytes[1], c2h_bytes[0]} != 32'h0000_0777) ok = 0;
                if ({c2h_bytes[6], c2h_bytes[5]} != 16'd100) ok = 0;
                for (int i = 0; i < 100; i++) if (c2h_bytes[8 + i] != 8'(i)) ok = 0;
                check("soft reset: next frame header (lif, length) + payload correct", ok);
            end
        end

        // ---- Test 9: soft reset while a punt frame is being handed to the FIFO ----
        // The frame was received whole c2h_base the reset, so it must still arrive
        // whole (never truncated, never glued to the next one), and the frame
        // after it must be intact too.
        begin
            int c2h_base;
            for (int at = 0; at < 90; at += 3) begin
                c2h_base = c2h_frames; c2h_bytes = {};
                s_punt_tuser = {64'h0, 4'd2, 32'h0000_0A00};
                fork
                    drive_punt(640);                       // 80 beats to drain
                    begin
                        // The reset rises `at` cycles after the edge that accepts the
                        // frame's last beat (driven on falling edges: no race with
                        // that edge -- a reset ON it is Test 10's case, the frame
                        // would still be "being received").
                        wait (s_punt_tvalid && s_punt_tlast && s_punt_tready);
                        @(posedge dp_clk);
                        repeat (at) @(posedge dp_clk);
                        @(negedge dp_clk); dp_rst = 1;
                        repeat (2) @(negedge dp_clk); dp_rst = 0;
                    end
                join
                repeat (300) @(posedge dp_clk);
                s_punt_tuser = {64'h0, 4'd3, 32'h0000_0B00};
                drive_punt(64);
                repeat (300) @(posedge dp_clk);
                if (c2h_frames != c2h_base + 2 || c2h_bytes.size() != (16 + 640) + (16 + 64)) begin
                    $display("[FAIL] reset %0d cycles into the hand-off: %0d frames, %0d bytes (want 2, %0d)",
                             at, c2h_frames - c2h_base, c2h_bytes.size(), (16 + 640) + (16 + 64));
                    errors++;
                end else begin
                    logic ok = 1;
                    for (int i = 0; i < 640; i++) if (c2h_bytes[8 + i] != 8'(i)) ok = 0;
                    for (int i = 0; i < 64; i++)  if (c2h_bytes[664 + i] != 8'(i)) ok = 0;
                    if ({c2h_bytes[6], c2h_bytes[5]} != 16'd640 || {c2h_bytes[662], c2h_bytes[661]} != 16'd64) ok = 0;
                    if (!ok) begin $display("[FAIL] reset %0d cycles into the hand-off: frame contents", at); errors++; end
                end
            end
            check("soft reset during hand-off: frames intact at every offset", errors == 0);
        end

        // ---- Test 10: soft reset while a punt frame is still being received ----
        // The data plane feeding the bridge is reset with it and restarts at a
        // frame boundary: the partial frame is dropped and the next frame is
        // delivered whole (not glued to the partial one).
        begin
            int c2h_base;
            c2h_base = c2h_frames; c2h_bytes = {};
            s_punt_tuser = {64'h0, 4'd1, 32'h0000_0C00};
            // 10 beats of a frame, no tlast
            for (int bt = 0; bt < 10; bt++) begin
                int prev;
                @(negedge dp_clk);
                s_punt_tdata = {8{8'hEE}}; s_punt_tkeep = 8'hFF; s_punt_tvalid = 1; s_punt_tlast = 0;
                prev = punt_accepts; wait (punt_accepts == prev + 1);
            end
            @(negedge dp_clk); s_punt_tvalid = 0;
            @(posedge dp_clk); dp_rst = 1; repeat (2) @(posedge dp_clk); dp_rst = 0;
            repeat (300) @(posedge dp_clk);
            check("soft reset mid-receive: partial frame not delivered", c2h_frames == c2h_base);
            s_punt_tuser = {64'h0, 4'd1, 32'h0000_0D00};
            drive_punt(96);
            repeat (300) @(posedge dp_clk);
            check("soft reset mid-receive: next frame delivered once, whole",
                  c2h_frames == c2h_base + 1 && c2h_bytes.size() == 112);
            if (c2h_bytes.size() == 112) begin
                logic ok = 1;
                for (int i = 0; i < 96; i++) if (c2h_bytes[8 + i] != 8'(i)) ok = 0;
                check("soft reset mid-receive: next frame payload correct", ok);
            end
        end

        // ---- Test 11: a reset of ONE clock domain must not replay frames ----
        // The async FIFOs replay their RAM contents when only one side is reset
        // (which direction replays depends on the side and on the parity of the
        // FIFO's commit handshake, hence the two traffic lengths). Reset
        // patterns: XDMA side only (long / one cycle), dp side only, and both
        // with either side released first. After each: nothing stale in either
        // direction, and one fresh frame each way arrives intact.
        for (int par = 0; par < 2; par++) begin
            for (int pat = 0; pat < 5; pat++) begin
                int cb, ib;
                for (int f = 0; f < 7 + par; f++) begin
                    s_punt_tuser = {64'h0, 4'd1, 32'(32'h100 + f)};
                    drive_punt(256);
                end
                for (int f = 0; f < 3 + par; f++) begin
                    logic [XD-1:0] d = '0;
                    d[7:0] = 8'd2;
                    for (int i = 0; i < 24; i++) d[(8+i)*8 +: 8] = 8'(f*16 + i);
                    @(posedge axi_clk);
                    s_h2c_tdata = d; s_h2c_tkeep = {32{1'b1}}; s_h2c_tvalid = 1; s_h2c_tlast = 1;
                    do @(posedge axi_clk); while (!s_h2c_tready);
                    s_h2c_tvalid = 0; s_h2c_tlast = 0;
                end
                repeat (800) @(posedge dp_clk);
                cb = c2h_frames; ib = inj_frames;
                case (pat)
                    0: begin @(negedge axi_clk); axi_rst = 1; repeat (8) @(negedge axi_clk); axi_rst = 0; end
                    1: begin @(negedge axi_clk); axi_rst = 1; @(negedge axi_clk); axi_rst = 0; end
                    2: begin @(negedge dp_clk); dp_rst = 1; dp_fifo_rst = 1;
                             repeat (8) @(negedge dp_clk); dp_rst = 0; dp_fifo_rst = 0; end
                    3: begin axi_rst = 1; dp_rst = 1; dp_fifo_rst = 1;
                             repeat (8) @(negedge axi_clk); axi_rst = 0;
                             repeat (6) @(negedge dp_clk); dp_rst = 0; dp_fifo_rst = 0; end
                    default: begin axi_rst = 1; dp_rst = 1; dp_fifo_rst = 1;
                             repeat (8) @(negedge dp_clk); dp_rst = 0; dp_fifo_rst = 0;
                             repeat (6) @(negedge axi_clk); axi_rst = 0; end
                endcase
                repeat (800) @(posedge dp_clk);
                if (c2h_frames != cb || inj_frames != ib) begin
                    $display("[FAIL] one-sided reset (pattern %0d, parity %0d): %0d stale punt, %0d stale inject frame(s)",
                             pat, par, c2h_frames - cb, inj_frames - ib);
                    errors++;
                end
                cb = c2h_frames; ib = inj_frames; c2h_bytes = {}; inj_bytes = {};
                s_punt_tuser = {64'h0, 4'd1, 32'h0000_0999};
                drive_punt(60);
                begin
                    logic [XD-1:0] d = '0;
                    d[7:0] = 8'd3;
                    for (int i = 0; i < 24; i++) d[(8+i)*8 +: 8] = 8'(8'hA0 + i);
                    @(posedge axi_clk);
                    s_h2c_tdata = d; s_h2c_tkeep = {32{1'b1}}; s_h2c_tvalid = 1; s_h2c_tlast = 1;
                    do @(posedge axi_clk); while (!s_h2c_tready);
                    s_h2c_tvalid = 0; s_h2c_tlast = 0;
                end
                repeat (800) @(posedge dp_clk);
                if (c2h_frames != cb + 1 || c2h_bytes.size() != 80 ||
                    inj_frames != ib + 1 || inj_bytes.size() != 24) begin
                    $display("[FAIL] after reset pattern %0d (parity %0d): punt %0d frame(s) / %0d bytes (want 1 / 80), inject %0d / %0d (want 1 / 24)",
                             pat, par, c2h_frames - cb, c2h_bytes.size(), inj_frames - ib, inj_bytes.size());
                    errors++;
                end else begin
                    logic ok = 1;
                    for (int i = 0; i < 60; i++) if (c2h_bytes[8 + i] != 8'(i)) ok = 0;
                    for (int i = 0; i < 24; i++) if (inj_bytes[i] != 8'(8'hA0 + i)) ok = 0;
                    if (!ok) begin $display("[FAIL] after reset pattern %0d (parity %0d): frame contents", pat, par); errors++; end
                end
            end
        end
        check("one-sided resets: nothing replayed, fresh frames intact", errors == 0);

        if (errors == 0) $display("ALL DMA SLOWPATH SCENARIOS PASS");
        else             $display("FAILED with %0d error(s)", errors);
        $finish;
    end

    initial begin
        #30000000;
        $display("TIMEOUT"); $finish;
    end
endmodule

`default_nettype wire
