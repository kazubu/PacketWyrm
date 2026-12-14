# CSR / register map

All control / status registers live in **BAR0** (the DMA build adds BAR1 for the
XDMA control registers). **BAR0 is 1 MB** on a bitstream that advertises
`CAP_WIDE_MAP` (64 KB before): the registers and fixed-size windows stay in the
low 64 KB, the windows sized by the flow count sit above it (see "Per-flow
windows" below). AXI-Lite CSR access below is BAR-mmap. The **slow path
is now the PCIe-DMA engine** `pw_dma_slowpath` (XDMA AXI-Stream; the
`CAP_HAS_DMA` build — see the capabilities section below), HW-validated by the
cRPD control plane across the DUT. The BAR-polled punt-RX / inject-TX windows
documented below are **legacy, for the older non-DMA bitstream only**. Concrete
field bit definitions are owned by the `fpga/as02mc04/` sources and the matching
`libpacketwyrm` headers (those are authoritative; this map is intent).

## Conventions

- All registers are 32-bit. 64-bit counters occupy a `_low` / `_high`
  pair where `_low` must be read first, then `_high`; the FPGA latches
  `_high` when `_low` is read so the pair is snapshot-atomic.
- All multi-byte fields are little-endian.
- Error / status registers are **write-1-to-clear**.
- Reserved fields read as zero and must be written as zero.
- Tables (classifier / flow / stats / histogram) are accessed through
  windowed regions: an address register selects the row, then data
  registers expose the row contents.
- Every table that affects packet processing **must** be updated via a
  double-buffered or commit-bit scheme. Mid-write classifier reads
  never observe a half-updated entry.

## Top-level map

```
0x0000  device_id              R     0x000041C5 / vendor-defined
0x0004  version                R     {major[31:24], minor[23:16], patch[15:0]}
0x0008  build_id               R     opaque build identifier (unix build time)
0x000c  git_hash               R     low 32 bits of git SHA
0x0010  capabilities           R     bitmask, see below
0x0014  num_local_ports        R     usually 2
0x0018  num_local_flows        R     flow table depth
0x001c  num_logical_interfaces R     classifier punt-tag depth
0x0020  num_classifier_entries R
0x0024  num_histogram_bins     R     per-flow latency histogram bins
0x0028  hash_geometry          R     hash exact table (valid when CAP_HASH_GEOM):
                                     [7:0] log2(buckets), [15:8] entries per
                                     bucket, [23:16] fold id (1 = CRC-32)
0x0028  capability_ext         R     reserved for future bits
```

> **build_id / git_hash also readable over JTAG (no PCIe needed).** The build
> stamps `BITSTREAM.CONFIG.USERID = git_hash` and `USR_ACCESS = build_id`, so
> `get_property REGISTER.USERCODE <hw_device>` (= git_hash) and
> `REGISTER.USR_ACCESS <hw_device>` (= build_id) identify the running fabric
> independently of the CSR. Build `synth_impl_phase3.tcl` disables incremental
> synthesis — otherwise it reuses the `pw_csr_full` netlist and the regenerated
> build_id/git_hash never reach the bitstream (the design then reports the
> *previous* build's id even though everything else is current).

```
0x0100  global_control         RW    [0] enable, [1] arm, [2] reset_counters
0x0104  global_status          R     [0] ready, [1] armed, [2] running,
                                     [3] error = err_sticky (drives the
                                     front-panel LED; latches on any lost/
                                     decode/FCS error since stats-clear),
                                     [4] degraded, [5] activity (recent traffic)
0x0108  timestamp_low          R     FPGA timestamp counter, snapshot pair
0x010c  timestamp_high         R
0x0110  error_status           W1C   sticky error bits
0x0114  irq_status             W1C   sticky interrupt sources (future)
0x0118  irq_mask               RW    interrupt mask (future)
0x011c  stats_ports            RW    CAP_RX_PER_PORT: bit p = merge port p's RX
                                     records into the statistics snapshot. All
                                     ones after reset; 0 is taken as all ones.
                                     The host selects one port, triggers a
                                     snapshot and reads a flow's share on it.
0x0124  sysmon_temp            R     on-chip SYSMONE4 die-temperature ADC code
                                     ([15:4]); PWFPGA_SYSMON_TEMP_C() -> °C
0x0128  sysmon_supply          R     [15:0] VCCINT code, [31:16] VCCAUX code;
                                     PWFPGA_SYSMON_SUPPLY_V() -> volts

0x0200..0x03ff  reserved  (was an unimplemented per-port control placeholder;
                           per-port status/stats live in the stats snapshot window)

0x0120  reboot                 W     write 0x52424F54 ("RBOT") -> ICAP IPROG
                                     (reload bitstream from flash; PCIe drops)

0x0130  gpio_sync_ctrl         RW    J5 cross-card time-sync (pw_gpio_sync):
                                     [0] enable, [1] master (drive pulse),
                                     [2] repeat (re-drive sync-in to sync-out),
                                     [6:4] sync-in pin (0..5), [10:8] sync-out pin,
                                     [19:16] period_log2 (master pulse every 2^N
                                     dp_clk cycles; N<5 is clamped to 5, i.e. a
                                     minimum period of 32 cycles so the 16-cycle
                                     pulse always has a low gap)
0x0134  gpio_sync_ts_low       R     card-local counter latched at the last sync
0x0138  gpio_sync_ts_high      R       edge (snapshot pair; read LOW then HIGH)
0x013c  gpio_sync_seq          R     edge sequence (matches across cards -- SW
                                     pairs equal seq to get the inter-card offset)
0x0140  gpio_sync_status       R     [5:0] raw synchronised pad inputs (debug)
0x0150  sfp_i2c                RW    Per-SFP I2C management (SW bit-bang,
                                     open-drain). Write [3:0] = drive-low per
                                     line (1=pull low, 0=release -> pull-up=1):
                                     [0]SFP0 SCL [1]SFP0 SDA [2]SFP1 SCL
                                     [3]SFP1 SDA. Read [3:0]=drive reg,
                                     [19:16]=synchronised pad-in (same order).
                                     Bit-bang I2C to read the module EEPROM:
                                     0xA0 base ID @ i2c 0x50, 0xA2 DOM @ 0x51.
                                     (A passive DAC answers 0xA0 but has no DOM.)
0x1_0000 lat_correction[slot]  RW    PER-FLOW cross-card latency correction
 +slot*8                              window: slot i (= RX checker
 (LO) /+4 (HI)                        local_flow_id) at 0x1_0000 + i*8, signed
                                     64-bit (LO [31:0] / HI [63:32]). Write LO
                                     **then** HI per slot: LO stages a shadow, HI
                                     commits {HI,shadow} as one atomic 64-bit
                                     write to that slot's data-plane table entry
                                     (no torn transient). The RX checker computes
                                     lat = (rx_wire_ts + corr[slot]) - tx_ts PER
                                     FLOW, so a single RX card can mix same-card
                                     slots (corr 0) with cross-card slots from
                                     different TX cards (each its own inter-card
                                     offset). The daemon servo writes cross-card
                                     slots (~ -S period); same-card slots stay 0,
                                     identical to the uncorrected path. The
                                     free-running counter is never disciplined
                                     (Gray-CDC safe); only this term is. (Replaced
                                     the Stage-1 single global 0x0144/0x0148.)
                                     Window spans 0x1_0000 .. +NUM_FLOWS*8
                                     (was 0x0180 before CAP_WIDE_MAP).

J5 header pin map (the 6 GPIO; bidirectional, one bitstream is master/slave/
repeater by config). sync-in/out pin index is SW-selected (ctrl [6:4]/[10:8]);
the in=0/out=1 split is a wiring convention, not fixed in HW:

  signal    FPGA LOC   J5 pins    suggested use
  gpio[0]   A14        J5.3,4     sync-IN   (listen for upstream pulse)
  gpio[1]   E12        J5.5,6     sync-OUT  (drive pulse to next card)
  gpio[2]   E13        J5.7,8     spare
  gpio[3]   F10        J5.9,10    spare
  gpio[4]   C9         J5.11,12   spare
  gpio[5]   D9         J5.13,14   spare

2-card wiring: card A gpio[1] (out) -> card B gpio[0] (in) + common ground.
Each "J5.a,b" is a pin pair; confirm signal-vs-ground against the board J5
silkscreen before wiring. (Authoritative pin LOCs: fpga/as02mc04/xdc/gpio_phase3.xdc.)

0x0800..0x0cff  spi_flash_window       in-system SPI flash master (live
                                       config-flash erase/program/read):
  0x0800  spi_ctrl   W:[0]go [1]cs_hold  R:[0]busy
  0x0804  spi_len    bytes to shift this transfer
  0x0900  spi_txbuf  512 B TX buffer
  0x0b00  spi_rxbuf  512 B RX buffer

# Slow-path TX inject window (host -> FPGA; pw_inject_tx_window)
0x0d00..0x0fff  inject_tx_window
  0x0d00  inject_ctrl  W:[0]go      R:[0]busy
  0x0d04  inject_info  W:[13:0]byte_len [19:16]egress_port
  0x0d08  inject_tx_ts_lo R: egress wire timestamp [31:0] (counter latched at the
  0x0d0c  inject_tx_ts_hi R: injected frame's first egress beat -- servo TX time)
                           With the DMA slow path the frame is injected over
                           XDMA H2C, not through this window; these two
                           registers then report the latch in pw_dma_slowpath
                           (first payload beat accepted by the TX arbiter).
  0x0d40  inject_data  W: frame word i at +i*4 (little-endian; up to 512 B)

# Punt / slow-path RX window (FPGA -> host, BAR-polled; pw_punt_rx_window)
0x1000..0x1fff  punt_rx_window
  0x1000  punt_status  R:[0]frame_valid [1]overflow
  0x1004  punt_info    R:[13:0]byte_len [19:16]ingress_port
  0x1008  punt_lif     R: logical_if_id of the punted frame
  0x100c  punt_pop     W:1 -> release the current frame
  0x1010  punt_rx_ts_lo R: RX wire timestamp [31:0] (counter sampled in the MAC RX
  0x1014  punt_rx_ts_hi R: clock at the frame's SOF = true wire arrival, carried
                           through the RX FIFO; servo-facing PTP RX event time.
                           Same stamp the RX checker uses for wire-to-wire latency.)
                           With the DMA slow path this window is retired (reads
                           0); the same stamp travels as an 8-byte trailer after
                           each punted frame on XDMA C2H (dma-slow-path.md §9).
  0x1020  punt_data    R: frame word i at +i*4 (little-endian; up to 2 KB)

# Fixed-size windows and the commit / trigger registers (low 64 KB).
0x0400..0x07ff  flowid_map_window         (TEST_RX flow-id -> checker slot;
                                           entry[flow_id] at +flow_id*4,
                                           data {[31]valid,[27:24]ports,
                                           [15:0]local_flow_id}; ports = the
                                           ports whose map takes the entry, 0 =
                                           all (CAP_RX_PER_PORT))
# Unified field+UDF classifier (pw_field_classifier; legacy classifier retired).
# 16 B/entry, last sub-word commits. care bit i = field comparator i; UDF
# comparator j = bit NCMP+j. rule word0 = {[13:0]care,[16:14]action,
# [20:17]egress,[28:21]prio,[31]enable}.
0x2000..0x20ff  fc_cmp_window     NCMP(12) field comparators: src@+0, mask@+4,
                                  value@+8 (commit). src = enum pwfpga_fc_src.
0x2100..0x21ff  fc_udf_window     NUDF(2) UDF comparators: offset@+0 (inner-frame
                                  relative), mask@+4, value@+8 (commit).
0x2200..0x25ff  fc_rule_window    NRULE(32) rules: word0@+0, lfid@+4, lif@+8 (commit)
# Hash exact table (pw_hash_classifier), one per port: header-keyed high-count
# TEST_RX. Bucket = multiply-shift hash of an 11-word key {l3_dst,l3_src,l4_dst,
# l4_src,vlan,ethertype,proto} under the port's INDEX mask; an entry hits when
# (frame key ^ stored key) & the ENTRY's own mask == 0 (CAP_HASH_EMASK). The
# index mask must be a subset of every entry mask on the port -- SW sets it to
# their AND. The key is folded to
# 32 bits with CRC-32 (zlib crc32 over the words as little-endian bytes), then
# bucket = (fold * (seed|1)) >> (32 - log2 buckets). SW finds a seed that puts at
# most HASH_WAYS keys in a bucket and writes each entry's slot. The geometry
# (buckets, entries per bucket, fold) is readable at 0x0028; SW refuses to
# program entries into a bitstream that reports another one.
0x2c00..0x2cff  hash_port         RW    CAP_RX_PER_PORT: 64 B per port; index
                                        mask word w @+w*4 (w=0..10), seed @+0x2C
0x2f00..0x2f2b  hash_key_mask     RW    11 words: index mask of EVERY port
                                        (word w @+w*4); also the mask of an
                                        entry committed without its own
0x2f40..0x2f6b  hash_entry_mask   W     CAP_HASH_EMASK: 11 words, the mask of
                                        the NEXT entry committed (used once)
0x2ffc          hash_seed         RW    hash multiplier seed of EVERY port
                                        (odd-forced in HW)
0x9ffc          flow_commit       W     write 1: commit the staged flow table
0xfff4          dp_reset          W     write 1: data-plane soft reset
0xfff8          stats_clear       W     write 1: clear RX checker counters
0xfffc          stats_snapshot    W     write 1: latch the statistics snapshot

# Per-flow windows (above 64 KB; CAP_WIDE_MAP). Each has its own 64 KB-aligned
# base and room for several hundred flows, so the flow count is not bounded by
# the register map. The row / slot count a bitstream actually implements is
# num_local_flows (0x0018) and the hash geometry (0x0028).
0x1_0000..          lat_correction        8 B/flow (see above)
0x2_0000..0x5_ffff  flow_table_window     640 B/row, up to 409 rows
0x6_0000..0x6_ffff  histogram_window      128 B/flow = 16 bins; live read
0x7_0000..0x7_ffff  stats_snapshot_window ports @+0 (128 B each), flows
                                          @+0x100 (128 B each)
0x8_0000..0x9_ffff  hash_table            64 B/slot, up to 2048 slots: key word
                                          w @+w*4 (w=0..10), control
                                          {[31]valid,[27:24]ports,[lfw-1:0]lfid}
                                          @+0x2C (commit; ports = the ports
                                          whose table takes the entry, 0 = all).
                                          slot = bucket * HASH_WAYS +
                                          way; today HASH_DEPTH(512) buckets x
                                          HASH_WAYS(2).
```

The low-map addresses these windows used before `CAP_WIDE_MAP` (latency
correction 0x0180, hash table 0x3000, flow table 0x5000, histogram 0xA000,
stats snapshot 0xC000) are retired: writes there are ignored and reads return
0. The commit / trigger / clear / reset registers did not move. Host software
that addresses the wide map refuses to program a bitstream without the bit.

The earlier compact map (classifier 0x1000 / flow 0x2000 / stats 0x3000
/ histogram 0x4000, 4 KB each) was replaced by a 64 KB map when the design
scaled past 8 flows, and that one by the 1 MB map above to scale past 32. The histogram is BRAM-backed and read
live (no snapshot latch); its stride dropped 512 B -> 128 B (16 bins).
Each 64-bit bucket must be read LOW dword then HIGH dword: the +0 read
latches bits [63:32] into a shadow that the +4 read returns, so a count
carrying across 2^32 between the two reads cannot tear (same protocol
as `timestamp_low/high`). Reading the window in ascending word order
(as `bar_flow_hist_read` does) satisfies this naturally.
The former SLOW_RX/TX placeholders (0x8000 / 0x9000) were reclaimed.

`capabilities` bits:

| Bit | Name                  | Meaning                                  |
|----:|-----------------------|------------------------------------------|
|   0 | CAP_HAS_DMA           | PCIe-DMA slow path (`pw_dma_slowpath`)    |
|   1 | CAP_HAS_MSIX          | MSI-X interrupts implemented             |
|   2 | CAP_HAS_HISTOGRAM     | per-flow latency histograms implemented  |
|   3 | CAP_HAS_QINQ_PARSER   | QinQ parser implemented                  |
|   4 | CAP_HAS_TIMESTAMP_SYNC| cross-card timestamp sync available      |
|   5 | CAP_HAS_MIRROR        | classifier `MIRROR_TO_HOST` implemented  |
|   6 | CAP_HAS_PUNT          | (retired) CSR-window punt RX + TX-inject |
|   7 | CAP_FLOW_TEMPLATE     | flow window uses the template + patch row format |
|   8 | CAP_HASH_GEOM         | hash table folds with CRC-32 and reports its geometry at 0x0028 |
|   9 | CAP_WIDE_MAP          | BAR0 is 1 MB; per-flow windows sit above 64 KB |
|  10 | CAP_RATE_Q24          | flow row token rate is Q8.24 bytes/cycle (was Q16.16) |
|  11 | CAP_HASH_EMASK        | every hash entry carries its own key mask (staged at 0x2f40) |
|  12 | CAP_RX_PER_PORT       | map / hash entries name their ports; per-port hash mask + seed (0x2c00); statistics port select (0x011c) |

> **Note:** the Phase 3 board top advertises `PW_PHASE3_CAPABILITIES`
> = `0x0000_1FAD` (DMA | HISTOGRAM | QINQ_PARSER | MIRROR | FLOW_TEMPLATE | HASH_GEOM | WIDE_MAP | RATE_Q24 | HASH_EMASK | RX_PER_PORT). `CAP_HAS_DMA`
> replaces the retired `CAP_HAS_PUNT`: the slow path is now the PCIe-DMA
> engine `pw_dma_slowpath` (XDMA AXI-Stream), not the CSR-window punt/inject
> pair. MSI-X / cross-card timestamp sync stay clear. Software selects the
> DMA backend when `CAP_HAS_DMA` is set (see `docs/design/dma-slow-path.md`).

## Port stats block (per port)

Each block is `0xF8` bytes; counters are 64-bit pairs.

```
+0x00 rx_frames_low / +0x04 rx_frames_high
+0x08 rx_bytes_low  / +0x0c rx_bytes_high
+0x10 rx_fcs_error_low / +0x14 _high
+0x18 rx_bad_frame_low / +0x1c _high   ; = real drops only (SAF overflow)
+0x20 rx_oversize_low  / +0x24 _high
+0x28 rx_undersize_low / +0x2c _high
+0x30 tx_frames_low / +0x34 _high
+0x38 tx_bytes_low  / +0x3c _high
+0x40 link_up_count        (u32)
+0x44 link_down_count      (u32)
+0x48 block_lock_loss      (u32)
+0x4c rx_unmatched         (u32)   ; classifier no-match count (NOT a drop)
+0x50 last_unmatched_ctx   (u32)   ; last unmatched frame context (packed)
+0x54 last_unmatched_flowid(u32)   ; last unmatched frame's test_flow_id
+0x58 reserved
+0x5c reserved
```
`rx_bad_frame` (+0x18) = **real drops only** (SAF forward-buffer overflow). A
classifier no-match is NOT a drop — the frame was received (counted in
`rx_frames`) but matched no rule; it is counted separately in `rx_unmatched`
(+0x4c) and does not light the error LED. `last_unmatched_ctx`
(`{l3_proto[31:24], ethertype[23:8], is_arp[7], action[6:4], hit[3],
is_ipv6[2], is_ipv4[1], is_test[0]}`) + `last_unmatched_flowid` let software
attribute a rare miss to the offending frame's identity.

Reading the `_low` of a counter latches its `_high` into a shadow
register so the next read of `_high` returns the matched value.

## Classifier table window

A double-buffered row table. Each row is a packed
`struct pwfpga_classifier_entry` (see
`sw/libpacketwyrm/include/packetwyrm/csr.h`) at:

```
PWFPGA_WIN_CLASSIFIER + row_index * PWFPGA_CLASSIFIER_STRIDE  (128 bytes)
```

A write-1-to-commit register lives at the last dword of the
window:

```
PWFPGA_REG_CLASSIFIER_COMMIT = PWFPGA_WIN_CLASSIFIER + 0x3FFC
```

The shadow table holds the staged entry; writing 1 to
`CLASSIFIER_COMMIT` atomically swaps the staged entry into the
live row. Mid-update classifier lookups always see either the
previous or the new entry, never a torn one.

Each row carries a 16-bit `flags` field. Currently defined:

| Bit | Name                    | Meaning                          |
|----:|-------------------------|----------------------------------|
|   0 | `PWFPGA_CLS_FLAG_ENABLE`| row is live; the RTL ignores any row with this bit clear |

The host must set `PWFPGA_CLS_FLAG_ENABLE` for every active row.
Clearing the bit on a re-commit takes the row out of the lookup
without disturbing any other entry.

For a `FORWARD_PORT` action, `egress_local_port` (byte 92 of the row,
just past `flags`) selects the egress port the matched frame is
store-and-forwarded to. The data plane already routed by the
classifier result's `egress_port`; this byte is what carries the
host's choice into it (earlier bitstreams hardwired it to 0). Ignored
for non-FORWARD actions.

The inner **IPv6 dst-address** match lives in the row tail: `ipv6_dst`
(bytes 96..111) + `ipv6_dst_mask` (bytes 112..127), network byte order.
The 40-byte `pwfpga_match_key` has no room for a 128-bit address, so this
sits outside the key/mask sub-structs (the entry was 96 B of the 128 B
stride). `pw_classifier_window` OR-reduces the mask to the single
`match_ipv6_dst` enable bit; the compare is exact (`==`), not bitwise.

The RTL side of the window is implemented by
`rtl/shared/pw_csr_window.sv` (generic shadow + commit) and
`rtl/phase3/pw_classifier_window.sv` (wire-format ↔
`pw_classifier_table_t` adapter). See
`sim/csr_window_tb/tb_csr_window.sv` for the end-to-end test that
drives AXI-Lite writes into the window and verifies the data
plane classifies according to the committed table.

## Flow table window

The flow window carries **template + patch rows**: the host compiles each flow
into a finished header image plus a short list of per-frame patches, and the
generator only streams that image and overlays the patches. The FPGA no longer
knows any protocol layout; `sw/libpacketwyrm/src/flow_template.c`
(`pwfpga_flow_row_build`) is the single place that does, and `flow preview` is
built on the same builder, so there is one implementation.

A bitstream that speaks this format sets `CAP_FLOW_TEMPLATE` (bit 7). The two
formats are **not** wire compatible; `pw_program_card()` refuses to program TX
flows into a card that does not advertise the bit (and an older daemon's rows are
inert on a new bitstream: the row magic below is absent).

Each row is `struct pwfpga_flow_row` -- 160 little-endian 32-bit words -- at:

```
PWFPGA_WIN_FLOW_TABLE (0x2_0000) + row_index * PWFPGA_FLOW_STRIDE  (640 bytes)
```

The window has room for `PWFPGA_FLOW_TABLE_ROWS` = 409 rows (0x2_0000..0x5_FFFF);
the bitstream implements `num_local_flows` of them (128 today). 152 words of
each row are used. `csr.h` is authoritative for the layout; `pw_axis_pkg.sv`
(`pw_flow_desc_unpack` / `pw_flow_sched_unpack`) is the RTL mirror, and
`sim/wire_vectors_tb` fails if the two drift.

**Descriptor (words 0..31)**

| Word | Field | Contents |
|-----:|-------|----------|
| 0 | CTRL | `[0]` valid, `[7:4]` egress port, `[9:8]` frame template (0 TEST / 1 L4RAW / 2 L3RAW / 3 L2RAW), `[27:16]` `ovh` = header bytes ahead of the L4 payload |
| 1 | TOKENS | token-bucket refill per tick, Q16.16 |
| 2 | BUCKET | `[15:0]` burst bytes (bucket cap), `[31:16]` cost = clamped minimum frame bytes |
| 3 | LEN | `[15:0]` frame_len_min, `[31:16]` frame_len_max (both already clamped to the template's minimum legal frame) |
| 4 | STEP | `[15:0]` frame_len_step, `[31:16]` L4 checksum base |
| 5 | LENBASE01 | length-field bases 0 and 1 (`field = base + payload_len`) |
| 6 | LENBASE2 | length-field base 2 |
| 7 | CSUMBASE | IPv4 header-checksum bases 0 (outer / plain) and 1 (inner, modifier-dependent) |
| 8 | PMASK | L4 port modifier masks for the checksum (`[15:0]` src, `[31:16]` dst) |
| 9 | FLAGS | `[7:0]` per-lane "random" select, `[23:8]` per-lane increment offset (2 bits each), `[25:24]` per-port "random", `[27:26]` L4-length multiplier (pseudo-header + header length count), `[28]` add seq[63:0] and `[29]` add seq[31:0] to the L4 checksum (test header / TCP sequence number) |
| 15 | MAGIC | `0x50575431` ("PWT1") |
| 16..23 | LANEMASK | 8 address lanes x 32-bit modifier mask (L4 checksum contribution) |
| 24..31 | LANEK | 8 address lanes x 32-bit salt XORed into the random value |

Words 10..14 are reserved (zero).

**Template (words 32..151): 24 beats x 5 words**

Each 64-bit AXI-Stream beat of the first 192 bytes of the frame has
`{T[31:0], T[63:32], M[31:0], M[63:32], SEL}`: `T` is the finished template data
(byte 0 of the beat in bits 7:0), `M` a bit mask, and `SEL` four 5-bit patch
source selectors, one per 16-bit lane (`SEL[5k +: 5]` for lane k, i.e. beat bytes
2k and 2k+1). The generator emits

```
tdata = T ^ (M & D)        D[16k +: 16] = byte-swapped source selected for lane k
```

so a patch can touch any subset of bits of any 16-bit-aligned field in the first
192 bytes, at no cost in variable-offset muxing: the offset is the template BRAM
address. Beats past the template (the payload) are zero. Patch sources:

| Code | Source |
|-----:|--------|
| 0 | none (static template bytes) |
| 1..4 | `seq[15:0]` .. `seq[63:48]` (increment modifiers, test header, TCP seq) |
| 5..7 | `(seq[31:0] + n<<28)[31:16]`, n = 1..3 (per-lane-salted IPv6 increment) |
| 8, 9 | `xorshift32(seq[31:0])` low / high half (random modifiers) |
| 10 | `xorshift32(seq[63:32])[15:0]` (random upper MAC bits) |
| 11 | `xorshift32(seq[31:0])[18:3]` (random L4 dst port, decorrelated from src) |
| 12..15 | launch timestamp, 16 bits each |
| 16..18 | `len_base[n] + payload_len` (IP total/payload length, UDP length) |
| 19, 20 | IPv4 header checksum: `~fold(csum_base[n] + payload_len [+ modified address])` |
| 21 | partial L4 checksum (TCP, UDP over IPv6; finished by `pw_ts_insert`) |

Per-lane salts that the old generator XORed into a random value are folded into
`T` by the host (XOR distributes over the mask), which is why one random source
serves every IPv6 lane.

Commit register at:

```
PWFPGA_REG_FLOW_COMMIT = 0x9FFC   (absolute; below the flow window)
```

The staging is a block RAM (one 32-bit word per CSR write). On commit a
**word-serial walk** reads it one word per cycle and routes descriptor words to
the per-slot scheduling registers / descriptor RAM and template beats to the
per-egress-port template RAM -- `DEPTH*160` cycles, ≈ 33 µs for 32 rows at
156.25 MHz.

A row is taken as live only if its `valid` bit is set, its magic matches **and
every used word of it was written, in ascending order, since the last reset**
(the host always writes a row whole). Anything else -- a never-written row, a
row left over in block RAM from before a logic reset, a partially rewritten row,
a row in the old format -- commits as inert (`valid = 0`). This replaces the
former per-word "substitute zero" guard.

**The host must NOT write flow rows until the walk completes** (the staging is both
the write target and the walk source, so a mid-walk write tears the in-flight
commit). The software library enforces this: `bar_flow_commit()` blocks ~200 µs
after writing the commit register. Configs are committed before a run, so this is
benign.

## Stats snapshot window

```
PWFPGA_REG_STATS_SNAPSHOT_TRIGGER  = PWFPGA_WIN_STATS_SNAPSHOT + 0x3FFC
   W     write 1 to copy live counters into the shadow region
PWFPGA_REG_STATS_CLEAR             = PWFPGA_WIN_STATS_SNAPSHOT + 0x3FF8
   W     write 1 to soft-clear all RX checker counters (re-baseline; `test arm`)
PWFPGA_REG_DP_RESET                = PWFPGA_WIN_STATS_SNAPSHOT + 0x3FF4
   W     write 1 to soft-reset the wedge-prone datapath (gen / SAF / arbiters).
         Also flushes the per-port MAC-TX CDC FIFO (both clock sides) +
         pw_ts_insert: the pulse is stretched in dp_clk and CDC'd into each
         MAC tx_clk, discarding a frame stuck in the egress FIFO (MAC-TX clock
         domain, outside the dp_clk reset) so TX recovers WITHOUT a bitstream
         reload. Re-initialises TX-CDC state while the TX clock runs; does NOT
         cover the MAC/PCS/GT, the RX CDC, or a stopped TX clock. RX untouched.

per-port block (read-only after snapshot):
   PWFPGA_WIN_STATS_SNAPSHOT + N * PWFPGA_PORT_STATS_STRIDE  (128 B)
   N = 0..PW_PORTS_PER_CARD-1
   layout = `struct pw_port_stats`

per-flow block (read-only after snapshot):
   PWFPGA_WIN_STATS_SNAPSHOT + PWFPGA_FLOW_STATS_BASE
                              + N * PWFPGA_FLOW_STATS_STRIDE
   N = local_flow_id (0..num_local_flows-1)
   layout = `struct pw_flow_stats`
```

`STATS_SNAPSHOT_TRIGGER` causes the FPGA to copy all live per-flow
counters into the shadow region in a single cycle. Host reads the
shadow region, not the live counters. This makes
`pktwyrm stats --watch` consistent across many flows.

## Histogram window

```
PWFPGA_WIN_HISTOGRAM + N * PWFPGA_FLOW_HIST_STRIDE  (128 B = 16 bins)
   N = local_flow_id

Bin layout: power-of-two buckets keyed off log2(latency); the build
ships 16 bins (stride 128 B). Buckets are u64. The histogram is
BRAM-backed (`rtl/phase3/pw_lat_histogram.sv`, fed by per-port checker
events) and read LIVE through this window -- there is no snapshot latch
for the histogram (unlike the stats window). The egress timestamp
(`pw_ts_insert`) means these latencies reflect the DUT, not the tester.
```

Concrete strides and offsets are defined as preprocessor macros
in `sw/libpacketwyrm/include/packetwyrm/csr.h` and used by the
host BAR backend.

## Punt / slow-path RX window (implemented, BAR-polled)

`pw_punt_rx_window` (0x1000) delivers classifier `PUNT_TO_HOST` /
`MIRROR_TO_HOST` frames to the host without DMA. The data plane's punt
arbiter feeds it (the SAF carries each frame's `logical_if_id` + ingress
port through to the window). One frame is buffered at a time (up to
2 KB); while a frame waits, the window backpressures the punt AXIS so the
SAF holds the next one (head-of-line — fine for occasional control
traffic). The host polls:

1. read `punt_status`; if `frame_valid` (bit 0) is clear, no frame.
2. read `punt_info` for `byte_len` + `ingress_port`, and `punt_lif` for
   the `logical_if_id`.
3. read `ceil(byte_len/4)` words from `punt_data` (little-endian).
4. write 1 to `punt_pop` to release the slot.

`bar_slow_path_rx` in `backend_bar.c` implements exactly this; the daemon
`host_plane` calls it and routes each frame to the TAP for its
`logical_if_id`. The `overflow` bit (status bit 1) latches if a frame
larger than the buffer was dropped. Host -> FPGA injection
(`slow_path_tx`) is implemented too -- see the inject window below.

## Slow-path TX inject window (implemented, BAR-driven)

`pw_inject_tx_window` (0x0D00) is the host -> FPGA complement of the punt
window. The host composes a frame in `inject_data` (little-endian 32-bit
words, in order), sets `inject_info` (`byte_len` + `egress_port`), then
writes `inject_ctrl.go`; the window emits the frame as a 64-bit AXIS
master into that egress port's TX arbiter, at priority between forwarded
frames and the test generator. One frame in flight (`busy` gates `go`);
512 B max (slow-path control traffic). `bar_slow_path_tx` implements the
sequence (write words -> INFO -> GO -> poll busy). Verified on HW by
`pw_phase3_inject`: a frame injected out egress 0 loops over the DAC to
RX1, is PUNTed back, and read by `slow_path_rx` byte-identical.

## Slow-path DMA rings (future design — NOT implemented)

> The slow path in the shipping design is the BAR-polled punt-RX / inject-TX
> windows documented above. The DMA ring below is a forward-looking sketch for
> when slow-path throughput outgrows BAR polling; no RTL or driver implements it.

```
slow_rx_base_low/high  RW   descriptor ring physical base
slow_rx_size           RW   number of descriptors (power of two)
slow_rx_head           R    HW write index
slow_rx_tail           RW   SW read index
slow_rx_irq_coalesce   RW   coalesce window
slow_rx_enable         RW

slow_tx_base_low/high  RW
slow_tx_size           RW
slow_tx_head           RW   SW write index
slow_tx_tail           R    HW read index
slow_tx_enable         RW
```

Descriptor layout (`struct pwfpga_dma_desc`) and completion layout
(`struct pwfpga_dma_cpl`) are defined in
`sw/libpacketwyrm/include/packetwyrm/csr.h`.

Phase 1 may implement RX punt by polling a BAR-mapped circular buffer
without scatter-gather DMA. Phase 2 introduces real DMA descriptors.

## Snapshot atomicity rules

Three independent atomicity mechanisms exist:

1. **64-bit counter pairs** &mdash; `_low` read latches `_high`.
2. **Per-flow stats snapshot** &mdash; `stats_snapshot_trigger` copies all
   per-flow counters into a shadow region atomically.
3. **Table updates** &mdash; double buffer + `commit` register for
   classifier and flow tables; mid-update lookups never see torn rows.

All three are mandatory; counters that violate them give wrong numbers
under load and the bug is invisible from software.
