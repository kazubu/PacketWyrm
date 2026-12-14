# FPGA RTL module breakdown (AS02MC04)

The AS02MC04 carries a Kintex UltraScale+ KU3P, two SFP+ cages, and a
PCIe endpoint. RTL only deals with **one card at a time**; no global ID
ever crosses the PCIe boundary.

## As-built hierarchy (Phase 3, on silicon)

This is what actually builds and runs today. The original sketch below
(`## Top-level module hierarchy`) is kept for design intent, but the
streaming Phase 3 plane diverged from it (no wide frame bus, no serdes).

```
pwfpga_top_phase3_board           per-board top (fpga/as02mc04/src/)
+-- pcie (XDMA) + axi_clk_conv    BAR -> AXI-Lite, 250 -> 156.25 MHz
+-- pw_sfp_10g + pw_mac_axis_cdc  dual 10GBASE-R (Taxi MAC/GTY) <-> dp_clk
|                                (RX FIFO user widened to 65b: {rx_wire_ts,err})
+-- pw_ts_gray_cdc (x2 dir) + pw_ts_insert       egress + RX-ingress HW timestamping
+-- ICAPE3     <- pw_icap_reboot                 in-band IPROG reload
+-- SYSMONE4   <- pw_sysmon (DRP reader)         on-chip die temp + VCCINT/VCCAUX
|                                                -> REG_SYSMON_TEMP/SUPPLY
+-- pwfpga_top_phase3            board-agnostic core
    +-- pw_csr_full              AXI-Lite slave: identity + windows +
    |   +-- pw_stats_snapshot   (flow + field-classifier tables moved to the
    |   |                            data plane; csr_full decodes their write
    |   |                            strobes -- flow window + fc cmp/udf/rule)
    |   +-- pw_spi_flash         CSR SPI master (live config-flash access)
    |   +-- DP_RESET / REBOOT / STATS_CLEAR / SNAPSHOT triggers
    +-- pw_dma_slowpath          PCIe-DMA slow path (XDMA AXI-Stream): bridges the
    |                            256b@axi_clk H2C/C2H streams to the 64b@dp_clk
    |                            inject/punt AXIS (async CDC + width conv via taxi
    |                            async-FIFO adapter + 8-byte in-band metadata
    |                            header). H2C -> inject (egress from header); punt
    |                            (m_axis_punt, tuser lif/ingress/rx_ts) -> C2H,
    |                            rx_ts as an 8-byte trailer after the frame.
    |                            Latches the inject TX timestamp (first payload
    |                            beat accepted), read at CSR inject_tx_ts.
    |                            Replaces the retired CSR-window punt/inject pair,
    |                            lifting the 512B/2048B frame ceiling to jumbo.
    |                            Inject frames with an out-of-range egress id
    |                            (>= PORT_COUNT) are swallowed (no arbiter would
    |                            drain them -> would wedge H2C). dp side resets
    |                            on ~rst_n | dp_soft_rst (taxi FIFO syncs a one-
    |                            side reset into the other domain -> clean flush).
    |   (pw_punt_rx_window        RETIRED -- punt now leaves via pw_dma_slowpath C2H;
    |    pw_inject_tx_window       the inject window stays instantiated in csr_full
    |                             but is decommissioned: outputs open, ready held 0)
    +-- pw_data_plane_axis       64-bit AXIS streaming data plane
        +-- pw_flow_table_bram   BRAM flow table (commit walk; per-port descriptor
        |                        + template read ports, scheduling FF array)
        +-- per ingress port: pw_parser_axis -> pw_field_classifier (field+UDF
        |                      comparators + rules; punt/forward/few-rule) +
        |                      pw_hash_classifier (header-keyed high-count TEST_RX)
        |                      + pw_flowid_map (structured TEST_RX flow_id ->
        |                      checker slot) -> pw_frame_saf
        |                      (effective result: map > hash > field classifier)
        +-- per ingress port: pw_test_rx_checker (loss/dup/ooo/min/max/sum +
        |                      RFC-3393 IPDV jitter min/max/sum; latency =
        |                      rx_wire_ts - tx_wire_ts, i.e. wire-to-wire, free of
        |                      the post-FIFO + parser + classifier pipeline delay)
        +-- link health: per-port 2-FF sync + edge count of MAC link_up /
        |                block_lock; FCS errors from RX tuser-on-tlast
        +-- pw_lat_histogram     shared BRAM latency histogram
        +-- per egress port:  pw_flow_gen_multi (N-slot token-bucket gen;
        |                      template + patch frame emit)
        +-- egress / punt arbiters
```

Module notes: `pw_parser_axis` is pipelined (3-stage: L2+decap-descent / inner L3-L4 / test extract) and
auto-decapsulates recognized tunnels (outer IP proto 4/41/47/97 →
IPIP/GRE/EtherIP), re-basing the L3/L4 parse onto the inner frame so the
classifier keys on the inner test flow (header capture is 176 B — deep enough for
the deepest TCP test header: VLAN 4 + outer v6 40 + EtherIP 2 + inner eth 14 +
inner v6 40 + TCP 20 + 32 test = 166 B). The tunnel-descent selector reads
(GRE protocol-type, EtherIP inner-ethertype) are **length-guarded** (only taken
when `flen >= l3_off + outer_hlen + enc_hlen`) — `hdr[]` is not cleared between
frames, so an unguarded read on a truncated encap frame would pick up a previous
frame's residual bytes. A **flagged GRE** (any of C/K/S set, or version != 0 —
optional fields the fixed 4-byte descent doesn't parse) is treated as **non-encap**
and classified on the outer header only. A failed guard likewise falls back to
non-encap.
**Header capture is written by beat number.** A frame's beats are all full
except possibly the last, so beat n carries frame bytes 8n..8n+7 and header
byte b is written from lane b%8 during beat b/8 (a saturating beat counter; one
data source and a write enable per byte). The previous form,
`hdr[byte_off + k] <= s_tdata[k*8 +: 8]` with a free-running 16-bit byte offset,
synthesized an 8:1 data mux plus offset compare per captured bit: an
out-of-context synthesis of the parser (Vivado v2025.2, xcku3p, post-synthesis
LUT cells, total 21,908) attributed **11,176 cells to the capture**, 583 to
stage A, 6,591 to stage A2 (inner L3/L4 fields read at the variable inner
offset) and 3,557 to stage B (test header at the payload offset); the three
header copies (`hdrA` / `hdrA2` / `window_o`, 1,408 FF each) use no LUTs. The
beat-number capture is identical for any stream whose non-final beats are full
(`sim/parser_equiv_tb`, `make sim_pequiv`, compares it with the frozen
`sim/ref/pw_parser_axis_ref.sv` every cycle); a stream with a partial beat
mid-frame, which the MAC RX path never produces, would capture differently.

Measured after the rewrite (`0d5c4d7`, same tool and flows, one run each):

| | before | after |
|---|---:|---:|
| parser alone, out of context: LUT cells | 21,908 | 12,347 |
| -- capture | 11,176 | 215 |
| -- stage A / A2 / B | 583 / 6,591 / 3,557 | 594 / 7,833 / 3,704 |
| parser alone: CLB LUTs / FF | 18,916 / 7,261 | 11,563 / 7,207 |
| full build: parser port 0 / port 1 LUT | 21,180 / 21,318 | 15,672 / 15,680 |
| full build: data plane LUT | 84,490 | 73,322 |
| full build: total LUT | 124,350 (76.42%) | 110,935 (68.18%) |
| full build: total FF | 112,292 | 112,295 |
| full build: WNS / WHS | +0.059 / +0.010 ns | +0.021 / +0.011 ns |

Stage A2 grew by about 1,240 cells although its RTL did not change (the mapper
chose a different mux structure; cause not investigated). In the full build each
parser is reported larger than the stand-alone result, presumably logic
attributed across the hierarchy boundary with the classifier (not confirmed).
Timing is met; the eight worst paths are all in `pw_field_classifier`
(`g_udf[0].cmatch_q` → `result_o[local_flow_id]`), not the parser. Utilization
fell to 68% without the margin improving, so the limit is that path's logic
depth rather than congestion; with one place-and-route run per build the WNS
change itself is not significant. Cumulative from `1599772`: total LUT 153,149 →
110,935 (94.12% → 68.18%). What remains of a parser is stages A2 and B, both
reading bytes at a variable offset out of the held header.

**Stages A2 and B index the header by word offset.** The inner L3 start is
always 14 + 4·k (L2 header 14 / 18 / 22 bytes, outer IP header 4·IHL or 40,
tunnel header 0 / 4 / 16), and so are the inner L4 start and the payload start
(+ 4·IHL or 40, + 8 or 20) -- i.e. every such offset is 4·w + 2. Each stage that
reads the header takes w straight from the upper bits of the registered byte
offset (`kof`: offset[7:2]), and every "start + c" read goes through
`hsel(h, w, c)` = `h[4w + 2 + c]`. A read
then selects among the few dozen reachable positions instead of all HDR_BYTES
positions a 16-bit byte offset could name. The byte offsets themselves are
still computed and used for the length guards and for `base_o`, unchanged.
Outputs are identical (`sim_pequiv`, 450,000 frames over three seeds against the
frozen reference).

(`402ed51` and `cbf03aa` below are development builds of two earlier forms of
this change; they were measured but are not in the repository history.)

Measured (`402ed51` against `d6072b6`, Vivado v2025.2, same flows, one run
each):

