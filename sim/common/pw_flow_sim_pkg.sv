// Simulation-only helpers for the template + patch flow table.
//
// Testbenches describe flows with the legacy structured pw_flow_row_t (the
// pre-template generator's input, still the most readable way to write a test
// flow). pw_sim_flow_wire_row() turns one into the wire row the generator now
// consumes by (1) re-encoding it into the legacy byte layout -- the exact
// inverse of pw_decode_flow_row, i.e. struct pwfpga_flow_config -- and (2)
// calling the real host builder through DPI (sim/common/pw_flow_dpi.c).

`ifndef PW_FLOW_SIM_PKG_SV
`define PW_FLOW_SIM_PKG_SV

package pw_flow_sim_pkg;
    import pw_axis_pkg::*;

    import "DPI-C" function int pw_dpi_flow_row_build(
        input  bit [PW_FLOW_ROW_BYTES*8-1:0]   cfg,
        output bit [PW_FLOW_WROW_WORDS*32-1:0] row);
    import "DPI-C" function int pw_dpi_flow_row_emit(
        input  bit [PW_FLOW_WROW_WORDS*32-1:0] row,
        input  longint unsigned seq, input longint unsigned ts, input int eff_len,
        output byte unsigned buff [2048], input int cap);


    // Inverse of pw_decode_flow_row.
    function automatic logic [PW_FLOW_ROW_BYTES*8-1:0] pw_encode_flow_row(input pw_flow_row_t f);
        logic [PW_FLOW_ROW_BYTES*8-1:0] row;
        row = '0;
        row[0*8 +: 8]  = {7'b0, f.valid};            // enable
        row[90*8 +: 8] = {7'b0, f.valid};            // tx_enable
        row[1*8 +: 8]  = {4'b0, f.egress};
        {row[5*8 +: 8], row[4*8 +: 8], row[3*8 +: 8], row[2*8 +: 8]} = f.flow_id;
        {row[78*8 +: 8], row[77*8 +: 8], row[76*8 +: 8], row[75*8 +: 8]} = f.tokens_fp;
        {row[80*8 +: 8], row[79*8 +: 8]} = f.burst;
        {row[20*8 +: 8], row[21*8 +: 8], row[22*8 +: 8],
         row[23*8 +: 8], row[24*8 +: 8], row[25*8 +: 8]} = f.src_mac;
        {row[14*8 +: 8], row[15*8 +: 8], row[16*8 +: 8],
         row[17*8 +: 8], row[18*8 +: 8], row[19*8 +: 8]} = f.dst_mac;
        row[26*8 +: 8] = {7'b0, f.vlan_en};
        {row[28*8 +: 8], row[27*8 +: 8]} = {4'b0, f.vlan_id};
        row[30*8 +: 8] = f.is_v6 ? 8'd6 : 8'd4;
        {row[34*8 +: 8], row[33*8 +: 8], row[32*8 +: 8], row[31*8 +: 8]} = f.src_ipv4;
        {row[38*8 +: 8], row[37*8 +: 8], row[36*8 +: 8], row[35*8 +: 8]} = f.dst_ipv4;
        {row[42*8 +: 8], row[41*8 +: 8]} = f.udp_sp;
        {row[44*8 +: 8], row[43*8 +: 8]} = f.udp_dp;
        row[39*8 +: 8] = f.dscp;
        row[40*8 +: 8] = f.ttl;
        {row[46*8 +: 8], row[45*8 +: 8]} = f.frame_len_min;
        {row[48*8 +: 8], row[47*8 +: 8]} = f.frame_len_max;
        {row[50*8 +: 8], row[49*8 +: 8]} = f.frame_len_step;
        row[92*8 +: 8] = {6'b0, f.sip_mod};
        {row[96*8 +: 8], row[95*8 +: 8], row[94*8 +: 8], row[93*8 +: 8]} = f.sip_mask;
        row[97*8 +: 8] = {6'b0, f.dip_mod};
        {row[101*8 +: 8], row[100*8 +: 8], row[99*8 +: 8], row[98*8 +: 8]} = f.dip_mask;
        row[102*8 +: 8] = {6'b0, f.sp_mod};
        {row[104*8 +: 8], row[103*8 +: 8]} = f.sp_mask;
        row[105*8 +: 8] = {6'b0, f.dp_mod};
        {row[107*8 +: 8], row[106*8 +: 8]} = f.dp_mask;
        row[140*8 +: 8] = {6'b0, f.smac_mod};
        {row[141*8 +: 8], row[142*8 +: 8], row[143*8 +: 8],
         row[144*8 +: 8], row[145*8 +: 8], row[146*8 +: 8]} = f.smac_mask;
        row[147*8 +: 8] = {6'b0, f.dmac_mod};
        {row[148*8 +: 8], row[149*8 +: 8], row[150*8 +: 8],
         row[151*8 +: 8], row[152*8 +: 8], row[153*8 +: 8]} = f.dmac_mask;
        row[154*8 +: 8] = {6'b0, f.vlan_mod};
        {row[156*8 +: 8], row[155*8 +: 8]} = f.vlan_mask;
        for (int b = 0; b < 16; b++) begin
            row[(108+b)*8 +: 8] = f.ipv6_src[127 - b*8 -: 8];
            row[(124+b)*8 +: 8] = f.ipv6_dst[127 - b*8 -: 8];
        end
        row[157*8 +: 8] = {6'b0, f.encap_type};
        row[158*8 +: 8] = f.outer_v6 ? 8'd6 : 8'd4;
        row[159*8 +: 8] = {7'b0, f.rx_tunneled};
        row[160*8 +: 8] = f.outer_ttl;
        row[161*8 +: 8] = f.outer_dscp;
        {row[165*8 +: 8], row[164*8 +: 8], row[163*8 +: 8], row[162*8 +: 8]} = f.outer_src_ipv4;
        {row[169*8 +: 8], row[168*8 +: 8], row[167*8 +: 8], row[166*8 +: 8]} = f.outer_dst_ipv4;
        for (int b = 0; b < 16; b++) begin
            row[(170+b)*8 +: 8] = f.outer_ipv6_src[127 - b*8 -: 8];
            row[(186+b)*8 +: 8] = f.outer_ipv6_dst[127 - b*8 -: 8];
        end
        {row[202*8 +: 8], row[203*8 +: 8], row[204*8 +: 8],
         row[205*8 +: 8], row[206*8 +: 8], row[207*8 +: 8]} = f.inner_dst_mac;
        {row[208*8 +: 8], row[209*8 +: 8], row[210*8 +: 8],
         row[211*8 +: 8], row[212*8 +: 8], row[213*8 +: 8]} = f.inner_src_mac;
        for (int b = 0; b < 12; b++) begin
            row[(214+b)*8 +: 8] = f.sip_mask_hi[b*8 +: 8];
            row[(226+b)*8 +: 8] = f.dip_mask_hi[b*8 +: 8];
        end
        row[238*8 +: 8] = f.l4_proto;
        row[239*8 +: 8] = f.tcp_flags;
        row[240*8 +: 8] = {6'b0, f.frame_template};
        {row[243*8 +: 8], row[242*8 +: 8]} = f.l2_ethertype;
        return row;
    endfunction

    // Structured row -> wire row (word i in [32i +: 32]) via the host builder.
    // `ok` is 0 when the builder refuses the flow (the row is then all zero).
    function automatic logic [PW_FLOW_WROW_WORDS*32-1:0] pw_sim_flow_wire_row(
            input pw_flow_row_t f, output logic ok);
        bit [PW_FLOW_ROW_BYTES*8-1:0]   cfg;
        bit [PW_FLOW_WROW_WORDS*32-1:0] row;
        int st;
        cfg = pw_encode_flow_row(f);
        st  = pw_dpi_flow_row_build(cfg, row);
        ok  = (st == 0);
        return row;
    endfunction

    function automatic logic [PW_FLOW_DESC_WORDS-1:0][31:0] pw_sim_desc_words(
            input logic [PW_FLOW_WROW_WORDS*32-1:0] row);
        logic [PW_FLOW_DESC_WORDS-1:0][31:0] w;
        for (int i = 0; i < PW_FLOW_DESC_WORDS; i++) w[i] = row[i*32 +: 32];
        return w;
    endfunction

    function automatic pw_flow_tmpl_t pw_sim_tmpl_beat(
            input logic [PW_FLOW_WROW_WORDS*32-1:0] row, input int beat);
        pw_flow_tmpl_t t;
        int base;
        t = '0;
        if (beat < PW_FLOW_TMPL_BEATS) begin
            base  = (PW_FLOW_DESC_WORDS + beat * PW_FLOW_BEAT_WORDS) * 32;
            t.t   = row[base +: 64];
            t.m   = row[base + 64 +: 64];
            t.sel = row[base + 128 +: 20];
        end
        return t;
    endfunction
endpackage

`endif
