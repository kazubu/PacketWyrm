// PacketWyrm shared package: board-agnostic constants used by the
// minimum CSR fabric and the upcoming full data-plane RTL.

`ifndef PW_PKG_SV
`define PW_PKG_SV

package pw_pkg;

    // Vendor / device id reported in BAR0 register 0x0000.
    // The numeric value is symbolic for Phase 1; matched by
    // packetwyrmd's pci discovery. AS02MC04-specific PCIe vendor /
    // device IDs are configured on the PCIe Gen3 IP separately and
    // are programmed via the AS02MC04 board's PCIe wrapper.
    localparam logic [31:0] PW_DEVICE_ID = 32'hA502BEEF;

    // Capabilities bitmap exposed at BAR0 register 0x0010.
    // See docs/design/csr-map.md.
    localparam logic [31:0] PW_CAP_HAS_DMA            = 32'h0000_0001;
    localparam logic [31:0] PW_CAP_HAS_MSIX           = 32'h0000_0002;
    localparam logic [31:0] PW_CAP_HAS_HISTOGRAM      = 32'h0000_0004;
    localparam logic [31:0] PW_CAP_HAS_QINQ_PARSER    = 32'h0000_0008;
    localparam logic [31:0] PW_CAP_HAS_TIMESTAMP_SYNC = 32'h0000_0010;
    localparam logic [31:0] PW_CAP_HAS_MIRROR         = 32'h0000_0020;
    localparam logic [31:0] PW_CAP_HAS_PUNT           = 32'h0000_0040;
    // Flow table uses the template + patch row format (640 B rows).
    localparam logic [31:0] PW_CAP_FLOW_TEMPLATE      = 32'h0000_0080;
    // The hash exact table reports its geometry in PW_REG_HASH_GEOM and folds
    // the key with CRC-32 (a bitstream without this bit XOR-folds and has no
    // geometry register).
    localparam logic [31:0] PW_CAP_HASH_GEOM          = 32'h0000_0100;
    localparam logic [7:0]  PW_HASH_FOLD_CRC32        = 8'd1;
    // BAR0 is 1 MB; the per-flow windows (latency correction, flow table,
    // histogram, stats snapshot, hash table) sit above 64 KB.
    localparam logic [31:0] PW_CAP_WIDE_MAP           = 32'h0000_0200;
    // The flow row's token rate is Q8.24 bytes per cycle (it was Q16.16): one
    // unit is clock / 2^24 bytes per second.
    localparam logic [31:0] PW_CAP_RATE_Q24           = 32'h0000_0400;
    // Every hash table entry carries its own key mask (staged at 0x2F40); the
    // mask at 0x2F00 only selects the bits that pick the bucket.
    localparam logic [31:0] PW_CAP_HASH_EMASK         = 32'h0000_0800;
    // RX classification is per port: a flow-id map / hash table entry names the
    // ports it is valid on, each port has its own hash index mask and seed, and
    // the statistics snapshot can be taken for a subset of the ports.
    localparam logic [31:0] PW_CAP_RX_PER_PORT        = 32'h0000_1000;

    // Phase 1 advertises no optional features. Each phase OR's its
    // contribution into PW_CAPABILITIES via a build-time override.
    localparam logic [31:0] PW_PHASE1_CAPABILITIES = 32'h0000_0000;

    // Phase 3 advertises the features that are implemented on silicon:
    // PCIe-DMA slow path (pw_dma_slowpath, XDMA AXI-Stream), BRAM histogram,
    // QinQ parser, classifier MIRROR_TO_HOST. HAS_DMA replaces the retired
    // CSR-window punt/inject (HAS_PUNT), so software selects the DMA backend.
    // (MSI-X / cross-card timestamp sync are not implemented -> bits clear.)
    localparam logic [31:0] PW_PHASE3_CAPABILITIES =
        PW_CAP_HAS_DMA       | PW_CAP_HAS_HISTOGRAM |
        PW_CAP_HAS_QINQ_PARSER | PW_CAP_HAS_MIRROR |
        PW_CAP_FLOW_TEMPLATE | PW_CAP_HASH_GEOM |
        PW_CAP_WIDE_MAP | PW_CAP_RATE_Q24 |
        PW_CAP_HASH_EMASK | PW_CAP_RX_PER_PORT;       // = 0x0000_1FAD

    // BAR0 register offsets (see docs/design/csr-map.md).
    localparam logic [11:0] PW_REG_DEVICE_ID      = 12'h000;
    localparam logic [11:0] PW_REG_VERSION        = 12'h004;
    localparam logic [11:0] PW_REG_BUILD_ID       = 12'h008;
    localparam logic [11:0] PW_REG_GIT_HASH       = 12'h00c;
    localparam logic [11:0] PW_REG_CAPABILITIES   = 12'h010;
    localparam logic [11:0] PW_REG_NUM_PORTS      = 12'h014;
    localparam logic [11:0] PW_REG_NUM_FLOWS      = 12'h018;
    localparam logic [11:0] PW_REG_NUM_LOG_IFS    = 12'h01c;
    localparam logic [11:0] PW_REG_NUM_CLS        = 12'h020;
    localparam logic [11:0] PW_REG_NUM_HIST_BINS  = 12'h024;
    localparam logic [11:0] PW_REG_HASH_GEOM      = 12'h028;

    localparam logic [11:0] PW_REG_GLOBAL_CONTROL = 12'h100;
    localparam logic [11:0] PW_REG_GLOBAL_STATUS  = 12'h104;
    localparam logic [11:0] PW_REG_TIMESTAMP_LOW  = 12'h108;
    localparam logic [11:0] PW_REG_TIMESTAMP_HIGH = 12'h10c;
    localparam logic [11:0] PW_REG_ERROR_STATUS   = 12'h110;

    // Number of physical ports per AS02MC04 (two SFP+ cages).
    localparam int PW_NUM_LOCAL_PORTS = 2;

endpackage : pw_pkg

`endif