| | before | after |
|---|---:|---:|
| parser alone, out of context: LUT cells | 12,347 | 6,339 |
| -- stage A2 (`keyA2`) / stage B (`key_q`) | 7,244 / 3,704 | 2,554 / 2,609 |
| parser alone: CLB LUTs / FF | 11,563 / 7,207 | 5,911 / 7,106 |
| full build: parser port 0 / port 1 LUT | 15,180 / 15,176 | 11,033 / 11,049 |
| full build: data plane LUT | 64,866 | 56,755 |
| full build: total LUT | 98,412 (60.48%) | 90,028 (55.33%) |
| full build: total FF | 90,502 | 90,240 |
| full build: WNS / WHS | +0.070 / +0.010 ns | +0.076 / +0.011 ns |

Unlike the earlier parser refactor recorded in `parser-lut-reduction.md` (no
saving, timing broken), this one saves about 4,100 LUT per parser and does not
hurt timing. Before it, the five worst paths were all stage A2 of parser 1
(`eff_offA` → `pay_offA2`, +0.070 ns); stages A2 and B now have at least
+0.57 ns. The limit moved to stage A, which was not rewritten: `frame_len_q` →
`inner_v4A` / `eff_kA` (15-17 logic levels, +0.076 ns) -- in that build the
index was computed in stage A and registered as `eff_kA`, at the end of the same
guard logic as `eff_offA`, and stage A's own margin fell.

Two more variants of where the index comes from:

| | index registered in stage A (`402ed51`) | offset[7:2] − 3 in the consuming stage (`cbf03aa`) |
|---|---:|---:|
| parser alone: LUT cells | 6,339 | 7,335 |
| -- stage A2 (`keyA2`) / stage B (`key_q`) | 2,554 / 2,609 | 3,462 / 2,735 |
| full build: total LUT | 90,028 (55.33%) | 90,851 (55.83%) |
| full build: parser port 0 / port 1 LUT | 11,033 / 11,049 | 11,200 / 11,215 |
| full build: WNS | +0.076 ns | +0.198 ns |
| stage A worst slack, parser 0 / 1 | +0.217 / +0.076 | +0.549 / +0.198 |
| stage A2 `keyA2` worst slack, parser 0 / 1 | +0.568 / +0.628 | +0.401 / +0.306 |

Moving the index out of stage A gave stage A its margin back, at the cost of
about 900 LUT cells per parser in stage A2: the select signals went through a
subtract first. The current form (`bdeafdc`) removes that too -- the offsets are
4w + 2, so the index is just the offset's upper bits:

| | `402ed51` | `cbf03aa` | `bdeafdc` |
|---|---:|---:|---:|
| parser alone: LUT cells | 6,339 | 7,335 | 6,113 |
| full build: total LUT | 90,028 | 90,851 | 89,845 (55.21%) |
| full build: parser port 0 / port 1 LUT | 11,033 / 11,049 | 11,200 / 11,215 | 10,870 / 10,866 |
| worst slack inside the parsers, port 0 / 1 | +0.217 / +0.076 | +0.401 / +0.198 | +0.301 / +0.439 |
| full build: WNS | +0.076 ns | +0.198 ns | **−0.005 ns** |

`bdeafdc` is the smallest and has the best parser timing of all four builds, but
that build missed timing by 5 ps on one path -- not in the parser: RX checker 1,
`s1_idx` → record RAM write data (14 logic levels, 73% routing), a path that had
been second or third worst in the previous builds as well. It is the
read-modify-write of `pw_test_rx_checker_bram`, and its head was the bypass
select: `s2_we && s2_idx == s1_idx`, a combinational compare driving the
801-bit record mux. That select is now registered (`byp_q`): the same value is
known one cycle earlier, from the event entering stage 1 against the one in
stage 1. Checker outputs are identical (`sim/chk_equiv_tb`, `make sim_cequiv`,
against the frozen `sim/ref/pw_test_rx_checker_bram_ref.sv`).

Measured with the checker change (`3f3627b`, full build, one run): timing met,
WNS +0.100 ns; total LUT 89,918 (55.26%), FF 90,338 -- 8,494 LUT below
`d6072b6`. The path that failed is gone structurally: `s1_idx` now only reaches
the RAM address (1 level, more than +2.3 ns), and the new `byp_q` paths have
more than +1.1 ns (`byp_q` is replicated 18 times per checker). The parsers'
worst slack is +0.360 ns (stage A). What sets WNS now is the body of the
checker's read-modify-write, RAM output → RAM input (10-12 levels: +0.100 ns in
checker 1, +0.608 ns in checker 0); everything else has at least +0.31 ns.
Shortening that further means splitting the update across two cycles.

**The checker's read-modify-write now takes two cycles.** The record read from
the RAM is first loaded into a register (`rec2`, with the event in `e2_*`), and
the update is computed from that register the cycle after, so the long
arithmetic starts at a flip-flop instead of at the RAM's output. The RAM is
read-first, so two earlier events can be missing from what it returns: the one
before (not written yet) and the one before that (written on the same edge as
the read). Both are forwarded when `rec2` is loaded -- the previous event's
result straight from the update logic, the earlier one from `w_rec` -- using
selects registered a cycle ahead (`byp1_q`, `byp2_q`). Externally the checker
is the previous one delayed by one cycle: record contents, histogram events and
the lost-event pulse all trail by exactly one cycle (`sim_cequiv` compares it
with the frozen reference on that basis, away from clears and resets).

**Clearing takes one cycle and drops nothing after it.** (Measured and on
hardware as `16f1e58`: timing met, about +2,000 LUT per checker; results in
`CHANGELOG.md`.) The checker used to blank its record RAM with a walk
(`NUM_FLOWS` + 1 cycles) and the latency histogram likewise (`NUM_FLOWS` × 16
cycles), dropping every event that arrived meanwhile, while the generators' TX
counters cleared in the cycle of the clear. At 128 flows those windows were 129
and 2,048 cycles, and a clear under traffic left flows at tx = rx + 1 with
histogram totals further short (seen on hardware; see `CHANGELOG.md`). Now:

- the checker has one `blank` flag per flow, set for all by reset and by the
  clear; a blank flow's record reads as the blank record (event path and
  snapshot port) until its next event writes the RAM word. The event being
  updated in the cycle of the clear is void, with its histogram event; the one
  a stage behind it and all later ones are counted from blank. Forwarding
  across the clear is cut (`rec2`, `w_rec` load blank).
- the histogram has a `blank` flag per flow plus a small RAM of "touched" bits
  per bucket; a count is real only if the flow is not blank and the bucket's
  bit is set, otherwise it reads 0 and the first increment writes 1. Events
  pending or arriving in the cycle of the clear are void.

What remains after a clear under traffic is inherent to clearing while frames
are in flight: a frame sent before the clear and received after it is counted
by the receiver only (rx = tx + 1). `sim_cequiv` keeps events away from clears
for the reference's sake and checks the new behaviour directly (events in the
cycles around a clear, forwarding across it, back-to-back clears);
`tb_lat_histogram` does the same for the histogram. Seven mutations of the new
logic are all caught.

Measured (`3b1be72`, full build, one run): timing met, WNS +0.286 ns (was
+0.100); total LUT 89,966, FF 92,195 (+930 per checker: `rec2`, `w_rec`,
`e2_*`). No path from the record RAM's output to its input remains; the
checker's worst path is now the update itself, `rec2` → RAM input, at +1.5 ns
(was +0.100 / +0.608). WNS is set by the PCIe IP (+0.286 ns, reset recovery);
the tightest path in this project's own logic is descriptor RAM → generator
`csum_qq` (+0.320 ns, 13 levels).

Validated on hardware (build_id `0x6b154556`): 18 line-rate runs (64 B, 74 B
and 128 B with 1-5 flows, and both directions at once) end with tx = rx and no
loss / duplicate / reorder; injected sequence errors are counted as before;
60 statistics clears during line-rate traffic leave nothing miscounted;
histogram totals equal sample counts; latency unchanged (30-32 ticks).
**The forwarding paths are not exercised by real traffic**: a checker sees one
event per frame, and on 10 GbE frames are at least 10.5 cycles apart, so two
events are never one or two cycles apart on hardware. (The same holds for the
single bypass of the previous checker; an earlier note here claiming a
single-flow line-rate test exercised it was wrong.) Forwarding is therefore
verified in simulation only -- `sim_cequiv` drives same-flow events back to
back -- and is kept because correctness should not depend on frame spacing.

Validated on hardware (build_id `0x6b151a4a`, built from `3f3627b`). Parser:
the 24-flow encapsulation matrix with and without VLAN, header classification
with 4 / 24 / 32 flows and a 156-flow generator matrix all pass with no loss,
duplicate or reorder; 131 injected frames the generator cannot produce (QinQ
with both TPIDs, IPv4 options IHL 6-15 on outer and inner headers of every
tunnel type, flagged GRE with a decoy inner frame) classify as expected.
Checker: 74 B and 128 B measured flows at line rate with 1 / 2 / 4 flows end
with tx = rx and no
loss / duplicate / reorder; injected sequences produce exactly the expected
loss / duplicate / reorder counts, including 40 stale frames injected into a
line-rate flow (40 reorders) and a 20 ms hole (lost = tx − rx = 256,247).
Latency is 30-32 ticks, settling at one of two adjacent values per reload
(the previous image was recorded at 30-31; whether the one-tick difference is
new was not separated).

