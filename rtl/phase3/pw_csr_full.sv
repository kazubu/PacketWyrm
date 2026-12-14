// PacketWyrm Phase 3 full CSR fabric.
//
// AXI4-Lite slave (20-bit address space = the 1 MB BAR0) that wraps
// (window bases per packetwyrm/csr.h; map details at the localparams below):
//   - The identity / global control / timestamp registers from
//     pw_csr_min.
//   - The TEST_RX flow-id map (0x0400..0x07FF).
//   - The unified field+UDF+hash classifier programming: comparators
//     (0x2000), UDFs (0x2100), rules (0x2200), hash key-mask (0x2F00)
//     and the hash exact table (0x8_0000..). (The legacy
//     pw_classifier_window has been retired.)
//   - The flow table window (0x2_0000..): template rows, forwarded to the
//     data plane's pw_flow_table_bram.
//   - The latency-histogram window (0x6_0000..) as an addressed
//     pass-through to the data plane's BRAM histogram
//     (pw_lat_histogram): the read address decodes to a flat
//     (flow,bucket) BRAM address and the 64-bit count returns one
//     cycle later.
//   - The stats snapshot window (0x7_0000..) via pw_stats_snapshot.
//
// A single AXI-Lite write decode produces the `wr_en/wr_addr/wr_data`
// strobe that the classifier and flow windows consume. Writes to
// PWFPGA_REG_STATS_SNAPSHOT_TRIGGER trigger the stats shadow;
// the histogram is read live (not snapshotted).

