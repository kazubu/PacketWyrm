// PacketWyrm BRAM-backed latency histogram.
//
// Stores the per-flow power-of-two latency distribution in a single
// shared block RAM instead of flip-flops, so NUM_FLOWS can scale far
// past the ~8 the FF-based histogram allowed (the histogram was the
// dominant FF consumer in the data plane).
//
// Memory layout: one 64-bit counter per (flow, bucket), flat-indexed
//   addr = flow * NUM_BUCKETS + bucket
//
// It is fed by registered histogram *events* from each ingress port's
// RX checker -- one event per counted TEST_RX frame, carrying the
// flow id and the (already computed) log2 latency bucket. The events
// are accumulated read-modify-write into the BRAM. The host reads the
// distribution live through an independent registered read port.
//
// BRAM port usage (true dual-port, 1 write + extra reads):
//   * Port A : the accumulate engine -- a two-phase read-then-write
//              RMW. One physical address port,
//              read on one cycle, write on the next, so the engine
//              retires one event every two cycles. That is far above
//              the worst-case event rate: each port emits at most one
//              event per Ethernet frame (>= ~9 cycles for a 64-byte
//              frame at 64 bits/cycle), so two ports together stay
//              well under one event every two cycles.
//   * Port B : the host read port (rd_addr_i -> rd_data_o), fully
//              independent of the accumulate engine.
//
// Hazards / assumptions (documented):
//   * Same-address back-to-back RMW would read stale data. It cannot
//     happen here: a given flow's RX lands on exactly one ingress
//     port, so the two event streams never target the same flow, and
//     a single port cannot emit two events for the same flow within
//     the two-cycle RMW window (frame spacing). Different addresses
//     have no hazard.
//   * A clear takes effect in one cycle (per-flow blank flags + a
//     touched bit per bucket, see below) and drops only what was pending
//     or arriving in that cycle, so clearing under traffic loses no
//     sample that arrives after it.
//   * The host read is live (not an atomic snapshot across buckets);
//     acceptable for a distribution. The loss / min / max counters
//     that must be atomic stay in the checker's flip-flops.