**Rule priority order is precomputed.** The classifier's winner is the hitting
rule with the lowest `priority_` (ties to the lowest index). The order between
any two rules depends only on the programmed priorities, so it is kept in a
register matrix (`r_beats[i][j]` = rule j outranks rule i) that is updated when
a rule is written -- the new priority against the stored ones, 2 × NRULE 8-bit
compares on the programming path -- instead of comparing all NRULE × (NRULE−1)
pairs combinationally next to the per-frame logic. The winner then is
`rhit[i] && !|(rhit & r_beats[i])`. Results are identical
(`sim/fclass_equiv_tb`, `make sim_fcequiv`, against the frozen
`sim/ref/pw_field_classifier_ref.sv`, with rule writes interleaved with
traffic).

Measured (`df24ffc`, same tool and flows, one run each):

| | before | after |
|---|---:|---:|
| classifier alone, out of context: LUT cells | 19,298 | 9,951 |
| -- `result_o` cone | 13,301 | 2,155 |
| -- `r_beats` maintenance | -- | 1,919 |
| -- field comparators (12) / UDF comparators (2) | 2,364 / 3,586 | 2,292 / 3,538 |
| classifier alone: FF / CARRY8 | 4,087 / 1,000 | 5,079 / 72 |
| full build: both classifiers LUT / FF | 16,985 / 4,630 | 6,599 / 6,202 |
| full build: data plane LUT | 73,322 | 63,287 |
| full build: total LUT | 110,935 (68.18%) | 103,345 (63.51%) |
| full build: total FF | 112,295 | 113,878 |
| full build: WNS / WHS | +0.021 / +0.011 ns | +0.256 / +0.011 ns |

Before the change, 10,255 of the cells feeding `result_o` started at `r_prio`
alone (the pairwise compares). The former worst path (`cmatch_q` → `result_o`)
went from 14 logic levels at +0.021 ns to 9 levels at +0.485 ns, and the
classifier left the top of the timing report; the worst path is now the flow
table's staging RAM read (+0.256 ns, 2 logic levels, RAM clock-to-out and
routing). The WNS gain is well outside the spread of the earlier builds
(+0.021..+0.059 ns). The two classifiers receive identical programming, and
synthesis shares their configuration registers, so per-instance figures are
skewed; read the pair together. A UDF comparator costs about 1,770 cells against
about 190 for a field comparator (the 32-bit × 176:1 window mux). Cumulative
from `1599772`: total LUT 153,149 → 103,345 (94.12% → 63.51%), FF 125,845 →
113,878.

`pw_field_classifier` (latency-2, parallel priority winner) replaced the legacy
`pw_classifier`; `pw_lat_histogram` replaced the FF histogram; `pw_frame_saf`
is BRAM-backed (reset-less write + registered read-ahead drain) — freed
~24% FF / ~14% LUT vs the former register array. `pw_flow_gen_multi`
is a **template + patch** generator: it knows no protocol. The host
(`sw/libpacketwyrm/src/flow_template.c`, shared with `flow preview`) compiles
each flow into a finished header image -- 24 beats of 64-bit template data, a
bit mask and four 5-bit patch-source selectors per beat -- plus a 32-word
descriptor (see `csr-map.md`, "Flow table window"). The generator streams the
image out of block RAM and emits `tdata = T ^ (M & D)`, where each 16-bit lane of
`D` is one of 22 per-frame values. There is no header byte buffer and no
variable-offset mux: a patch's position is the template RAM address, and the
only per-beat logic is a 22:1 source mux per lane feeding an AND/XOR.

Everything the previous protocol-aware generator did is expressed in those
terms and is bit-identical (`sim/flow_gen_equiv_tb`, below):

- **Field modifiers** (static / increment / random-xorshift32 + mask on src/dst
  MAC, VLAN ID, src/dst IPv4 or the full 128-bit IPv6 address, L4 ports) are
  patches whose source is the sequence number or its scramble and whose mask is
  the modifier mask. The per-field / per-lane salts XORed into random values
  are folded into the template by the host (`base ^ ((x ^ k) & m)` =
  `(base ^ (k & m)) ^ (x & m)`), so one scramble source serves every lane; the
  three salted IPv6 *increment* lanes and the two decorrelated variants (upper
  MAC bits, L4 dst port) are separate sources.
- **Length-dependent fields** (IPv4 total length, IPv6 payload length, UDP
  length, outer and inner) are `len_base[n] + payload_len` with a host-computed
  base; **IPv4 header checksums** (outer and inner) are
  `~fold(csum_base[n] + payload_len [+ the modified address])`.
- **L4 checksum**: UDP over IPv4 is a static 0; TCP and UDP over IPv6 get the
  same *partial* checksum as before (everything except the tx_timestamp, which
  `pw_ts_insert` folds in at egress -- that contract is unchanged). The host
  supplies the static sum; the FPGA adds only what varies per frame: the
  payload-length term, the sequence number (test header / TCP seq), and the
  modified address lanes and ports, recomputed from 8 lane masks/salts.
- **Sequence number and launch timestamp** are patch sources; the egress
  re-stamp is still `pw_ts_insert`'s.
- **Encapsulation** (IPIP / GRE / EtherIP, v4 or v6 outer and inner) and the
  **frame templates** are purely host-side layout: the FPGA sees a longer or
  shorter image. The deepest header (VLAN + v6 outer + EtherIP + v6 inner + TCP
  + 32-byte test header = 166 B) fits the 192-byte image.

Pipeline: a round-robin `pick` reads the slot's descriptor from block RAM (1
cycle); stage B computes the checksum lanes and length terms from the descriptor
and the sampled `seq` / swept length and registers them; at launch they are
latched for the frame (the next pick's values are already flowing behind them).
The first template beat is read while the slot is being picked
(`tmpl_addr = {pick, 0}`), later beats as the frame advances; the template RAM's
output register is enabled by `!active || m_tready`, so a stalled beat holds.
Beats past the image are zero pad. The **scheduling half** (round-robin, Q16.16
token bucket, primed pick pipeline, seq/length-sweep commit at launch) is
unchanged from the previous generator.

The **per-slot TX counters** (frames, L2 bytes) are a distributed RAM read one
slot at a time (`stats_rd_addr_i` → `tx_count_o` / `tx_bytes_o`, combinational;
the data plane drives the address with the stats walk's `flow_rd_addr_d1` and
registers the sum over the generators, the same timing the former per-slot
register array had). Only the frame that just ended writes it. A RAM cannot be
cleared in one cycle, so a per-slot flag set by reset and `stats_clear_i` makes
a slot read as 0 until its next increment rewrites the word from 0 -- from
outside, identical to clearing every counter in the cycle of the clear (clear
still wins over a coincident increment).

**Variable frame length:** each slot emits a total L2 frame length that sweeps
`frame_len_min → frame_len_max` by `frame_len_step` (wrapping); `min == max`
gives a fixed size. The host clamps `min`/`max` up to the template's smallest
legal frame and writes `ovh` (header bytes ahead of the L4 payload); the
generator derives `payload_len = len − ovh` and the frame length from it.

**Frame templates** (`frame_template` in the flow row; the host lays the image
out accordingly and the scheduling descriptor carries the 2-bit code only for
`m_tstampable`): a flow emits one of four layer sets. `TEST` (0, default) is the full Eth/IP/L4 + 32-byte test header above.
The three *raw* templates carry no test header, so the payload floor drops from
32 to 0 and a **true 64-byte minimum frame** becomes possible: `L4RAW` (1) keeps
the full Eth/IP/L4 headers with a raw (zero) payload; `L3RAW` (2) is
Eth[+VLAN]+IP+payload (no L4, IPv4 total-length/checksum track the payload);
`L2RAW` (3) is Eth[+VLAN]+ethertype+payload (`l2_ethertype`, default the IP-
family value). The payload is always zero-padded, so an RX header-classifier
reads zeros for any absent layer — the compiler builds the matching hash key
(`pw_fc_hash_words` zeroes the L4 word for L3RAW, and L3+L4 for L2RAW). Raw
frames must NOT be egress-timestamped (no test header / tx_ts field), so the
generator drives `m_tstampable=0` for them; `pw_data_plane_axis` ANDs that into
the `tuser` marker so `pw_ts_insert` leaves raw frames untouched (no tx_ts
overwrite, no L4-csum fixup). The RX checker keys on the test-header magic
(`is_test`), so raw frames count `rx_frames` only — no seq/loss/latency, no
`lost_event` (the LED never trips on them); loss is the tx-vs-rx count.

**Pipeline priming (small-frame line rate).** The pick→precompute path is
a few stages; with a 1-frame token bucket (`burst_size:1`), each frame's token
deduction empties the bucket, drops the slot's eligibility, and drains that
pipeline — a ~5-cycle/frame bubble that caps a single small-frame flow below line
rate. To avoid it the generator keeps the **emitting slot** speculatively
eligible through its own emit (`eligible[s] |= active && s==sel`), so the
round-robin pick and precompute pipeline stay primed and the next frame launches
~1 cycle after the current ends. Rate limiting and strict `burst_size:1` pacing
are preserved by gating the actual launch on a **registered** per-slot
tokens-ready flag (`tok_ready_q[pick_qq]`) — a slot whose pipeline is primed but
whose bucket has not refilled simply waits. Fairness holds: the emitting slot is
the round-robin *last* choice (`rr_ptr = sel+1`), so any other eligible slot is
picked first. The token-ready flag is registered (not a fresh accrue+compare) so
the arithmetic stays off the dp_clk-critical launch path — a single
64 B flow reaches line rate at `burst_size:1` (HW: 14.2 Mpps @ frame_len 64,
14.88 Mpps @ frame_len 60).
The per-slot **sequence number and frame-length sweep position commit AT LAUNCH**,
not at the frame's last beat: with a primed back-to-back launch landing only 2–3
cycles after the previous frame's last beat (and the precompute pipeline sampling
`sequence_q`/`cur_len` ~3 cycles *ahead* of a launch), an end-of-frame commit would
let two closely-spaced launches read the same pre-increment `seq` — a duplicate/skip
at an idle→line-rate transition. Committing at launch keeps the pipeline reading
post-commit state.
`pw_flow_table_bram` holds the flow table in **block RAM** (in the data
plane, next to the generators). The host writes one 32-bit word per CSR write
into a word-wide staging RAM (`DEPTH × 160` words); on commit a **word-serial
walk** reads it one word per cycle and routes each word by its position in the
row: descriptor words (0..31) accumulate into a register and are written, at
the end of the row, to the per-slot scheduling FF array (`flow_sched`:
valid / egress / template / tokens / cap / cost / length sweep / ovh) and to a
per-generator descriptor RAM; template beats (5 words each) go straight into a
per-generator template RAM (`DEPTH × 24` entries of 148 bits). Each generator
schedules from `flow_sched` (all slots, every cycle), reads its **picked**
slot's descriptor (`rd_addr`→`rd_desc`, 1 cycle) and streams the template
(`tmpl_addr`/`tmpl_en`→`tmpl`). The walk takes `DEPTH*160` cycles — ≈ 33 µs for
32 rows at 156.25 MHz.