`default_nettype none

import pw_classifier_pkg::*;
import pw_axis_pkg::*;

module pw_csr_full #(
    parameter int          ADDR_W          = 20,   // 1 MB map; the per-flow windows sit above 64 KB
    parameter logic [31:0] CAPABILITIES    = 32'h0,
    parameter int          NUM_PORTS       = 2,
    parameter int          NUM_FLOWS       = 8,
    parameter int          NUM_LOGICAL_IFS = 0,
    parameter int          NUM_CLASSIFIER  = 8,
    parameter int          NUM_HIST_BINS   = 16,
    parameter int          MAP_DEPTH       = 256,
    parameter int          NCMP            = 12,
    parameter int          NUDF            = 2,
    parameter int          NRULE           = 32,
    parameter int          HASH_DEPTH      = 128,   // hash buckets
    parameter int          HASH_WAYS       = 1,     // hash entries per bucket (power of two)
    parameter bit          INJ_TS_EXT      = 1'b0   // 1: inject TX timestamp comes from inj_tx_ts_i
) (
    input  wire              s_axi_aclk,
    input  wire              s_axi_aresetn,

    input  wire [ADDR_W-1:0] s_axi_awaddr,
    input  wire              s_axi_awvalid,
    output reg               s_axi_awready,

    input  wire [31:0]       s_axi_wdata,
    input  wire [3:0]        s_axi_wstrb,
    input  wire              s_axi_wvalid,
    output reg               s_axi_wready,

    output reg  [1:0]        s_axi_bresp,
    output reg               s_axi_bvalid,
    input  wire              s_axi_bready,

    input  wire [ADDR_W-1:0] s_axi_araddr,
    input  wire              s_axi_arvalid,
    output reg               s_axi_arready,

    output reg  [31:0]       s_axi_rdata,
    output reg  [1:0]        s_axi_rresp,
    output reg               s_axi_rvalid,
    input  wire              s_axi_rready,

    input  wire [63:0]       timestamp_i,
    // Inject TX timestamp from the DMA slow path (used when INJ_TS_EXT = 1;
    // otherwise the CSR inject window's own latch is read).
    input  wire [63:0]       inj_tx_ts_i,
    output wire [31:0]       global_control_o,
    input  wire [31:0]       error_status_set_i,

    // Live data-plane health for GLOBAL_STATUS readback (same clk domain as the
    // CSR, so no CDC): the sticky error bit that drives the front-panel R/G LED
    // (set on any lost/decode error since the last stats-clear) and an activity
    // flag. Lets software read the true LED state (err_sticky was previously
    // unreadable). See PWFPGA_GLOBAL_STATUS_* in csr.h.
    input  wire              status_err_i,
    input  wire              status_activity_i,

    // On-chip SYSMON telemetry (raw ADC codes, MSB-aligned as SYSMONE4 DRP
    // returns them: measurement in [15:4]). Driven by pw_sysmon in the board
    // top; readable via REG_SYSMON_*.
    input  wire [15:0]       sysmon_temp_i,
    input  wire [15:0]       sysmon_vccint_i,
    input  wire [15:0]       sysmon_vccaux_i,

    // GPIO cross-card time-sync (pw_gpio_sync): ctrl is host-written, the
    // latched edge timestamp / sequence / raw pad inputs are read back.
    output wire [31:0]       gpio_sync_ctrl_o,
    input  wire [63:0]       gpio_sync_ts_i,
    input  wire [31:0]       gpio_sync_seq_i,
    input  wire [5:0]        gpio_sync_gpio_in_i,

    // Per-SFP I2C management bus (SW bit-bang, open-drain). drive_low[i]=1 pulls
    // the line low; =0 releases it (external pull-up -> 1). Lines:
    //   [0] SFP0 SCL  [1] SFP0 SDA  [2] SFP1 SCL  [3] SFP1 SDA.
    // in_i is the (synchronised) pad readback, same bit order. Used to read the
    // SFP module EEPROM (0xA0 base ID @ i2c 0x50, 0xA2 DOM @ 0x51).
    output wire [3:0]        sfp_i2c_drive_low_o,
    input  wire [3:0]        sfp_i2c_in_i,

    // Per-flow cross-card latency correction: a committed 64-bit value + its
    // flow slot, pulsed to the data plane's correction table on each HI write.
    output reg                            lat_corr_wr_en_o,
    output reg [$clog2(NUM_FLOWS)-1:0]    lat_corr_wr_slot_o,
    output reg [63:0]                     lat_corr_wr_data_o,

    // Counters from the data plane (driven into the stats /
    // histogram snapshot modules).
    input  wire [31:0]       port_drops_i      [NUM_PORTS],
    input  wire [47:0]       rx_frames_i       [NUM_PORTS],
    input  wire [47:0]       rx_bytes_i        [NUM_PORTS],
    input  wire [47:0]       tx_frames_i       [NUM_PORTS],
    input  wire [47:0]       tx_bytes_i        [NUM_PORTS],
    input  wire [47:0]       rx_fcs_err_i      [NUM_PORTS],
    input  wire [31:0]       link_up_cnt_i     [NUM_PORTS],
    input  wire [31:0]       link_down_cnt_i   [NUM_PORTS],
    input  wire [31:0]       block_lock_loss_i [NUM_PORTS],
    input  wire [31:0]       rx_unmatched_i       [NUM_PORTS],
    input  wire [31:0]       last_unmatched_ctx_i [NUM_PORTS],
    input  wire [31:0]       last_unmatched_fid_i [NUM_PORTS],
    // Per-flow stats are BRAM-backed in the data plane; the snapshot walks
    // them via flow_rd_addr_o (out to the data plane) and these scalar inputs.
    output logic [$clog2(NUM_FLOWS)-1:0] flow_rd_addr_o,
    // Ports whose RX records the snapshot reads (all by default): lets the host
    // see one port's share of a flow that is received on several.
    output logic [NUM_PORTS-1:0]         flow_rd_ports_o,
    input  wire [63:0]       flow_rx_i,
    input  wire [63:0]       flow_lost_i,
    input  wire [63:0]       flow_dup_i,
    input  wire [63:0]       flow_ooo_i,
    input  wire [63:0]       flow_last_seq_i,
    input  wire [63:0]       flow_min_lat_i,
    input  wire [63:0]       flow_max_lat_i,
    input  wire [63:0]       flow_sum_lat_i,
    input  wire [63:0]       flow_samples_i,
    input  wire [31:0]       flow_jit_min_i,
    input  wire [31:0]       flow_jit_max_i,
    input  wire [63:0]       flow_jit_sum_i,
    input  wire [47:0]       flow_tx_i,
    input  wire [63:0]       flow_tx_bytes_i,
    input  wire [63:0]       flow_rx_bytes_i,

    // Decoded CSR write strobe for the BRAM-backed flow table (now in
    // pw_data_plane_axis). The flow window range is filtered there.
    output logic                          flow_wr_en_o,
    output logic [ADDR_W-1:0]             flow_wr_addr_o,
    output logic [31:0]                   flow_wr_data_o,

    // TEST_RX flow-id map programming (PWFPGA_WIN_FLOWID_MAP). A write to
    // base + flow_id*4 with data {[31] valid, [15:0] local_flow_id} stages
    // map[flow_id] in the data plane's pw_flowid_map.
    output logic                          map_wr_en_o,
    output logic [$clog2(MAP_DEPTH)-1:0]  map_wr_addr_o,
    output logic                          map_wr_valid_o,
    output logic [$clog2(NUM_FLOWS)-1:0]  map_wr_lfid_o,
    output logic [NUM_PORTS-1:0]          map_wr_ports_o,  // ports the entry is written to

    // Unified field+UDF classifier programming (pw_field_classifier). Each entry
    // is written field-by-field; the entry commits (a *_wr_en pulse) on the last
    // sub-word so the classifier latches the whole entry at once.
    output logic                          cmp_wr_en_o,
    output logic [$clog2(NCMP)-1:0]       cmp_wr_idx_o,
    output logic [4:0]                    cmp_wr_src_o,
    output logic [31:0]                   cmp_wr_mask_o,
    output logic [31:0]                   cmp_wr_value_o,
    output logic                          udf_wr_en_o,
    output logic [$clog2(NUDF)-1:0]       udf_wr_idx_o,
    output logic [15:0]                   udf_wr_offset_o,
    output logic [31:0]                   udf_wr_mask_o,
    output logic [31:0]                   udf_wr_value_o,
    output logic                          rule_wr_en_o,
    output logic [$clog2(NRULE)-1:0]      rule_wr_idx_o,
    output logic [NCMP+NUDF-1:0]          rule_wr_care_o,
    output logic [2:0]                    rule_wr_action_o,
    output logic [3:0]                    rule_wr_egress_o,
    output logic [31:0]                   rule_wr_lfid_o,
    output logic [31:0]                   rule_wr_lif_o,
    output logic [7:0]                    rule_wr_prio_o,
    output logic                          rule_wr_enable_o,

    // Hash exact-table programming (pw_hash_classifier). The 168-bit key is
    // staged over 6 words; the control word ({[31]valid,[lfw-1:0]lfid}) commits
    // the entry at its bucket index. seed is a persistent register.
    // One seed and one index mask per port (port p at [p*32 +: 32] / [p*352 +: 352]).
    output logic [NUM_PORTS*32-1:0]       hash_seed_o,
    output logic [NUM_PORTS*352-1:0]      hash_mask_o,   // index (hash) mask (11 words)
    output logic [NUM_PORTS-1:0]          hash_wr_ports_o, // ports the entry is written to
    output logic                          hash_wr_en_o,
    output logic [$clog2(HASH_DEPTH)-1:0] hash_wr_index_o,
    output logic [((HASH_WAYS > 1) ? $clog2(HASH_WAYS) : 1)-1:0] hash_wr_way_o,
    output logic                          hash_wr_valid_o,
    output logic [351:0]                  hash_wr_key_o,
    output logic [351:0]                  hash_wr_mask_o,  // the entry's own mask
    output logic [$clog2(NUM_FLOWS)-1:0]  hash_wr_lfid_o,

    // Live latency-histogram read port into the data plane's BRAM
    // (pw_lat_histogram). Flat (flow*NUM_HIST_BINS+bucket) address out,
    // 64-bit count back one cycle later.
    output logic [15:0]                   hist_rd_addr_o,
    input  wire  [63:0]                   hist_rd_data_i,

    // Soft clear pulse for the RX checkers (write to STATS_CLEAR_ADDR).
    output logic                          stats_clear_o,

    // Data-plane soft reset pulse (write to DP_RESET_ADDR): resets the
    // wedge-prone datapath state machines (gen / SAF / arbiters) so a
    // wedged data plane recovers without a JTAG reconfig.
    output logic                          dp_soft_rst_o,

    // In-system SPI flash master pins (wired to STARTUPE3 in the board
    // top). Lets the host erase/program/read the config flash live.
    output logic                          spi_sck_o,
    output logic                          spi_cs_n_o,
    output logic                          spi_mosi_o,
    input  wire                           spi_miso_i,

    // In-band reconfiguration trigger: pulses when the host writes the
    // magic to REG_REBOOT. Drives pw_icap_reboot (ICAP IPROG) -> the FPGA
    // reloads its bitstream from flash (PCIe drops; host re-enumerates).
    output logic                          icap_reboot_o,

    // Punt / slow-path RX window (pw_punt_rx_window lives in the top).
    // Addressed read is combinational out / registered back (1-cycle), like
    // the histogram. punt_pop_o pulses when the host writes PUNT_POP.
    output logic                          punt_rd_en_o,
    output logic [15:0]                   punt_rd_addr_o,
    input  wire  [31:0]                   punt_rd_data_i,
    output logic                          punt_pop_o,

    // Slow-path TX inject AXIS master (pw_inject_tx_window lives here; the
    // data plane mixes this into the selected egress port's TX arbiter).
    output logic [63:0]                   inj_m_tdata,
    output logic [7:0]                    inj_m_tkeep,
    output logic                          inj_m_tvalid,
    input  wire                           inj_m_tready,
    output logic                          inj_m_tlast,
    output logic [3:0]                    inj_egress_o
);

    // Top-level register offsets we still serve here (the rest live
    // in their windows). Mirrors pw_pkg, expanded to 16-bit.
    localparam logic [15:0] REG_DEVICE_ID      = 16'h0000;
    localparam logic [15:0] REG_VERSION        = 16'h0004;
    localparam logic [15:0] REG_BUILD_ID       = 16'h0008;
    localparam logic [15:0] REG_GIT_HASH       = 16'h000C;
    localparam logic [15:0] REG_CAPABILITIES   = 16'h0010;
    localparam logic [15:0] REG_NUM_PORTS      = 16'h0014;
    localparam logic [15:0] REG_NUM_FLOWS      = 16'h0018;
    localparam logic [15:0] REG_NUM_LOG_IFS    = 16'h001C;
    localparam logic [15:0] REG_NUM_CLS        = 16'h0020;
    localparam logic [15:0] REG_NUM_HIST_BINS  = 16'h0024;
    // Hash exact-table geometry (read-only; valid when CAPABILITIES has
    // PW_CAP_HASH_GEOM): [7:0] log2(buckets), [15:8] entries per bucket,
    // [23:16] fold id (PW_HASH_FOLD_CRC32). Software refuses to program the
    // table when this differs from what it compiled for.
    localparam logic [15:0] REG_HASH_GEOM      = 16'h0028;
    localparam int          HASH_WAY_W         = (HASH_WAYS > 1) ? $clog2(HASH_WAYS) : 0;
    localparam logic [15:0] REG_GLOBAL_CONTROL = 16'h0100;
    localparam logic [15:0] REG_GLOBAL_STATUS  = 16'h0104;
    localparam logic [15:0] REG_TIMESTAMP_LOW  = 16'h0108;
    localparam logic [15:0] REG_TIMESTAMP_HIGH = 16'h010C;
    localparam logic [15:0] REG_ERROR_STATUS   = 16'h0110;
    // RW (PW_CAP_RX_PER_PORT): [NUM_PORTS-1:0] ports whose RX records the
    // statistics snapshot merges. All ones after reset; 0 is taken as all ones.
    localparam logic [15:0] REG_STATS_PORTS    = 16'h0114;
    localparam logic [15:0] REG_SYSMON_TEMP    = 16'h0124;   // R: [15:0] on-chip temp ADC code (meas in [15:4])
    localparam logic [15:0] REG_SYSMON_SUPPLY  = 16'h0128;   // R: [15:0] VCCINT code, [31:16] VCCAUX code
    localparam logic [15:0] REG_REBOOT         = 16'h0120;   // write magic -> ICAP IPROG
    // GPIO cross-card time-sync (pw_gpio_sync). Identity region, clear of all windows.
    localparam logic [15:0] REG_GPIO_SYNC_CTRL    = 16'h0130; // RW: enable/master/repeat/pins/period
    localparam logic [15:0] REG_GPIO_SYNC_TS_LOW  = 16'h0134; // R : counter latched at last edge (low; latches high)
    localparam logic [15:0] REG_GPIO_SYNC_TS_HIGH = 16'h0138; // R : high half (latched on TS_LOW read)
    localparam logic [15:0] REG_GPIO_SYNC_SEQ     = 16'h013C; // R : edge sequence (matches across cards)
    localparam logic [15:0] REG_GPIO_SYNC_STATUS  = 16'h0140; // R : raw synchronised pad inputs (debug)
    localparam logic [15:0] REG_SFP_I2C           = 16'h0150; // RW: [3:0] drive-low per SFP I2C line; R [19:16] pad in
    // Per-flow cross-card latency correction window: slot i at BASE + i*8 (LO,
    // signed [31:0]) / +4 (HI, [63:32]). Write LO then HI: LO stages a shadow,
    // HI commits {HI,shadow} as a single 64-bit write pulse to the data plane's
    // per-slot table (so the RX checker corrects each flow independently --
    // same-card slots keep 0, cross-card slots carry their TX card's offset).
    localparam logic [19:0] WIN_LATC_BASE = 20'h1_0000;  // .. + NUM_FLOWS*8 (was 0x0180)
    localparam logic [31:0] REBOOT_MAGIC       = 32'h5242_4F54;  // "RBOT"

    // CSR address map. The low 64 KB holds the registers and the fixed-size
    // windows (flow-id map, SPI, classifier comparators / rules, hash mask) at
    // the addresses they have always had, plus the commit / trigger registers
    // (flow commit 0x9FFC, stats snapshot 0xFFFC, stats clear 0xFFF8, data-plane
    // reset 0xFFF4). Everything sized by the number of flows lives above 64 KB,
    // one window per 64 KB-aligned base, so the flow count is no longer bounded
    // by the address map:
    //   0x1_0000  latency correction   8 B / flow
    //   0x2_0000  flow table         640 B / row    (to 0x5_FFFF: 409 rows)
    //   0x6_0000  histogram          128 B / flow   (to 0x6_FFFF: 512 flows)
    //   0x7_0000  stats snapshot     ports @0, flows @0x100 + 128 B / flow
    //   0x8_0000  hash table          64 B / slot   (to 0x9_FFFF: 2048 slots)
    // The low-map regions those windows used to occupy (0x0180.., 0x3000..,
    // 0x5000.., 0xA000.., 0xC000..) are retired: writes are ignored, reads
    // return 0.
    initial begin
        if (ADDR_W < 20) $error("pw_csr_full: ADDR_W must be at least 20");
        if (NUM_FLOWS > 409) $error("pw_csr_full: NUM_FLOWS exceeds the flow-table window");
    end
    // Unified field+UDF classifier windows occupy the old classifier region
    // (0x2000..; the legacy pw_classifier is retired). 16 B/entry, last sub-word
    // commits: comparator (src@+0, mask@+4, value@+8); udf (offset@+0, mask@+4,
    // value@+8); rule (word0@+0, lfid@+4, lif@+8).
    localparam logic [15:0] WIN_FC_CMP_BASE   = 16'h2000;  // 0x2000.. NCMP x 16B
    localparam logic [15:0] WIN_FC_CMP_END    = 16'h2100;
    localparam logic [15:0] WIN_FC_UDF_BASE   = 16'h2100;  // 0x2100.. NUDF x 16B
    localparam logic [15:0] WIN_FC_UDF_END    = 16'h2200;
    localparam logic [15:0] WIN_FC_RULE_BASE  = 16'h2200;  // 0x2200.. NRULE x 16B
    localparam logic [15:0] WIN_FC_RULE_END   = 16'h2600;
    // Hash exact table: 32 B/entry (key words @+0..+0x14, control @+0x18 commits)
    // indexed by the SW-computed bucket. seed reg just below the window.
    localparam logic [15:0] WIN_HMASK_BASE    = 16'h2F00;  // 11 words: index (hash) mask
    localparam logic [15:0] WIN_HMASK_END     = 16'h2F30;
    // 11 words: the mask of the NEXT entry committed (PW_CAP_HASH_EMASK). An
    // entry committed without it takes the index mask, which is what software
    // from before the capability expects (one mask for all).
    localparam logic [15:0] WIN_HEMASK_BASE   = 16'h2F40;
    localparam logic [15:0] WIN_HEMASK_END    = 16'h2F70;
    // Per-port index mask + seed (PW_CAP_RX_PER_PORT): 64 B per port, mask words
    // @+0..+0x28, seed @+0x2C. A write to 0x2F00.. / 0x2FFC sets every port.
    localparam logic [15:0] WIN_HPORT_BASE    = 16'h2C00;
    localparam logic [15:0] WIN_HPORT_END     = 16'h2D00;
    localparam logic [15:0] REG_HASH_SEED     = 16'h2FFC;
    localparam logic [19:0] WIN_HASH_BASE     = 20'h8_0000;  // HASH_DEPTH*HASH_WAYS x 64B
    localparam logic [19:0] WIN_HASH_END      = 20'hA_0000;
    // The window holds 0x20000/64 = 2048 entry slots: bucket*WAYS + way.
    initial begin
        if (HASH_DEPTH * HASH_WAYS * 64 > 20'h2_0000)
            $error("pw_csr_full: HASH_DEPTH*HASH_WAYS exceeds the 2048-slot hash window");
        if (HASH_WAYS < 1 || (HASH_WAYS & (HASH_WAYS - 1)) != 0)
            $error("pw_csr_full: HASH_WAYS must be a power of two");
    end
    localparam logic [15:0] WIN_FIDMAP_BASE    = 16'h0400;  // 0x0400..0x07FF (TEST_RX flow-id map)
    localparam logic [15:0] WIN_FIDMAP_END     = 16'h0800;
    localparam logic [19:0] WIN_HIST_BASE      = 20'h6_0000;  // 64 KB
    localparam logic [19:0] WIN_STATS_BASE     = 20'h7_0000;  // 64 KB
    localparam logic [19:0] WIN_SPAN_64K       = 20'h1_0000;
    localparam logic [15:0] STATS_TRIGGER_ADDR = 16'hFFFC;
    localparam logic [15:0] STATS_CLEAR_ADDR   = 16'hFFF8;
    localparam logic [15:0] DP_RESET_ADDR      = 16'hFFF4;
    // In-system SPI flash window: sits in the free reg region (below the
    // 0x2000 table windows). Spans CTRL/LEN + 512 B TX + 512 B RX.
    localparam logic [15:0] SPI_BASE           = 16'h0800;
    localparam logic [15:0] SPI_SPAN           = 16'h0500;   // 0x0800..0x0CFF

    localparam logic [15:0] PUNT_BASE          = 16'h1000;   // 0x1000..0x1FFF
    localparam logic [15:0] PUNT_SPAN          = 16'h1000;
    localparam logic [15:0] PUNT_POP_ADDR      = PUNT_BASE + 16'h000C;

    localparam logic [15:0] INJ_BASE           = 16'h0D00;   // 0x0D00..0x0FFF
    localparam logic [15:0] INJ_SPAN           = 16'h0300;
    localparam logic [15:0] HIST_STRIDE        = 16'd128;   // 16 buckets * 8 B per flow

    import pw_version_pkg::*;
    import pw_pkg::*;

    // --- write-side FSM ------------------------------------------
    reg  [ADDR_W-1:0] awaddr_q;
    reg               aw_captured;
    reg  [31:0]       global_control_q;
    reg  [31:0]       error_status_q;
    reg  [31:0]       timestamp_high_latched;
    reg  [31:0]       gpio_sync_ctrl_q;
    reg  [31:0]       gpio_sync_ts_high_latched;
    reg  [3:0]        sfp_i2c_drive_low_q;    // SW-driven open-drain low enables
    // Per-flow lat correction: a LO write stages into this shadow; the matching
    // HI write commits {wdata_hi, shadow} as a single 64-bit pulse to the data
    // plane (atomic: the checker never sees a torn {old_hi,new_lo} value, which
    // a sample could latch into max/sum/hist). SW writes LO then HI per slot.
    reg  [31:0]       lat_corr_lo_shadow;

    wire [31:0] timestamp_low  = timestamp_i[31:0];
    wire [31:0] timestamp_high = timestamp_i[63:32];

    assign global_control_o = global_control_q;
    assign gpio_sync_ctrl_o = gpio_sync_ctrl_q;
    assign sfp_i2c_drive_low_o = sfp_i2c_drive_low_q;

    // Strobe to the windows when an AXI-Lite write transaction completes.
    logic              wr_en;
    logic [ADDR_W-1:0] wr_addr;
    logic [31:0]       wr_data;

    // Field-classifier write accumulators (earlier sub-words staged; the last
    // sub-word commits the entry). cmp: src+mask staged, value commits. udf:
    // offset+mask staged, value commits. rule: word0+lfid staged, lif commits.
    logic [4:0]            cmp_acc_src;
    logic [31:0]           cmp_acc_mask;
    logic [15:0]           udf_acc_offset;
    logic [31:0]           udf_acc_mask;
    logic [NCMP+NUDF-1:0]  rule_acc_care;
    logic [2:0]            rule_acc_action;
    logic [3:0]            rule_acc_egress;
    logic [7:0]            rule_acc_prio;
    logic                  rule_acc_enable;
    logic [31:0]           rule_acc_lfid;
    logic [351:0]          hash_acc_key;       // 11 staged key words
    logic [351:0]          hash_acc_emask;     // 11 staged entry-mask words
    logic                  hash_emask_staged;  // ... written since the last commit
    // One-cycle write pipeline for hash_acc_key. The 352-bit register is wide and
    // its word-write was the dp_clk/axi_aclk-critical path (the AXI clock-converter
    // handshake fed s_axi_wdata straight into it). Latch the word + index off the
    // handshake first (short), apply to hash_acc_key the next cycle (reg->reg,
    // short). Safe: this write FSM is single-outstanding -- a B-handshake
    // (bvalid/bready) sits between any two accepted write beats, so consecutive CSR
    // writes are >=1 cycle apart (the AXI clock-converter handshake widens that
    // further). The 1-cycle stage therefore always drains before the next word write
    // AND before the @+0x2C commit reads hash_acc_key (a translate_off assert at the
    // commit guards this should the write side ever change).
    logic                  hk_wr_q;
    logic [3:0]            hk_word_q;
    logic                  hk_emask_q;         // the word belongs to hash_acc_emask
    logic [31:0]           hk_data_q;

    // Snapshot trigger (write 1 to STATS_TRIGGER_ADDR latches the
    // stats + histogram shadows in lockstep).
    logic              snapshot_trigger;

    always_ff @(posedge s_axi_aclk or negedge s_axi_aresetn) begin
        // W1C clear mask for ERROR_STATUS, valid this cycle only. The sticky
        // register has a SINGLE assignment point (bottom of the else branch)
        // merging this clear with the external set. A separate
        // `error_status_q <= error_status_q & ~wdata` inside the write case
        // would be dead code: the textually later sticky-set NBA would win
        // and every W1C write would be silently discarded.
        logic [31:0] err_w1c;
        err_w1c = '0;
        if (!s_axi_aresetn) begin
            s_axi_awready    <= 1'b0;
            s_axi_wready     <= 1'b0;
            s_axi_bvalid     <= 1'b0;
            s_axi_bresp      <= 2'b00;
            aw_captured      <= 1'b0;
            awaddr_q         <= '0;
            global_control_q <= '0;
            gpio_sync_ctrl_q <= '0;
            sfp_i2c_drive_low_q <= '0;   // release both SFP I2C buses at reset
            lat_corr_lo_shadow  <= '0;
            lat_corr_wr_en_o    <= 1'b0;
            lat_corr_wr_slot_o  <= '0;
            lat_corr_wr_data_o  <= '0;
            error_status_q   <= '0;
            wr_en            <= 1'b0;
            wr_addr          <= '0;
            wr_data          <= '0;
            snapshot_trigger <= 1'b0;
            stats_clear_o    <= 1'b0;
            dp_soft_rst_o    <= 1'b0;
            icap_reboot_o    <= 1'b0;
            punt_pop_o       <= 1'b0;
            hash_seed_o      <= '0;
            hash_mask_o      <= '0;
            hk_wr_q          <= 1'b0;
            hash_emask_staged <= 1'b0;
            flow_rd_ports_o  <= '1;
        end else begin
            wr_en            <= 1'b0;
            map_wr_en_o      <= 1'b0;
            hash_wr_en_o     <= 1'b0;
            lat_corr_wr_en_o <= 1'b0;   // pulse: set only on a lat-corr HI write below
            hk_wr_q          <= 1'b0;   // pulse: cleared each cycle, set on a hash word write below
            // Apply the pipelined hash-key word write (registered last cycle).
            if (hk_wr_q && !hk_emask_q) hash_acc_key[hk_word_q*32 +: 32]   <= hk_data_q;
            if (hk_wr_q &&  hk_emask_q) hash_acc_emask[hk_word_q*32 +: 32] <= hk_data_q;
            cmp_wr_en_o      <= 1'b0;
            udf_wr_en_o      <= 1'b0;
            rule_wr_en_o     <= 1'b0;
            snapshot_trigger <= 1'b0;
            stats_clear_o    <= 1'b0;
            dp_soft_rst_o    <= 1'b0;
            icap_reboot_o    <= 1'b0;
            punt_pop_o       <= 1'b0;

            if (!aw_captured && s_axi_awvalid) begin
                aw_captured   <= 1'b1;
                awaddr_q      <= s_axi_awaddr;
                s_axi_awready <= 1'b1;
            end else begin
                s_axi_awready <= 1'b0;
            end

            if (aw_captured && s_axi_wvalid && !s_axi_bvalid) begin
                s_axi_wready <= 1'b1;
                s_axi_bvalid <= 1'b1;
                s_axi_bresp  <= 2'b00;
                // Local register writes
                case (awaddr_q)
                    REG_GLOBAL_CONTROL: global_control_q <= s_axi_wdata;
                    REG_GPIO_SYNC_CTRL: gpio_sync_ctrl_q <= s_axi_wdata;
                    REG_SFP_I2C:        sfp_i2c_drive_low_q <= s_axi_wdata[3:0];
                    REG_ERROR_STATUS:   err_w1c          = s_axi_wdata;  // W1C (applied below)
                    default: /* defer to windows */ ;
                endcase
                // Per-flow lat correction window (0x0180 .. +NUM_FLOWS*8). LO
                // (offset&4==0) stages the shadow; HI (offset&4) commits
                // {wdata, shadow} as a one-cycle write pulse to slot off>>3.
                if (awaddr_q >= WIN_LATC_BASE &&
                    awaddr_q <  WIN_LATC_BASE + 20'(NUM_FLOWS*8)) begin
                    logic [15:0] lc_off;
                    lc_off = 16'(awaddr_q - WIN_LATC_BASE);
                    if (lc_off[2]) begin
                        lat_corr_wr_data_o <= {s_axi_wdata, lat_corr_lo_shadow};
                        lat_corr_wr_slot_o <= lc_off[3 +: $clog2(NUM_FLOWS)];
                        lat_corr_wr_en_o   <= 1'b1;
                    end else begin
                        lat_corr_lo_shadow <= s_axi_wdata;
                    end
                end
                // Window strobe
                wr_en   <= 1'b1;
                wr_addr <= awaddr_q;
                wr_data <= s_axi_wdata;
                if (awaddr_q == STATS_TRIGGER_ADDR && s_axi_wdata[0])
                    snapshot_trigger <= 1'b1;
                if (awaddr_q == STATS_CLEAR_ADDR && s_axi_wdata[0])
                    stats_clear_o <= 1'b1;
                if (awaddr_q == DP_RESET_ADDR && s_axi_wdata[0])
                    dp_soft_rst_o <= 1'b1;
                if (awaddr_q == REG_REBOOT && s_axi_wdata == REBOOT_MAGIC)
                    icap_reboot_o <= 1'b1;
                if (awaddr_q == PUNT_POP_ADDR && s_axi_wdata[0])
                    punt_pop_o <= 1'b1;
                // TEST_RX flow-id map window: entry[flow_id] at base + flow_id*4.
                // [27:24] names the ports (0 = all, as before PW_CAP_RX_PER_PORT).
                if (awaddr_q == REG_STATS_PORTS)
                    flow_rd_ports_o <= (s_axi_wdata[NUM_PORTS-1:0] == '0) ? '1 : s_axi_wdata[NUM_PORTS-1:0];
                if (awaddr_q >= WIN_FIDMAP_BASE && awaddr_q < WIN_FIDMAP_END) begin
                    map_wr_en_o    <= 1'b1;
                    map_wr_ports_o <= (s_axi_wdata[24 +: NUM_PORTS] == '0) ? '1 : s_axi_wdata[24 +: NUM_PORTS];
                    map_wr_addr_o  <= ($clog2(MAP_DEPTH))'((awaddr_q - WIN_FIDMAP_BASE) >> 2);
                    map_wr_valid_o <= s_axi_wdata[31];
                    map_wr_lfid_o  <= s_axi_wdata[$clog2(NUM_FLOWS)-1:0];
                end
                // Field classifier -- comparator cfg (16B/cmp). Stage src (+0) +
                // mask (+4); commit on value (+8).
                if (awaddr_q >= WIN_FC_CMP_BASE && awaddr_q < WIN_FC_CMP_END) begin
                    case ((awaddr_q - WIN_FC_CMP_BASE) & 16'hF)
                        16'h0: cmp_acc_src  <= s_axi_wdata[4:0];
                        16'h4: cmp_acc_mask <= s_axi_wdata;
                        16'h8: begin
                            cmp_wr_en_o    <= 1'b1;
                            cmp_wr_idx_o   <= ($clog2(NCMP))'((awaddr_q - WIN_FC_CMP_BASE) >> 4);
                            cmp_wr_src_o   <= cmp_acc_src;
                            cmp_wr_mask_o  <= cmp_acc_mask;
                            cmp_wr_value_o <= s_axi_wdata;
                        end
                        default: ;
                    endcase
                end
                // Field classifier -- UDF cfg (16B/udf). Stage offset (+0) + mask
                // (+4); commit on value (+8).
                if (awaddr_q >= WIN_FC_UDF_BASE && awaddr_q < WIN_FC_UDF_END) begin
                    case ((awaddr_q - WIN_FC_UDF_BASE) & 16'hF)
                        16'h0: udf_acc_offset <= s_axi_wdata[15:0];
                        16'h4: udf_acc_mask   <= s_axi_wdata;
                        16'h8: begin
                            udf_wr_en_o     <= 1'b1;
                            udf_wr_idx_o    <= ($clog2(NUDF))'((awaddr_q - WIN_FC_UDF_BASE) >> 4);
                            udf_wr_offset_o <= udf_acc_offset;
                            udf_wr_mask_o   <= udf_acc_mask;
                            udf_wr_value_o  <= s_axi_wdata;
                        end
                        default: ;
                    endcase
                end
                // Field classifier -- rules (16B/rule). word0 (+0) packs care/
                // action/egress/prio/enable; lfid (+4) staged; commit on lif (+8).
                if (awaddr_q >= WIN_FC_RULE_BASE && awaddr_q < WIN_FC_RULE_END) begin
                    case ((awaddr_q - WIN_FC_RULE_BASE) & 16'hF)
                        16'h0: begin
                            rule_acc_care   <= s_axi_wdata[NCMP+NUDF-1:0];
                            rule_acc_action <= s_axi_wdata[16:14];
                            rule_acc_egress <= s_axi_wdata[20:17];
                            rule_acc_prio   <= s_axi_wdata[28:21];
                            rule_acc_enable <= s_axi_wdata[31];
                        end
                        16'h4: rule_acc_lfid <= s_axi_wdata;
                        16'h8: begin
                            rule_wr_en_o     <= 1'b1;
                            rule_wr_idx_o    <= ($clog2(NRULE))'((awaddr_q - WIN_FC_RULE_BASE) >> 4);
                            rule_wr_care_o   <= rule_acc_care;
                            rule_wr_action_o <= rule_acc_action;
                            rule_wr_egress_o <= rule_acc_egress;
                            rule_wr_prio_o   <= rule_acc_prio;
                            rule_wr_enable_o <= rule_acc_enable;
                            rule_wr_lfid_o   <= rule_acc_lfid;
                            rule_wr_lif_o    <= s_axi_wdata;
                        end
                        default: ;
                    endcase
                end
                // Hash exact table: global key mask (11 words), seed register,
                // per-bucket entry (key staged over 11 words @+0..+0x28; control
                // word @+0x2C commits at the bucket index = (addr-base)>>6).
                if (awaddr_q == REG_HASH_SEED)
                    for (int p = 0; p < NUM_PORTS; p++) hash_seed_o[p*32 +: 32] <= s_axi_wdata;
                if (awaddr_q >= WIN_HMASK_BASE && awaddr_q < WIN_HMASK_END) begin
                    automatic int mw = (awaddr_q - WIN_HMASK_BASE) >> 2;
                    if (mw < 11)
                        for (int p = 0; p < NUM_PORTS; p++) hash_mask_o[p*352 + mw*32 +: 32] <= s_axi_wdata;
                end
                if (awaddr_q >= WIN_HPORT_BASE && awaddr_q < WIN_HPORT_END) begin
                    automatic int hp = (awaddr_q - WIN_HPORT_BASE) >> 6;
                    automatic int hw = ((awaddr_q - WIN_HPORT_BASE) & 16'h3F) >> 2;
                    for (int p = 0; p < NUM_PORTS; p++) if (p == hp) begin
                        if (hw < 11)  hash_mask_o[p*352 + hw*32 +: 32] <= s_axi_wdata;
                        if (hw == 11) hash_seed_o[p*32 +: 32]          <= s_axi_wdata;
                    end
                end
                if (awaddr_q >= WIN_HEMASK_BASE && awaddr_q < WIN_HEMASK_END) begin
                    automatic int ew = (awaddr_q - WIN_HEMASK_BASE) >> 2;
                    if (ew < 11) begin
                        hk_wr_q    <= 1'b1;
                        hk_emask_q <= 1'b1;
                        hk_word_q  <= 4'(ew);
                        hk_data_q  <= s_axi_wdata;
                        hash_emask_staged <= 1'b1;
                    end
                end
                if (awaddr_q >= WIN_HASH_BASE && awaddr_q < WIN_HASH_END) begin
                    automatic int sub = (awaddr_q - WIN_HASH_BASE) & 16'h3F;
                    if (sub <= 16'h28) begin
                        // pipeline the wide hash_acc_key write off the handshake (see decl)
                        hk_wr_q    <= 1'b1;
                        hk_emask_q <= 1'b0;
                        hk_word_q  <= 4'((sub >> 2));
                        hk_data_q  <= s_axi_wdata;
                    end else if (sub == 16'h2C) begin
                        hash_wr_en_o    <= 1'b1;
                        // slot = (addr-base)>>6 = bucket * HASH_WAYS + way
                        hash_wr_index_o <= ($clog2(HASH_DEPTH))'((awaddr_q - WIN_HASH_BASE) >> (6 + HASH_WAY_W));
                        hash_wr_way_o   <= (HASH_WAYS > 1)
                            ? ($bits(hash_wr_way_o))'(((awaddr_q - WIN_HASH_BASE) >> 6) & 16'(HASH_WAYS - 1))
                            : '0;
                        hash_wr_valid_o <= s_axi_wdata[31];
                        hash_wr_key_o   <= hash_acc_key;
                        // (no entry mask staged: the index mask, the same on every
                        // port for software that does not stage one)
                        hash_wr_mask_o  <= hash_emask_staged ? hash_acc_emask : hash_mask_o[351:0];
                        hash_wr_ports_o <= (s_axi_wdata[24 +: NUM_PORTS] == '0) ? '1 : s_axi_wdata[24 +: NUM_PORTS];
                        hash_emask_staged <= 1'b0;
                        hash_wr_lfid_o  <= s_axi_wdata[$clog2(NUM_FLOWS)-1:0];
                        // The commit reads hash_acc_key, which must already hold all 11
                        // staged words. The write FSM is single-outstanding (a B-handshake
                        // sits between any two write beats), so the 1-cycle hk_wr_q
                        // pipeline always drains before this commit beat. Guard it: if a
                        // future AXI-write change ever lets a word write land in the beat
                        // immediately before the commit, hk_wr_q would still be pending
                        // here and the committed key would miss that word.
                        // synthesis translate_off
                        assert (!hk_wr_q) else
                            $error("hash commit @+0x2C with a key word still pending in hk_wr_q -- the 1-cycle hash_acc_key pipeline did not drain (AXI write spacing assumption violated)");
                        // synthesis translate_on
                    end
                end
                aw_captured  <= 1'b0;
            end else begin
                s_axi_wready <= 1'b0;
            end

            if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;
            // Single assignment point for the sticky error register: apply
            // this cycle's W1C clear (if any) and OR in the external set.
            // A bit both cleared and set in the same cycle stays set (the
            // new event wins over the stale acknowledgement).
            error_status_q <= (error_status_q & ~err_w1c) | error_status_set_i;
        end
    end

    // --- window read ports ---------------------------------------
    logic [31:0] stats_rdata;
    logic [31:0] spi_rdata;
    logic [31:0] inj_rdata;

    // Slow-path TX inject window: host composes a frame here; it emits the
    // frame as an AXIS master into the data plane egress mux. Region-gated
    // write strobe so writes to other windows do not land in its buffer.
    wire inj_wr_sel = (wr_addr >= INJ_BASE) && (wr_addr < (INJ_BASE + INJ_SPAN));
    pw_inject_tx_window #(
        .ADDR_W   (ADDR_W),
        .BUF_BYTES(512),
        .CTRL_OFF (16'h0000),
        .INFO_OFF (16'h0004),
        .DATA_OFF (16'h0040)
    ) u_inj (
        .clk      (s_axi_aclk),
        .rst_n    (s_axi_aresetn),
        .timestamp_i (timestamp_i),
        .wr_en    (wr_en && inj_wr_sel),
        .wr_addr  (wr_addr - INJ_BASE),
        .wr_data  (wr_data),
        .rd_addr  (ADDR_W'(s_axi_araddr[15:0] - INJ_BASE)),
        .rd_data  (inj_rdata),
        .m_tdata  (inj_m_tdata),
        .m_tkeep  (inj_m_tkeep),
        .m_tvalid (inj_m_tvalid),
        .m_tready (inj_m_tready),
        .m_tlast  (inj_m_tlast),
        .egress_o (inj_egress_o)
    );

    // In-system SPI flash master (live config-flash access over PCIe).
    pw_spi_flash #(
        .ADDR_W   (ADDR_W),
        .WIN_BASE (SPI_BASE),
        .BUF_BYTES(512),
        .CLK_DIV  (8)
    ) u_spi (
        .clk      (s_axi_aclk),
        .rst_n    (s_axi_aresetn),
        // The SPI window decodes a 16-bit offset: gate its writes to the low
        // 64 KB so a flow-table / hash write above it (same low 16 bits) can
        // never alias onto the SPI control registers or TX buffer.
        .wr_en    (wr_en && (wr_addr[ADDR_W-1:16] == '0)),
        .wr_addr  (wr_addr),
        .wr_data  (wr_data),
        .rd_addr  (ADDR_W'(s_axi_araddr[15:0])),
        .rd_data  (spi_rdata),
        .sck      (spi_sck_o),
        .cs_n     (spi_cs_n_o),
        .mosi     (spi_mosi_o),
        .miso     (spi_miso_i)
    );

    // Histogram read decode: the host reads the per-flow latency
    // distribution at WIN_HIST_BASE + flow*HIST_STRIDE + bucket*8 (+0/+4
    // for the lo/hi dword). Decode the current read address into the
    // flat BRAM address (driven into the data plane) and a dword-half
    // select; the registered 64-bit count comes back on hist_rd_data_i
    // one cycle later (handled by the read FSM's wait state below).
    wire [15:0] h_off   = s_axi_araddr[15:0] & 16'hFFFC;   // WIN_HIST_BASE is 64 KB-aligned
    wire [15:0] h_flow  = h_off / HIST_STRIDE;
    wire [15:0] h_boff  = h_off - h_flow * HIST_STRIDE;
    wire [15:0] h_bkt   = h_boff >> 3;
    wire        h_valid = (h_flow < NUM_FLOWS) && (h_bkt < NUM_HIST_BINS);
    wire        h_half  = s_axi_araddr[2];   // +0 -> lo dword, +4 -> hi dword
    assign hist_rd_addr_o = h_valid ? 16'(h_flow * NUM_HIST_BINS + h_bkt) : 16'd0;

    // Punt window read: combinational address out, registered data back one
    // cycle later (same timing as the histogram). rd_en keeps the window's
    // registered read tracking the current address.
    wire ar_low        = (s_axi_araddr[ADDR_W-1:16] == '0);     // in the low 64 KB
    wire punt_sel_rd   = ar_low && (s_axi_araddr[15:0] >= PUNT_BASE) &&
                         (s_axi_araddr[15:0] <  (PUNT_BASE + PUNT_SPAN));
    assign punt_rd_en_o   = punt_sel_rd;
    assign punt_rd_addr_o = s_axi_araddr[15:0] - PUNT_BASE;
    // SPI flash buffers are now block RAM (registered read), so the SPI window
    // read returns one cycle later -- handled by spi_pend like the punt window.
    wire spi_sel_rd    = ar_low && (s_axi_araddr[15:0] >= SPI_BASE) &&
                         (s_axi_araddr[15:0] <  (SPI_BASE + SPI_SPAN));

    // The flow table itself is now BRAM-backed and lives in pw_data_plane_axis
    // (co-located with the generators for the read path). Export the decoded
    // CSR write strobe so the data plane's pw_flow_table_bram can stage it.
    assign flow_wr_en_o   = wr_en;
    assign flow_wr_addr_o = wr_addr;
    assign flow_wr_data_o = wr_data;

    pw_stats_snapshot #(
        .PORTS    (NUM_PORTS),
        .NUM_FLOWS(NUM_FLOWS)
    ) u_stats (
        .clk            (s_axi_aclk),
        .rst_n          (s_axi_aresetn),
        .trigger_i      (snapshot_trigger),
        .flow_rd_addr_o (flow_rd_addr_o),
        .port_drops_i   (port_drops_i),
        .rx_frames_i    (rx_frames_i),
        .rx_bytes_i     (rx_bytes_i),
        .tx_frames_i    (tx_frames_i),
        .tx_bytes_i     (tx_bytes_i),
        .rx_fcs_err_i   (rx_fcs_err_i),
        .link_up_cnt_i     (link_up_cnt_i),
        .link_down_cnt_i   (link_down_cnt_i),
        .block_lock_loss_i (block_lock_loss_i),
        .rx_unmatched_i       (rx_unmatched_i),
        .last_unmatched_ctx_i (last_unmatched_ctx_i),
        .last_unmatched_fid_i (last_unmatched_fid_i),
        .flow_rx_i      (flow_rx_i),
        .flow_lost_i    (flow_lost_i),
        .flow_dup_i     (flow_dup_i),
        .flow_ooo_i     (flow_ooo_i),
        .flow_last_seq_i(flow_last_seq_i),
        .flow_min_lat_i (flow_min_lat_i),
        .flow_max_lat_i (flow_max_lat_i),
        .flow_sum_lat_i (flow_sum_lat_i),
        .flow_samples_i (flow_samples_i),
        .flow_jit_min_i (flow_jit_min_i),
        .flow_jit_max_i (flow_jit_max_i),
        .flow_jit_sum_i (flow_jit_sum_i),
        .flow_tx_i      (flow_tx_i),
        .flow_tx_bytes_i(flow_tx_bytes_i),
        .flow_rx_bytes_i(flow_rx_bytes_i),
        .rd_addr_i      (s_axi_araddr[15:0]),          // WIN_STATS_BASE is 64 KB-aligned
        .rd_data_o      (stats_rdata)
    );

    // (The histogram is now BRAM-backed in the data plane; the read is
    // an addressed pass-through -- see hist_rd_addr_o decode above and
    // the WIN_HIST wait state in the read FSM below.)

    // --- read-side -----------------------------------------------
    // WIN_HIST reads are BRAM-backed: the address is presented to the
    // data plane combinationally (hist_rd_addr_o) and the 64-bit count
    // returns on hist_rd_data_i one cycle later. The FSM accepts the
    // read (arready) but defers rvalid one cycle to capture it. All
    // other reads stay single-cycle.
    reg hist_pend;
    reg hist_half_q;
    reg hist_val_q;
    // Histogram 64-bit live-read protocol: SW reads LOW (+0) then HIGH (+4)
    // per bucket. The LOW read returns [31:0] and latches [63:32] here; the
    // HIGH read returns this shadow (like REG_TIMESTAMP_LOW/HIGH), so a live
    // count that carries across 2^32 between the two dword reads cannot tear.
    reg [31:0] hist_hi_shadow;
    reg punt_pend;
    reg spi_pend;

    always_ff @(posedge s_axi_aclk or negedge s_axi_aresetn) begin
        if (!s_axi_aresetn) begin
            s_axi_arready          <= 1'b0;
            s_axi_rvalid           <= 1'b0;
            s_axi_rdata            <= '0;
            s_axi_rresp            <= 2'b00;
            timestamp_high_latched <= '0;
            gpio_sync_ts_high_latched <= '0;
            hist_pend              <= 1'b0;
            hist_half_q            <= 1'b0;
            hist_val_q             <= 1'b0;
            hist_hi_shadow         <= '0;
            punt_pend              <= 1'b0;
            spi_pend               <= 1'b0;
        end else begin
            if (!s_axi_rvalid && !hist_pend && !punt_pend && !spi_pend && s_axi_arvalid) begin
                s_axi_arready <= 1'b1;
                s_axi_rresp   <= 2'b00;
                if (s_axi_araddr >= WIN_HIST_BASE &&
                    s_axi_araddr < (WIN_HIST_BASE + WIN_SPAN_64K)) begin
                    // BRAM read launched this cycle; capture it next cycle.
                    hist_pend   <= 1'b1;
                    hist_half_q <= h_half;
                    hist_val_q  <= h_valid;
                end else if (punt_sel_rd) begin
                    // Punt window: registered read, capture next cycle.
                    punt_pend   <= 1'b1;
                end else if (spi_sel_rd) begin
                    // SPI window: block-RAM/registered read, capture next cycle.
                    spi_pend    <= 1'b1;
                end else begin
                    s_axi_rvalid <= 1'b1;
                    // Stats is the topmost window (0xC000..0xFFFF), so an
                    // open-ended lower-bound check avoids 16-bit wrap.
                    if (s_axi_araddr >= WIN_STATS_BASE &&
                        s_axi_araddr < (WIN_STATS_BASE + WIN_SPAN_64K)) begin
                        s_axi_rdata <= stats_rdata;
                    end else if (s_axi_araddr >= INJ_BASE &&
                                 s_axi_araddr < (INJ_BASE + INJ_SPAN)) begin
                        s_axi_rdata <= inj_rdata;   // inject window busy status
                        // DMA slow path: the frame leaves through pw_dma_slowpath,
                        // which supplies the TX timestamp.
                        if (INJ_TS_EXT != 0) begin
                            if (s_axi_araddr == INJ_BASE + 16'h0008) s_axi_rdata <= inj_tx_ts_i[31:0];
                            if (s_axi_araddr == INJ_BASE + 16'h000C) s_axi_rdata <= inj_tx_ts_i[63:32];
                        end
                    end else begin
                        case (s_axi_araddr)
                            REG_DEVICE_ID:      s_axi_rdata <= PW_DEVICE_ID;
                            REG_VERSION:        s_axi_rdata <= PW_VERSION;
                            REG_BUILD_ID:       s_axi_rdata <= PW_BUILD_ID;
                            REG_GIT_HASH:       s_axi_rdata <= PW_GIT_HASH;
                            REG_CAPABILITIES:   s_axi_rdata <= CAPABILITIES;
                            REG_NUM_PORTS:      s_axi_rdata <= NUM_PORTS[31:0];
                            REG_NUM_FLOWS:      s_axi_rdata <= NUM_FLOWS[31:0];
                            REG_NUM_LOG_IFS:    s_axi_rdata <= NUM_LOGICAL_IFS[31:0];
                            REG_NUM_CLS:        s_axi_rdata <= NUM_CLASSIFIER[31:0];
                            REG_NUM_HIST_BINS:  s_axi_rdata <= NUM_HIST_BINS[31:0];
                            REG_HASH_GEOM:      s_axi_rdata <= {8'd0, 8'(PW_HASH_FOLD_CRC32),
                                                                8'(HASH_WAYS), 8'($clog2(HASH_DEPTH))};
                            REG_GLOBAL_CONTROL: s_axi_rdata <= global_control_q;
                            // bit0=READY(1), bit3=err_sticky (GSTAT_ERROR, drives
                            // the front-panel LED), bit5=activity. bits1/2/4
                            // (armed/running/degraded) unimplemented -> 0.
                            REG_GLOBAL_STATUS:  s_axi_rdata <=
                                {26'b0, status_activity_i, 1'b0, status_err_i, 3'b001};
                            REG_SYSMON_TEMP:    s_axi_rdata <= {16'h0, sysmon_temp_i};
                            REG_SYSMON_SUPPLY:  s_axi_rdata <= {sysmon_vccaux_i, sysmon_vccint_i};
                            REG_TIMESTAMP_LOW: begin
                                s_axi_rdata            <= timestamp_low;
                                timestamp_high_latched <= timestamp_high;
                            end
                            REG_TIMESTAMP_HIGH: s_axi_rdata <= timestamp_high_latched;
                            REG_GPIO_SYNC_CTRL: s_axi_rdata <= gpio_sync_ctrl_q;
                            REG_GPIO_SYNC_TS_LOW: begin
                                s_axi_rdata               <= gpio_sync_ts_i[31:0];
                                gpio_sync_ts_high_latched <= gpio_sync_ts_i[63:32];
                            end
                            REG_GPIO_SYNC_TS_HIGH: s_axi_rdata <= gpio_sync_ts_high_latched;
                            REG_GPIO_SYNC_SEQ:     s_axi_rdata <= gpio_sync_seq_i;
                            REG_GPIO_SYNC_STATUS:  s_axi_rdata <= {26'h0, gpio_sync_gpio_in_i};
                            REG_SFP_I2C:           s_axi_rdata <= {12'h0, sfp_i2c_in_i, 12'h0, sfp_i2c_drive_low_q};
                            REG_ERROR_STATUS:   s_axi_rdata <= error_status_q;
                            REG_STATS_PORTS:    s_axi_rdata <= 32'(flow_rd_ports_o);
                            default: begin
                                s_axi_rdata <= 32'h0;
                                // Don't SLVERR on the table windows; their
                                // read responses are intentionally 0 today
                                // (host reads come back via the snapshot
                                // windows instead).
                            end
                        endcase
                    end
                end
            end else begin
                s_axi_arready <= 1'b0;
                if (hist_pend) begin
                    // BRAM data valid now; complete the histogram read.
                    // LOW-then-HIGH protocol (see hist_hi_shadow decl): the
                    // lo-dword read latches [63:32] into the shadow, the
                    // hi-dword read returns the shadow -- never the live
                    // [63:32], which may have carried since the lo read.
                    hist_pend    <= 1'b0;
                    s_axi_rvalid <= 1'b1;
                    if (!hist_val_q) begin
                        s_axi_rdata <= 32'h0;
                    end else if (hist_half_q) begin
                        s_axi_rdata <= hist_hi_shadow;
                    end else begin
                        s_axi_rdata    <= hist_rd_data_i[31:0];
                        hist_hi_shadow <= hist_rd_data_i[63:32];
                    end
                end else if (punt_pend) begin
                    // Punt window registered data valid now; complete read.
                    punt_pend    <= 1'b0;
                    s_axi_rvalid <= 1'b1;
                    s_axi_rdata  <= punt_rd_data_i;
                end else if (spi_pend) begin
                    // SPI window registered data valid now; complete read.
                    spi_pend     <= 1'b0;
                    s_axi_rvalid <= 1'b1;
                    s_axi_rdata  <= spi_rdata;
                end
            end
            if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;
        end
    end

endmodule

`default_nettype wire
