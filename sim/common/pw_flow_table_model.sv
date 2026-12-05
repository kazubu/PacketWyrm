// Simulation model of the generator-facing side of pw_flow_table_bram: the
// scheduling descriptors plus one read port, fed straight from an array of
// structured test rows.
//
// Timing matches the real table (descriptor: registered, 1-cycle; template:
// registered, advances on tmpl_en_i). The wire row is rebuilt through the host
// builder at read time, so a testbench may change f_rows_i on the fly exactly
// as it could with the old `rd_row <= f_rows[rd_addr]` model.

`default_nettype none

module pw_flow_table_model
    import pw_axis_pkg::*;
    import pw_flow_sim_pkg::*;
#(
    parameter int SLOTS = 8
) (
    input  wire                      clk,
    input  pw_flow_row_t             f_rows_i [SLOTS],
    // What the real table's commit walk would hold for these rows.
    output pw_flow_sched_t           flow_sched_o [SLOTS],
    input  wire  [$clog2(SLOTS)-1:0] rd_addr_i,
    output pw_flow_desc_t            rd_desc_o,
    input  wire  [$clog2(SLOTS)+PW_FLOW_BEAT_AW-1:0] tmpl_addr_i,
    input  wire                      tmpl_en_i,
    output pw_flow_tmpl_t            tmpl_o
);
    localparam int SW = $clog2(SLOTS);
    initial begin rd_desc_o = '0; tmpl_o = '0; end
    always_comb for (int s = 0; s < SLOTS; s++) begin
        logic ok;
        logic [PW_FLOW_WROW_WORDS*32-1:0] row;
        row = pw_sim_flow_wire_row(f_rows_i[s], ok);
        flow_sched_o[s] = pw_flow_sched_unpack(pw_sim_desc_words(row), ok);
    end
    always_ff @(posedge clk) begin
        logic ok;
        logic [PW_FLOW_WROW_WORDS*32-1:0] row;
        row = pw_sim_flow_wire_row(f_rows_i[rd_addr_i], ok);
        rd_desc_o <= pw_flow_desc_unpack(pw_sim_desc_words(row));
        if (tmpl_en_i) begin
            row = pw_sim_flow_wire_row(f_rows_i[tmpl_addr_i[PW_FLOW_BEAT_AW +: SW]], ok);
            tmpl_o <= pw_sim_tmpl_beat(row, int'(tmpl_addr_i[PW_FLOW_BEAT_AW-1:0]));
        end
    end
endmodule

`default_nettype wire