**Replacing a live row is atomic per frame.** A walk takes 160 cycles per row
while frames keep launching, so a row cannot simply be overwritten in place.
Each row has two template images ("banks"): the walk writes the new template
into the bank the row is *not* using and, at the end of the row, flips
`row_bank_o[row]` in the same cycle it switches the scheduling entry and the
descriptor. The generator's pick pipeline reads the descriptor, the scheduling
entry and the bank at the same clock edge and carries the bank to the launch,
so everything staged for a frame belongs to one generation of the row, and the
frame reads all its template beats from that bank. So every
frame is wholly the old row or wholly the new one (`sim/flow_recommit_tb`,
`make sim_recommit`: a flow re-committed between two different configurations
at full rate under backpressure, each frame compared with the host model of
both). The template RAM is twice as deep for this (2 × DEPTH × 24 entries per
generator). An in-flight frame keeps the old bank valid only until the *next*
commit of that row starts writing it -- the host's 200 µs wait after a commit
is far longer than any frame.
Measured (`e44176b`): flow table 3,637 LUT / 5,448 FF, 42 RAMB36 + 3 RAMB18
(+8 RAMB36 for the second bank); total LUT 96,512 (59.31%), block RAM 200 tiles;
WNS +0.169 ns with the worst path still staging RAM → `desc_acc`; the bank paths
have more than +3.8 ns. Hardware: re-committing four transmitting flows between
two configurations corrupts frames on the previous image and none over 20,000
commits on this one.