`default_nettype none

module pw_lat_histogram #(
    parameter int NUM_FLOWS   = 8,
    parameter int NUM_BUCKETS = 16,    // power-of-2 latency buckets
    parameter int N_EV        = 2,     // number of event sources (ingress ports)
    parameter int RD_ADDR_W   = 16     // host read address bus width
) (
    input  wire                   clk,
    input  wire                   rst_n,

    // Synchronous clear: every count reads 0 from the next cycle on (also
    // after reset). Events pending or arriving in the cycle of the clear
    // belong to before it and are dropped; none is dropped afterwards.
    input  wire                   clear_i,

    // Registered histogram events, one bus per ingress port.
    input  wire                   ev_valid_i  [N_EV],
    input  wire [15:0]            ev_flow_i   [N_EV],
    input  wire [15:0]            ev_bucket_i [N_EV],

    // Host read port: flat (flow*NUM_BUCKETS+bucket) address in,
    // registered 64-bit count out (1-cycle latency).
    input  wire [RD_ADDR_W-1:0]   rd_addr_i,
    output logic [63:0]           rd_data_o
);

    localparam int DEPTH = NUM_FLOWS * NUM_BUCKETS;
    localparam int AW    = (DEPTH <= 1) ? 1 : $clog2(DEPTH);
    localparam int RRW   = (N_EV  <= 1) ? 1 : $clog2(N_EV);

    // ---- the storage --------------------------------------------------
    (* ram_style = "block" *) logic [63:0] mem [DEPTH];
    logic [63:0] doutA;   // port A read data (accumulate engine)
    logic [63:0] doutB;   // port B read data (host)

    // ---- per-source pending event holders -----------------------------
    // One in-flight event per source; round-robin drained by the engine.
    // Frame spacing guarantees a holder is drained long before the same
    // source produces its next event, so a depth of one cannot overflow.
    logic            hv [N_EV];
    logic [AW-1:0]   ha [N_EV];
    logic [RRW-1:0]  rr;

    // Flat address of each source's incoming event.
    logic [AW-1:0]   ev_flat [N_EV];
    always_comb begin
        for (int s = 0; s < N_EV; s++)
            ev_flat[s] = AW'(ev_flow_i[s] * NUM_BUCKETS + ev_bucket_i[s]);
    end

    // Round-robin pick among pending sources, starting at rr.
    logic           sel_v;
    logic [RRW-1:0] sel_idx;
    logic [AW-1:0]  sel_addr;
    always_comb begin
        sel_v    = 1'b0;
        sel_idx  = '0;
        for (int k = 0; k < N_EV; k++) begin
            automatic int idx = (int'(rr) + k) % N_EV;
            if (!sel_v && hv[idx]) begin
                sel_v   = 1'b1;
                sel_idx = RRW'(idx);
            end
        end
        sel_addr = ha[sel_idx];
    end

    // ---- clear without a walk -----------------------------------------
    // The block RAM cannot be zeroed in one cycle. Instead each flow has a
    // "blank" flag (set for all flows by reset and by clear_i) and a small RAM
    // word with one bit per bucket: the bucket has been written since the
    // flow was last blank. A count is real only if its flow is not blank and
    // its bit is set; otherwise it reads 0 (to the engine and to the host)
    // and the first increment writes 1.
    localparam int FW = (NUM_FLOWS   <= 1) ? 1 : $clog2(NUM_FLOWS);
    localparam int BW = (NUM_BUCKETS <= 1) ? 1 : $clog2(NUM_BUCKETS);
    logic [NUM_FLOWS-1:0]   blank;
    logic [NUM_BUCKETS-1:0] touched [NUM_FLOWS];
    function automatic logic [FW-1:0] flow_of(input logic [AW-1:0] a);
        return FW'(int'(a) / NUM_BUCKETS);
    endfunction
    function automatic logic [BW-1:0] bkt_of(input logic [AW-1:0] a);
        return BW'(int'(a) % NUM_BUCKETS);
    endfunction

    // ---- accumulate engine ---------------------------------------------
    typedef enum logic [0:0] { ST_READ, ST_WRITE } state_e;
    state_e        state;
    logic [AW-1:0] eng_addr;
    logic          eng_real;      // the word being read holds a real count
    wire [FW-1:0]  eng_f = flow_of(eng_addr);
    wire [BW-1:0]  eng_b = bkt_of(eng_addr);

    // Port A address / write controls (combinational).
    logic [AW-1:0] addrA;
    logic          weA;
    logic [63:0]   dinA;
    always_comb begin
        addrA = eng_addr;
        weA   = 1'b0;
        dinA  = '0;
        unique case (state)
            ST_READ:  begin addrA = sel_addr;          weA = 1'b0;                    end
            ST_WRITE: begin addrA = eng_addr;          weA = 1'b1;
                            dinA = (eng_real ? doutA : 64'd0) + 64'd1;                end
            default:  ;
        endcase
    end

    // BRAM: port A (RMW + clear) with read-back, port B (host read).
    always_ff @(posedge clk) begin
        if (weA) mem[addrA] <= dinA;
        doutA <= mem[addrA];
        doutB <= mem[rd_addr_i[AW-1:0]];
    end
    // Host read: the count, or 0 if the word is not real (flags sampled with
    // the address, like the RAM).
    logic rd_real_q;
    wire [FW-1:0] rd_f = flow_of(rd_addr_i[AW-1:0]);
    wire [BW-1:0] rd_b = bkt_of(rd_addr_i[AW-1:0]);
    always_ff @(posedge clk)
        rd_real_q <= !clear_i && !blank[rd_f] && touched[rd_f][rd_b];
    assign rd_data_o = rd_real_q ? doutB : 64'd0;

    // touched bits (reset-less RAM; `blank` gives them meaning)
    always_ff @(posedge clk)
        if (state == ST_WRITE)
            touched[eng_f] <= (blank[eng_f] ? '0 : touched[eng_f]) | (NUM_BUCKETS'(1) << eng_b);

    // Engine FSM + pending-event bookkeeping.
    logic consume [N_EV];
    always_comb begin
        for (int s = 0; s < N_EV; s++)
            consume[s] = (state == ST_READ) && sel_v && (sel_idx == RRW'(s));
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= ST_READ;
            eng_addr <= '0;
            eng_real <= 1'b0;
            rr       <= '0;
            blank    <= '1;
            for (int s = 0; s < N_EV; s++) begin
                hv[s] <= 1'b0;
                ha[s] <= '0;
            end
        end else begin
            unique case (state)
                ST_READ: begin
                    if (sel_v) begin
                        eng_addr <= sel_addr;
                        eng_real <= !blank[flow_of(sel_addr)] &&
                                    touched[flow_of(sel_addr)][bkt_of(sel_addr)];
                        rr       <= RRW'((int'(sel_idx) + 1) % N_EV);
                        state    <= ST_WRITE;
                    end
                end
                ST_WRITE: begin
                    blank[eng_f] <= 1'b0;
                    state        <= ST_READ;
                end
                default: state <= ST_READ;
            endcase

            // Pending-event holders.
            for (int s = 0; s < N_EV; s++) begin
                if (consume[s]) begin
                    // Consumed this cycle; re-arm only if a new event arrives.
                    hv[s] <= ev_valid_i[s];
                    if (ev_valid_i[s]) ha[s] <= ev_flat[s];
                end else if (ev_valid_i[s]) begin
                    hv[s] <= 1'b1;
                    ha[s] <= ev_flat[s];
                end
            end

            // Clear: every flow blank; whatever is pending, arriving or being
            // written this cycle is from before the clear and is void.
            if (clear_i) begin
                blank <= '1;
                state <= ST_READ;
                for (int s = 0; s < N_EV; s++) hv[s] <= 1'b0;
            end
        end
    end

endmodule

`default_nettype wire