The staging RAM is BOTH the host write target and the commit-walk read source,
so a `flow_write` landing DURING the walk would tear the in-flight commit.
**The host must not write flow rows until the walk completes**; the library
enforces it (`bar_flow_commit()` posts the commit write then blocks ~200 µs, >>
the worst-case walk). A row is live only when its valid bit is set, its magic
word matches and **all of its used words were written in ascending order since
reset** (a tracker follows the host's row-at-a-time write pattern); a
never-written row, block-RAM contents surviving a logic reset, a partially
rewritten row or a row in the pre-template format all commit inert.

**Equivalence with the previous generator.** The protocol-aware generator this
replaced is kept, frozen, as a simulation-only reference
(`sim/ref/pw_flow_gen_multi_ref.sv`). `sim/flow_gen_equiv_tb` (`make sim_equiv`)
runs it and the template generator side by side from the same flow
configuration -- the reference from the decoded structured row, the new one from
the wire row the real host builder produces (linked in over DPI-C) -- under the
same random backpressure and `stats_clear`, across a directed feature matrix
and random configurations. Until the scheduler moved into RAM (below) it
required identical output every cycle; the two now schedule differently, so it
requires that **every flow emits the same sequence of frames** (each beat's
`tdata` / `tkeep`, and `tstampable`), with a launch timestamp made a function of
(slot, frame number) so that it is comparable, and that the TX counters match a
count of what was emitted. Slots that emit a frame of 16 bytes or less -- only
reachable with lengths the host refuses -- are left out: after such a frame the
next launch can precede the pipeline's re-read of the slot state, in the old
generator and the new one alike.
**Measured cost (AS02MC04, xcku3p-ffvb676-1-e).** Full builds of the commit
before the template generator (`1599772`) and of the template generator
(`9fbb236`, i.e. *before* the TX-counter RAM above), both with Vivado v2025.2,
`make project` → `make impl` (default synthesis / implementation strategies,
one place-and-route run each), post-route:

| | before | after |
|---|---:|---:|
| `pw_flow_gen_multi` port 0 LUT / FF | 19,548 / 11,109 | 11,230 / 9,125 |
| `pw_flow_gen_multi` port 1 LUT / FF | 18,585 / 10,069 | 9,530 / 8,097 |
| `pw_flow_table_bram` LUT / FF | 4,982 / 7,669 | 3,319 / 5,438 |
| `pw_flow_table_bram` block RAM | 44 RAMB36 | 34 RAMB36 + 3 RAMB18 |
| `pw_csr_full` (own logic) LUT | 2,741 | 684 |
| total LUT | 153,149 (94.12%) | 132,000 (81.12%) |
| total FF | 125,845 (38.67%) | 119,590 (36.75%) |
| total block RAM tiles | 200.5 (55.69%) | 192 (53.33%) |
| WNS / WHS | +0.045 / +0.011 ns | +0.054 / +0.007 ns |

Both builds meet timing with no failing endpoints; with one run each, the WNS
difference is not significant ("both close, barely"). After the change the worst
path is in the RX field classifier, not the generator. Inside the generator the
tightest path is descriptor RAM output → `psa_qq` (the pseudo-header sum in the
precompute stage; +0.056 ns on port 1), comparable to the former row RAM →
`csum_q` path (+0.045 ns); `m_tready` → template RAM enable has +1.76 ns. All
three flow-table memories infer as block RAM (descriptor 32 × 704: 10 RAMB36 per
port; template 1K × 148: 4 RAMB36 + 1 RAMB18 per port; staging 5K × 32:
6 RAMB36 + 1 RAMB18). Parser, classifier, checker, PCIe and MAC are unchanged.

What was left in a generator after the change, from a cell-name breakdown of
port 0 (FF counts exact, LUT cells approximate): token buckets ≈ 5,900 LUT
cells / 2,080 FF; the TX counters and their read mux ≈ 5,800 LUT cells /
3,584 FF; `sequence_q` + its select ≈ 600 / 2,112; the whole patch / checksum
data path under 1,000.

The TX counters then moved to the RAM described above (`542997e`; same tool and
flow, post-route, one run):

| | `9fbb236` | `542997e` |
|---|---:|---:|
| `pw_flow_gen_multi` port 0 LUT / FF | 11,230 / 9,125 | 7,074 / 5,510 |
| `pw_flow_gen_multi` port 1 LUT / FF | 9,530 / 8,097 | 5,956 / 4,485 |
| `pw_flow_table_bram` LUT / FF | 3,319 / 5,438 | 3,338 / 5,417 |
| total LUT | 132,000 (81.12%) | 124,350 (76.42%) |
| total FF | 119,590 (36.75%) | 112,292 (34.50%) |
| total block RAM tiles | 192 | 192 |
| WNS / WHS | +0.054 / +0.007 ns | +0.059 / +0.010 ns |

`stat_mem` infers as distributed RAM in both generators (32 × 112, RAM32X1D ×
112; 124 LUTs as memory per generator). Timing is met; the worst path is in the
RX parser, and the generator's tightest is still descriptor RAM output →
`psa_qq` (+0.153 / +0.220 ns). Cumulative from `1599772`: total LUT 153,149 →
124,350 (94.12% → 76.42%), generators 19,548 / 18,585 → 7,074 / 5,956.

What remains in a generator (port 0, same approximate breakdown) is the
scheduler state: token buckets ≈ 6,000 LUT cells / 2,080 FF, `sequence_q` and
its select ≈ 600 / 2,112, `cur_len` ≈ 80 / 512, the counter RAM and its read
≈ 260. Reducing it further means touching the scheduling logic. In the data
plane as a whole the parsers (≈ 21 k LUT each) and the field classifier
(≈ 16 k) are now the larger items.

**Scheduler state in RAM.** The per-slot flip-flops above
(sequence number, swept length, token bucket, and the per-slot rate / cap / cost
registers) are gone; a slot now costs RAM depth:

- `sl_mem` holds {swept length, sequence number}; read for the picked slot,
  written at launch.
- `tk_mem` holds each token bucket as {cycle stamp, tokens}, evaluated
  **lazily**: level(t) = tokens + rate × (t − stamp), clamped. A **scan** visits
  one of the port's slots per cycle, evaluates its bucket with one shared
  multiplier and sets the slot's `ready` bit once it holds a frame's cost; it
  also re-bases old stamps and starts a new row's bucket at 0. The scan looks
  for its next slot one block of eight slots at a time and goes straight to the
  next block that holds a slot of the port (one flag per block), so the scan
  period is the number of flows on the port, as before. Before, the next slot was found across
  all `NUM_SLOTS` in one cycle; that search was the generator's third largest
  block of logic.
- The `HOT` (default 16) most recently launched slots each keep a token register
  that accrues every cycle, exactly as every slot's did before. A flow that
  keeps transmitting is therefore paced to the cycle with no scan latency. A
  frame occupies the port for at least 8 cycles, so no more than
  `NUM_SLOTS`/8 launches fit in one scan period: with `HOT` above that, every
  flow that can launch more often than the scan comes round always has a unit.
  A slot handed a unit after a scanned launch gets the tokens that accrued
  between its stamp and the launch added a few cycles later (same multiplier).
- A scanned bucket may run past cap by what the flow accrues in one scan period
  (rate × `NUM_SLOTS` cycles, and always under one frame), so the tokens a flow
  accrues while it waits to be found are not lost. No token is created, so no
  flow exceeds its rate. The allowance was first cap + cost − 1; on hardware
  that let a flow send `burst_size` + 1 frames back to back after waiting for
  the port (see below), so it is now tied to the scan period: the frame after a
  burst follows no sooner than one scan period short of the flow's interval.
- The generator reads scheduling descriptors at two indices only (scan
  position, picked slot) and takes one "mine" bit per slot. The flow table
  therefore keeps the descriptors in a distributed RAM with two read ports per
  generator and only a valid bit + egress port per slot in flip-flops; the
  per-flow latency-correction table is a RAM as well, with a per-slot flag
  that makes it read 0 from reset until written. Measured (`c0747d2`, 32
  flows, build only): flow table LUT / FF 4,777 / 5,452 → 1,792 / 1,423, the
  2,048 latency-correction flip-flops gone, total LUT 93,818 → 89,854, WNS
  +0.134 ns. With 128 flows (`84b77cc`, on hardware): generators 13,251 /
  13,363 LUT and 4,288 / 4,319 FF, total LUT 105,494 (64.83%), 281 block RAM
  tiles, WNS +0.013 ns (`pick_qq` → `sl_mem` write enable; that write is
  registered since, not synthesized). Full table and hardware results:
  `CHANGELOG.md` ("128 flows").

The first build of this (`8f074d4`, build_id `0x6b158441`, same tool and flow,
post-route, one run) **missed timing and was not put on hardware**: WNS
−0.209 ns, 382 failing endpoints, 379 of them in the generators -- the unit
token registers and the `tk_mem` data inputs, reached from the staged slot
(`pick_qq`) or the correction's unit index through a 16:1 unit select followed
by two carry chains (19 levels). Measured there, per generator (port 0 / 1):
LUT 7,214 / 7,630 (was 7,154 / 5,899 in `c3ada23`), of which LUTRAM 244 (was
124); FF 3,420 / 3,419 (was 5,516 / 4,493); 2 DSP48E2 each for the multiplier;
`sl_mem`, `tk_mem` and `stat_mem` all inferred as distributed RAM. Whole
design: LUT 93,267 (57.32%), FF 89,055, 199.5 block RAM tiles, 10 DSP.

The launch arithmetic was then restructured: every unit computes "accrued −
cost" itself and a launch only selects it; a scanned launch starts its unit
from a value registered a stage earlier; the hand-over correction is applied
one stage after the multiplier; and a unit's level goes to `tk_mem` the cycle
after it changes instead of in the launch cycle. That version (`8a573a0`,
build_id `0x6b158d2b`) **meets timing and was validated on hardware**:

| | `c3ada23` | `8f074d4` (failed) | `8a573a0` |
|---|---:|---:|---:|
| total CLB LUT | 89,691 (55.12%) | 93,267 (57.32%) | 94,175 (57.88%) |
| total FF | 92,225 | 89,055 | 89,182 |
| block RAM tiles / DSP | 199.5 / 6 | 199.5 / 10 | 199.5 / 10 |
| WNS / WHS | +0.134 / +0.010 ns | −0.209 / +0.003 ns | +0.198 / +0.010 ns |
| generator logic LUT, port 0 / 1 | 7,030 / 5,775 | 6,970 / 7,386 | 7,995 / 7,181 |
| generator LUTRAM, port 0 / 1 | 124 / 124 | 244 / 244 | 268 / 268 |
| generator FF, port 0 / 1 | 5,516 / 4,493 | 3,420 / 3,419 | 3,496 / 3,486 |

At 32 flows the RAM-based scheduler is therefore **larger in LUTs** than the
flip-flop one (+965 / +1,406 logic LUT per generator) and smaller in FF
(−2,020 / −1,007); what it buys is that the slot count no longer multiplies the
logic. WNS is set by the PCIe IP; the generator's worst path is `pick_q` →
`paylen_l` at +0.420 ns, the unit token registers have +1.0 ns and the `tk_mem`
data inputs +0.6 ns.

On hardware (`8a573a0` against `c3ada23`): single rate-limited flow at 1 M /
100 k / 10 k pps within 20 ppm of before; 32 flows at 50–205 Mbps each within
−0.136%..−0.024% of the configured rate (before: −1.074%..−0.292%); a saturated
port carries the same total with the same per-flow spread; no flow more than
44 ppm slower than before in any test; line rate 14.205–14.206 Mpps at 64 B;
stop / restart, 2,000 re-commits, soft reset, the 293-flow pattern matrix byte
for byte and a 6-minute soak pass. **One difference was a defect:** a flow with
`burst_size` 16 that had waited for the port sent 17 frames back to back
(`burst_size` 4: 4, where the previous scheduler sent 3), and a `burst_size` 1
flow sent one frame 123 ticks after the previous instead of 352. Cause: the
cap + cost − 1 allowance. The allowance is now one scan period of accrual
(above). In simulation `sim_sched` reproduces the 17 with the old allowance and
gives 1 / 4 / 16 with the new one (previous scheduler: 1 / 4 / 16). The
simulation results below are from the fixed version.

The fixed version (`46c52d2`, build_id `0x6b159bc6`) **meets timing and was
validated on hardware**: total LUT 93,818 (57.66%), FF 89,376, 199.5 block RAM
tiles, 10 DSP; WNS +0.060 ns, set by flow-table descriptor RAM → generator 0
`csum_qq` (13 levels; +0.592 ns in `8a573a0`, so this path moves by several
tenths of a ns between runs); generator logic LUT / FF 7,450 / 3,586 (port 0)
and 7,285 / 3,566 (port 1); the unit token registers have +0.8 ns, the `tk_mem`
data inputs +0.7 ns.

| On hardware | `c3ada23` (flip-flops) | `8a573a0` | `46c52d2` |
|---|---|---|---|
| longest back-to-back run, `burst_size` 1 / 4 / 16 | 1 / 3 / 16 | 1 / 4 / 17 | 1 / 3 / 16 |
| shortest frame interval, `burst_size` 1 | 352 ticks | 123 ticks | 352 ticks |
| single flow at 1 M / 100 k / 10 k pps configured | 964,529.08 / 99,650.80 / 9,980.24 pps | within 20 ppm | within 25 ppm |
| 32 flows at 50–205 Mbps: per-flow difference from the configured rate | −1.074%..−0.292% | −0.136%..−0.024% | −0.868%..−0.239% |
| 32 flows saturating the port (256 B): total | 4,464,297.4 pps | 4,464,278.1 pps | 4,464,213.0 pps |
| line-rate latency / jitter maximum (74 B) | 32–33 / 1–2 ticks | 34 / 2–3 ticks | 32 / 1–2 ticks |

All tests end with tx = rx and no loss / duplicate / reorder; the regression
set of the previous step passes (line rate 14.204–14.206 Mpps at 64 B, 2,000
re-commits, soft reset, pattern matrix byte for byte, 6-minute soak). In the
50–205 Mbps test every flow is faster than under the flip-flop scheduler
(+534..+2,988 ppm) but further from the configured rate than `8a573a0` was:
the large allowance had also covered the time a full bucket waits for the port,
which the scan-period allowance does not. That wait is where `burst_size: 1`
flows lose rate in all three (see the note under the table below).

What changes for traffic: **when** a frame leaves. Frame contents, sequence
numbers, per-flow frame order and the round-robin are the same.
`sim/flow_sched_tb` (`make sim_sched`, 128 slots) runs the new scheduler next to
the previous one (frozen as `sim/ref/pw_flow_gen_multi_sref.sv`) and checks,
with these results in simulation:

| Scenario | Result |
|---|---|
| one flow, burst 1, 8 rates × 3 frame sizes (line rate down to a frame per ~4,000 cycles) | 29,914 launch intervals, all identical to the previous scheduler |
| one flow, burst 2..16 | frame count within 1 of the previous scheduler |
| one 450 kpps flow with burst 1 / 4 / 16 behind 31 flows of 1518-byte frames | longest back-to-back run 1 / 4 / 16 (previous 1 / 4 / 16); shortest gap at burst 1: 229 cycles (previous 353) |
| 8 / 40 / 128 flows, ~50% load, 400,000 cycles | frames nominal 7,320 / 9,185 / 7,624; new 7,288 / 9,178 / 7,617; previous 7,288 / 9,162 / 7,616 |
| 12 / 128 flows saturating the port, 300,000 cycles | frames new 33,329 / 33,290, previous 33,330 / 33,298; per-flow spread 1 frame in both |
| 4 / 8 / 12 fast flows (60% of the port) + 100 slow flows | worst fast-flow shortfall from nominal: new 10.5 / 6.4 / 4.9%, previous 11.4 / 8.1 / 7.1% |
| row invalidated, then valid again | stops within 16 cycles; resumes at its rate with the next sequence number |
| flows slower than the stamp range (a frame per 1,100 .. 30,000 cycles) | frame counts equal to the previous scheduler |
| every launch, all scenarios | conforms to a testbench token bucket of depth cap + one scan period of accrual (0 violations) |

The shortfall from nominal in the 8-flow and fast-flow rows is not new: with
`burst_size: 1` the bucket is one frame deep, so whatever accrues while a full
bucket waits (for the port, or the few cycles of the launch pipeline) is
dropped. Both schedulers do this for a flow that keeps transmitting.

`pw_csr_window` itself is untouched and still backs the legacy flow window + the
classifier window. The legacy
per-port `gen_*_o` single-flow selection was also removed (dead in the
multi-flow data plane). The wide-bus `pw_data_plane` / `pw_parser` /
`pw_flow_gen` and `pw_flow_window` remain only for the legacy sim
(`tb_data_plane`, `tb_flow_window`).

`pw_stats_snapshot` keeps the **per-flow shadow in a distributed RAM**. The
snapshot walk already captured one flow per cycle and the host reads one dword
at a time, so the shadow -- formerly NUM_FLOWS × 128 bytes of flip-flops behind
a NUM_FLOWS:1 read mux (about 27 k FF / 8 k LUT at 32 flows) -- is a RAM with one
row per flow, written a whole row at a time and read asynchronously (`rd_data_o`
stays combinational). Only the 26 dwords of a row that carry a field are stored;
the others read as 0 as before. A per-flow valid bit, cleared by reset and set
when the walk writes the row, stands in for the reset of the old flip-flops.
The per-port block is still flip-flops, latched atomically on the trigger.
Read data is identical (`sim/stats_equiv_tb`, `make sim_sequiv`, against the
frozen `sim/ref/pw_stats_snapshot_ref.sv`, with triggers and resets landing
mid-walk).

Measured (`faa343e`, same tool and flows, one run each):

| | before | after |
|---|---:|---:|
| `pw_stats_snapshot` LUT (of which LUT RAM) | 8,137 (0) | 1,292 (468) |
| `pw_stats_snapshot` FF | 27,057 | 977 |
| `pw_csr_full` LUT / FF | 14,034 / 37,380 | 7,152 / 11,304 |
| total LUT | 103,345 (63.51%) | 96,372 (59.23%) |
| total FF | 113,878 (34.99%) | 87,802 (26.98%) |
| WNS / WHS | +0.256 / +0.010 ns | +0.212 / +0.010 ns |

`flow_mem` infers as distributed RAM (32 × 832: 58 RAM32M16 + 1 RAM32M after
implementation). The read path to `s_axi_rdata` improved from +0.355 to
+1.090 ns. Timing is met, but the worst paths are now the data-plane reset
`dp_rstn_sync[1]` (recovery +0.212 ns; as a clock-enable source +0.316 ns):
with about 26,000 fewer flip-flops on it, the tool no longer inserts a global
buffer on that net automatically (`Opt 31-129` appears in the `df24ffc` log and
not in this one). The board top now instantiates that buffer
(`u_dp_rst_bufg`, `1476622`): WNS +0.354 ns, reset recovery +1.273 ns, and the
worst path moved out of dp_clk to the MAC TX domain (TX CDC FIFO RAM → MAC CRC
register, +0.354 ns, a path that has ranged +0.33..+0.93 ns across these
builds). Within dp_clk the tightest paths are the two RAM reads without an
output register: staging RAM → `desc_acc` (+0.370 ns, 2 levels) and descriptor
RAM → `csum_qq` (+0.389 ns, 13 levels). Path-group slacks move by about
±0.2 ns between builds (one place-and-route run each). Cumulative from
`1599772`: total LUT 153,149 → 96,367 (94.12% → 59.22%), FF 125,845 → 87,799,
WNS +0.045 → +0.354 ns.

`pw_ts_insert` (per egress port, on the MAC TX clock) overwrites each
generator test frame's tx_timestamp with the true departure time, so
latency measures the DUT, not the tester's TX-FIFO queuing. It detects the
L3 family (IPv4 0x0800 → tx_ts @62; IPv6 0x86DD → tx_ts @82; +4 if VLAN).
The tx_ts *stamp* itself is gated on the generator marker (`stamp_ok = is_gen &&
(inner_v6 | magic_ok)`) — a v4 inner also keys on the magic (its field precedes
tx_ts in the stream), a v6 inner on the marker alone (its csum fixup runs before
the magic streams). Crucially `is_gen` is required even for v4: a *forwarded* v4
test frame (magic present, `tuser=0`) keeps its original end-to-end tx_ts, and
re-stamping it would corrupt a forwarded v4 TCP checksum.
For an **encapsulated** frame it decodes the outer IP proto (4/41/47/97) and
tunnel header in-stream to find the *inner* test header's offset, registering
it before the deep csum/tx_ts beats so the MAC-CRC data path still reads a
stable lane. It also **finalizes the L4 checksum** and is L4-proto-aware: it adds
the four departure-stamp 16-bit words to the generator's partial checksum and
writes the result to the L4 csum field — for UDP at L4+6 (@60 non-encap, +4 VLAN,
or the inner offset for a tunnel) applying the RFC 768 `0→0xFFFF` rule; for TCP at
L4+16, and TCP does NOT apply the zero rule (0 is a valid TCP csum). It fixes up
{v6 UDP, v4 TCP, v6 TCP} (v4 UDP stays 0); the inner L4 proto is captured from the
inner IP header so the offsets/rules pick correctly under encap. The fixup is
gated on the *generator test frame* marker (not `magic_ok`), because for v4 TCP the
csum field at L4+16 streams out before the magic bytes. This one-pass fixup works because the csum field
leaves before the tx_ts field, so only the (SOF-latched) *new* stamp is
needed, never the old one. Which frames to rewrite is gated by a
"generator test frame" marker the egress arbiter raises (`sel_gen`),
carried as AXIS `tuser` through the MAC-TX CDC — so forwarded / injected
frames (including genuine IPv6/UDP DUT traffic) are never touched. That
`tuser` is consumed here; the MAC sees `m_tuser=0` (no tx-error).

**RX ingress wire-stamp.** `pw_ts_insert` stamps tx_timestamp with the
**TX SOF** time (latched at beat 0). For a symmetric, frame-size-independent
wire-to-wire latency the RX side must reference the **RX SOF** the same way, so
the board top runs a second `pw_ts_gray_cdc` per port (`u_rxtscdc`, dp_clk →
each MAC `sfp_rx_clk`) and latches the counter at each frame's RX SOF. That
64-bit stamp rides the RX async FIFO as extra `tuser` bits (`pw_mac_axis_cdc`
`RX_USER_W` widened 1→65: `{rx_wire_ts[63:0], fcs_err}`, the FCS/runt error kept
at bit 0 so the FIFO's bad-frame mask is unchanged) — so it stays glued to its
frame across the CDC. `pw_parser_axis` carries `rx_wire_ts` through its 3 stages
aligned with `key_valid_o`; the data plane delays it the same 4 cycles as the
key and feeds it to the RX checker as the "now" — so checker latency =
`rx_wire_ts − tx_timestamp` = **wire-to-wire**, free of the store-and-forward
FIFO + parser + classifier pipeline delay (frame-size independent; the two
Gray-CDC fixed offsets cancel). The same stamp is the servo-facing RX event time
in the punt metadata (RX_TS regs). The dp_clk→rx_clk crossing is constrained in
`xdc/phase3_cdc.xdc` exactly like the egress CDC (per-port `set_max_delay
-datapath_only` + `set_bus_skew`, TIMING-6/7 waived). On a single card the gain
is modest (loopback jitter is already ~0); the real payoff is cross-card one-way
latency, where the two cards share a time base via the J5 GPIO sync.

**Cross-card latency HW correction (per-flow `lat_correction`).** The two cards'
free-running counters differ by an inter-card offset (the J5 GPIO sync measures
it), so a raw cross-card latency `rx_wire_ts_B − tx_ts_A` is in the wrong
timebase (it even wraps negative). The RX checker takes a signed 64-bit
`lat_correction_i` and computes `lat = (rx_wire_ts + lat_correction) − tx_ts`, so
it accumulates the **true** one-way latency *per sample* — min/max/sum and the
histogram all bin the corrected value. This replaces the earlier SW read-time
single-offset correction, which left min/max/avg smeared by the ~1.6 ppm skew.
**Per-flow (Stage 2):** the data plane holds a `lat_corr_table[NUM_FLOWS]`
(written by the CSR window `0x1_0000 + slot*8`, atomic LO-stage/HI-commit). For
each classified TEST_RX event it looks up `corr[local_flow_id]` and — crucially,
to hold dp_clk timing — **registers it (with the key/wts/result) one extra cycle
(+5) before the checker**, so the 16:1 table mux is off the checker's
latency-calc cone (stage-0 was already +0.17 tight); the SAF/drop/punt consumers
stay at +4. Per-flow means one RX card can mix same-card flows (slot corr 0) with
cross-card flows from different TX cards (each slot its own offset) — lifting the
Stage-1 single-global-per-card restriction. The daemon servo re-writes cross-card
slots every `-S` ms (residual ≈ skew × period); same-card slots stay 0 →
bit-identical to the uncorrected path. The free-running counter itself is
**never** stepped (Gray-CDC safe); only this latency computation is disciplined.

## Top-level module hierarchy (original design sketch)

```
pwfpga_top
+-- pcie_endpoint                  PCIe Gen3 x8 Xilinx IP wrapper
|   +-- bar_csr                    AXI-Lite slave -> CSR fabric
|   +-- slow_path_rx_dma           (Phase 2)
|   +-- slow_path_tx_dma           (Phase 2)
|
+-- csr_fabric                     register decode, write-1-to-clear,
|                                  shadow / commit logic
|   +-- regfile_top
|   +-- classifier_table_window
|   +-- flow_table_window
|   +-- stats_snapshot_window
|   +-- histogram_window
|   +-- slow_path_ring_window
|
+-- timestamp_unit                 free-running 64-bit counter,
|                                  exposed at 0x0108/0x010c
|
+-- port[0]
|   +-- gty_wrapper                GTY quad, 10.3125 Gbps line
|   +-- mac_pcs_10gbaser           10GBASE-R MAC + PCS
|   +-- rx_pipeline
|   |   +-- parser
|   |   +-- classifier
|   |   +-- test_rx_checker
|   |   +-- punt_queue             slow-path RX FIFO (->PCIe)
|   |   +-- per_port_counters
|   |
|   +-- tx_pipeline
|   |   +-- flow_gen_array         N TX flow generators
|   |   +-- tx_arbiter             token-bucket + slow-path priority
|   |   +-- slow_path_tx_fifo      from PCIe
|   |   +-- per_port_tx_counters
|
+-- port[1]                        same as port[0]
|
+-- shared
    +-- flow_table_ram             RAM holding per-flow config / state
    +-- classifier_table_ram       RAM holding classifier rules
    +-- counters_ram               per-flow counter array
    +-- histogram_ram              per-flow latency histogram
```

## Module responsibilities

### pcie_endpoint / bar_csr

- Wrap the Xilinx PCIe Gen3 hard IP.
- Expose BAR0 as a 1 MB CSR space (AXI-Lite; 20 address bits. 64 KB before
  `CAP_WIDE_MAP`). `pw_csr_full` decodes the registers and fixed windows in the
  low 64 KB and the per-flow windows above it (`csr-map.md`); windows that
  decode a 16-bit offset (SPI, punt, inject) are gated to the low 64 KB so a
  write above it cannot alias onto them.
- Implement the read-latch behaviour for 64-bit counter pairs
  (`_low` read latches `_high`).
- No DMA in Phase 1. Phase 2 adds slow-path RX / TX DMA rings.

### csr_fabric

- Register decode and per-register access policy (`RW`, `R`, `W1C`, `W`).
- Stage / commit logic for the classifier and flow table windows.
- Drives `global_status`, snapshots `timestamp_unit` into the
  `timestamp_*` registers on read.

### timestamp_unit

- 64-bit free-running counter at the MAC clock (or a fixed shared
  reference).
- Used by `test_rx_checker` for ingress latency stamping and by
  `flow_gen` for egress `tx_timestamp` insertion.
- **Local to a single card.** Cross-card latency is meaningless until a
  future `CAP_HAS_TIMESTAMP_SYNC` capability is added.

### gty_wrapper / mac_pcs_10gbaser

- Bring up GTY transceivers for 10.3125 Gbps.
- Standard 10GBASE-R PCS / MAC.
- Expose link state, block-lock, RX fault to `port[N]_status`.
- Phase 1 deliverable: stable link over a DAC.

### SFP I2C management (`REG_SFP_I2C`)

- Per-cage open-drain 2-wire bus (SCL/SDA on C13/C14 for SFP0, D10/D11 for SFP1)
  brought out through board-top IOBUFs. No hardware I2C controller: the CSR
  exposes a drive-low bit + a synchronised pad-in bit per line, and software
  bit-bangs the protocol (reads are on-demand and low-rate). Pad inputs are
  2FF-synced into the CSR clock; the lines idle high via PULLUP.
- Used to read the SFP module EEPROM — identifier / vendor / part / bit-rate
  (0xA0 base ID) and, for DDM-capable optics, live DOM (temperature, Vcc, TX
  bias, TX/RX optical power at 0xA2). SW: `libpacketwyrm/sfp.{c,h}` + the
  `pw_sfp` tool. A passive DAC answers the ID page but has no optical DOM.
- The same bit-bang bus also **writes** the EEPROM (`pw_sfp_write` / `pw_sfp ...
  write`), single-byte with ACK-polling for the write cycle — no RTL change (the
  CSR is symmetric). Guarded (dry-run + read-back verify); writing 0x50 can
  re-code a module, so it's a deliberate lab operation. The SFF-8472 write
  password unlocks protected regions: `pw_sfp ... unlock <pw>` enters it, and
  `pw_sfp ... findpw [start] [end]` brute-forces it (range-bounded/resumable).
- Read is also exposed through the daemon: `sfp.info` RPC + `pktwyrm sfp` (see
  `rpc-protocol.md`) return identifier + DOM for each open card's module.

### Front-panel status LEDs

- `led_hb` = 1 Hz heartbeat (FPGA alive); `led[1]` = PCIe link up; per-cage
  `sfp_led[0..1]` = SFP link status (`!rx_status`).
- `led_r`/`led_g` (A13/A12, active-low bicolor) = **data-plane health**, NOT link
  (the SFP LEDs cover link). The data plane aggregates two dp_clk-domain levels:
  `err_sticky` (latched on any checker loss-event / RX FCS / **real** port drop —
  SAF overflow — since the last `stats_clear`; a classifier no-match counts as
  `rx_unmatched`, not a drop, and does NOT latch the LED) and `activity` (a
  retriggerable one-shot reloaded on each
  RX/TX frame). The board top 2FF-synchronises them + `pcie_link_up` into the
  100 MHz LED domain: red = up & error; green blink = up & clean & active; green
  solid = up & clean & idle; off = not up (red overrides green).

### rx_pipeline / parser

The parser must reach into at least:

- Ethernet header.
- 802.1Q VLAN (single tag).
- 802.1ad QinQ (optional, capability bit).
- ARP.
- IPv4 (and option skip / drop on options).
- IPv6 (fixed header; ND through IPv6 + ICMPv6).
- UDP, TCP.
- ICMP, ICMPv6.
- LLDP (ethertype 0x88cc).
- OSPF (IP protocol 89).
- BGP TCP destination port 179.
- IS-IS (optional, capability bit).
- LACP (optional).

Output: a flat "header descriptor" with all extracted fields plus a
"hit indicator" for the test header magic.

### classifier

The legacy priority-ordered linear `pw_classifier` (N×~600-bit parallel masked
key compare) is **retired** — it was the xcku3p route wall (~16 entries). It is
replaced by `pw_field_classifier` (see below), with structured high-count
TEST_RX on `pw_flowid_map`. Actions are unchanged: `DROP`, `TEST_RX`,
`PUNT_TO_HOST`, `MIRROR_TO_HOST`, `FORWARD_PORT`.

### hash_classifier (`pw_hash_classifier`)

- Header-keyed exact classification scaling to `NUM_FLOWS`, payload-agnostic
  (no test `flow_id`). Lifts the header-defined-flow cap from the field
  classifier's ~`NCMP` to the checker ceiling.
- Bucketed BRAM hash table — **1 read + `WAYS` compares**, not a NUM_FLOWS-way
  parallel match, so it routes: assemble a **wide** key — 11 field-aligned 32-bit
  words covering the full IPv4/IPv6 5-tuple + VLAN + ethertype — from the parser's
  canonical fields; AND the port's **index mask**; fold to 32 bits with **CRC-32**;
  bucket = `(k32 * (seed|1)) >> (32-log2 DEPTH)` (Dietzfelbinger multiply-shift);
  read every way of `mem[bucket]`; hit = any way `valid && ((stored_key ^
  frame_key) & entry_mask) == 0` (verify under the entry's own mask, so no
  misclassification — the hash only picks the bucket).
- **Masks.** Every entry stores its own 352-bit mask next to its key, so flows
  differ in which fields they match (one ignores the VLAN tag, another the
  source). The bucket has to be found before any entry is read, so it may depend
  only on bits every entry of the port keys on: the index mask is the AND of
  the port's entry masks (software computes it) and the unmasked frame key rides
  along the pipeline for the verify. Software refuses two entries of one port
  that a single frame could satisfy.
- **One table per port.** There always was an instance per port, but all were
  written alike, so a flow matched whichever port it arrived on. A commit now
  names the ports that take the entry, and each port has its own index mask and
  seed: a frame on the wrong port does not match, and one header may be
  different flows on different ports. `pw_flowid_map` is per port the same way.
  A flow received on several ports has an entry in each port's table; the
  checkers are per port too, so its counts and latency merge correctly but its
  sequence checks do not (each port sees gaps for the frames the other took).
  The statistics snapshot can be taken for a subset of the ports to read each
  port's share.
- The fold only compresses the key to the multiplier's width, and the seed only
  scales it, so two keys with the same fold share a bucket for every seed. It
  was a plain XOR of the words until `05cf63b`: differences in two fields
  cancelled (source `.1`/`.3` with destination port 1000/1002), and a
  configuration that numbered two fields together folded 32 flows onto a
  handful of values — or one — which the compiler could not place. CRC-32
  (reflected `0xEDB88320`, init/xorout all-ones = zlib `crc32` over the words as
  little-endian bytes) separates any keys that differ in a few bits. The RTL
  derives the 32 XOR rows at elaboration (`fold_rows()`), so the stage is 32
  reduction-XOR trees, not a 352-step serial chain.
- `WAYS` (entries per bucket, a power of two, default 1) is the knob for packing
  more flows in later: each way is one more entry RAM (the RAM is width-bound,
  about 10 RAMB36 per way per port with the entry mask -- arithmetic from the
  entry width, not measured) and one more 352-bit comparator, read at the
  same index in the same cycle, so the latency does not change; with `WAYS = 1`
  it is the direct-indexed table. `HASH_WAYS` is a board-top parameter next to
  `HASH_DEPTH`; the CSR window addresses `bucket * WAYS + way` and holds 128
  slots, so `DEPTH * WAYS <= 128` needs no map change. The host constants
  `PWFPGA_HASH_DEPTH` / `PWFPGA_HASH_WAYS` must match: the geometry register
  (`0x0028`, capability `HASH_GEOM`) lets the library refuse a mismatch.
- Latency 4:
  register stages split key→assemble→mask | →fold | →multiply→BRAM-address so
  no two of those land in one dp_clk cone (the fold+multiply→BRAM cone was the
  dp_clk-critical path); the data plane realigns the field + flow-id-map results
  to match.
- The global key mask (ANDed into hash input + verify) selects which bits
  participate; masking a field/bits lets a generator **modifier randomize** them
  while the flow still classifies. SW computes the identical hash + key + mask,
  builds the mask (relaxing modifier-randomized / match-narrowed bits), and
  searches a **seed** that places the masked keys at most `WAYS` to a bucket. The compiler
  routes `classify: header` flows here; the field classifier carries punt/
  forward. CSR: `PWFPGA_WIN_FC_HASH` @ 0x8_0000 + mask window @ 0x2F00 + seed reg.

### flowid_map (`pw_flowid_map`)

- Scalable TEST_RX classification: a test frame's parsed `test_flow_id`
  directly indexes a BRAM table (`PWFPGA_WIN_FLOWID_MAP` @ 0x0400) →
  `{valid, local_flow_id}`, gated by the parser's magic/`is_test`. No
  per-flow comparators, so the test-flow count scales with the BRAM
  (`MAP_DEPTH`) and the checker (`NUM_FLOWS`), not classifier routability.
- The data plane combines: a map hit overrides the classifier result with
  `TEST_RX @ mapped slot` (aligned to the classifier's latency); otherwise the
  classifier result stands. All consumers (checker / SAF / drop) use the
  combined `rx_eff`.
- Programmed before traffic via the CSR window (the compiler emits one entry
  per TEST_RX flow). Keying on the stable `flow_id` makes header-field modifiers
  irrelevant to RX classification. The high-count fast path for *structured*
  test frames — see `docs/design/generic-classifier.md`.

### field_classifier (`pw_field_classifier` + `pw_slice_match`)

Replaces the legacy `pw_classifier` (an N×~600-bit parallel masked-key compare
that hit the xcku3p route wall at ~16 entries) AND the interim slice classifier.
Two cheap, routable stages:

- **Comparators** (the cheap part): `NCMP` (12) *field comparators*, each a
  `{src,mask,value}` over a 32-bit lane selected from the parser's canonical
  fields (`pw_match_key_t`). The fields are already extracted + position-
  normalized by the parser, so a comparator is a mux-of-fixed-lanes + a masked
  compare — **no byte-mux over the raw frame**. A 128-bit IPv6 address is matched
  with 4 comparators over its 4 lanes. Plus `NUDF` (2) *UDF comparators*
  (`pw_slice_match`) over the raw inner-frame window for fields the parser
  doesn't name (DSCP/TTL/flow-label/TCP-flags/arbitrary bytes); bounded byte-mux
  (`SLICE_WIN` = 48). → NCMP+NUDF match bits.
- **Rules** (the scalable part): `NRULE` (32), each `{care, action, egress,
  local_flow_id, logical_if_id, prio, enable}`. A rule hits iff enabled & valid &
  `(cmatch & care) == care`; priority winner. Per-rule compare is only NCMP+NUDF
  bits, so NRULE scales far past the legacy ~16 wall. Latency 2.
- Handles every action the legacy classifier did (TEST_RX / PUNT / MIRROR /
  FORWARD / DROP). **Retiring the legacy 600-bit classifier frees the RX-region
  routing budget**, which is what lets the engine + the 32-flow data plane fit on
  the xcku3p. Payload-agnostic: a header-classified flow carries no dependency on
  the test `flow_id`.
- Data-plane precedence: flow-id **map > field classifier**. Programmed via
  `PWFPGA_WIN_FC_CMP` / `_UDF` / `_RULE` (0x2000); the compiler lowers
  `classify: header` test flows + punt + forward to comparators + rules, while
  structured high-count TEST_RX rides the map. See
  `docs/design/generic-classifier.md`.

### test_rx_checker

- Triggered on `TEST_RX` action.
- Counts `rx_frames` for **every** classified frame; sequence (loss/dup/ooo)
  and latency/jitter are derived only when the frame carries a test header
  (`is_test`). So a header-defined flow with arbitrary payload (slice-classified,
  no test header) still gets frame counts — loss is then the tx-vs-rx count
  difference — while structured test frames get full stats.
- Verifies the `pwfpga_test_hdr` magic.
- Tracks per-flow expected sequence, increments
  `lost / duplicate / out_of_order / late` counters. The stats snapshot exports
  the **last received** sequence (not the internal `expected_seq`) at flow-stats
  offset 32 — hence `struct pw_flow_stats.last_sequence` in SW/JSON.
- Computes `rx_timestamp - tx_timestamp` (both from this card's
  `timestamp_unit`) and updates min / max / sum / sample_count plus
  the histogram bin.
- Per-flow IPDV jitter (RFC-3393): tracks the previous sample's latency
  and accumulates `|latency[n] - latency[n-1]|` into jitter min / max /
  sum (the first sample of a flow only seeds `prev_latency`). Surfaces in
  the flow stats block at jitter_min@104 / jitter_max@108 / jitter_sum@112.
- Cross-card flows are corrected per sample in hardware: the checker computes
  `lat = (rx_wire_ts + lat_correction) - tx_ts`, where the daemon servo keeps
  `lat_correction` at the inter-card offset (J5 GPIO sync). So min/max/sum and
  the histogram hold the true one-way latency for cross-card too; the daemon
  reports `latency_valid = true` with `latency_method = "gpio-corrected"`
  (same-card runs with `lat_correction = 0`). See the "Cross-card latency HW
  correction" note above.

### punt_queue

- Slow-path RX FIFO from RX pipeline to PCIe.
- Per-packet metadata: `logical_if_id`, ingress `local_port_id`,
  ingress timestamp (low 32 bits), action source.
- Backpressures into the RX pipeline only after dropping per the
  classifier's overflow policy (initial: drop and bump
  `punt_drop_counter`).

> **As-built (Phase 3):** implemented as `pw_punt_rx_window` — the punt
> AXIS (PUNT/MIRROR frames from the SAF, which carries `logical_if_id` +
> ingress port as metadata) drains into a single-frame buffer the host
> polls over the CSR BAR (`PWFPGA_WIN_PUNT_RX`); no DMA. `byte_len`,
> `ingress_port`, `logical_if_id`, the frame words and an `overflow` flag
> are exposed; `bar_slow_path_rx` drains it. See `docs/design/csr-map.md`.

### flow_gen_array / tx_arbiter

- N parallel flow generators, each reading one row of the flow table.
- Per-flow token-bucket rate limit (bps and pps).
- Per-port aggregate token bucket on top.
- Slow-path TX FIFO is mixed in at high priority (subject to its own
  rate limit so it cannot starve test traffic either).
- Generators inject the `pwfpga_test_hdr` if `insert_sequence` /
  `insert_timestamp` are set.
- Strict respect of minimum IFG; cannot generate runt frames.

### per_port_counters / counters_ram / histogram_ram

- Per-port counters live next to the MAC.
- Per-flow counters + histogram bins live in BRAM, addressed by
  `local_flow_id`.
- Snapshot to a shadow region on `stats_snapshot_trigger` so the host
  reads a consistent set of counters.

## Build / project layout

`fpga/as02mc04/` contains:

```
fpga/as02mc04/
+-- project.tcl              Vivado project create script
+-- xdc/
|   +-- timing.xdc
|   +-- pinout.xdc
|   +-- physical.xdc
+-- ip/                      Xilinx IP wrappers (GTY, PCIe, MAC)
+-- src/                     board-support RTL (clocking, reset, LEDs)
+-- bd/                      block design (if used)
+-- constraints/             non-pin constraints
+-- README.md
```

Shared, board-agnostic RTL (parser, classifier, flow_gen, csr_fabric,
test_rx_checker) lives in `rtl/` and is included by the AS02MC04
project. Future 25G or alternate boards reuse the same `rtl/`.
