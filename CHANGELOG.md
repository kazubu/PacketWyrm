# Changelog

All notable changes to PacketWyrm. The project is in active
pre-release development; this file is updated per development
push and is the source of truth for "what's working today".

For where work is going next, see `NEXT-STEPS.md`.

## Unreleased

### Added (RX classification: per-flow masks, per port, several RX ports)

**Bitstream and host software change together. Measured and validated on
hardware** as `6702742` (build_id `0x6b2048a9`, capabilities `0x1FAD`); same
tool and flow as `1cf8288`, post-route, one run:

| | `1cf8288` | `6702742` |
|---|---:|---:|
| total CLB LUT | 104,234 (64.06%) | 105,855 (65.05%) |
| total FF | 87,507 | 89,326 |
| block RAM tiles / DSP | 281 / 10 | 301 / 10 |
| WNS / WHS | +0.247 / +0.010 ns | +0.073 / +0.010 ns |
| `pw_hash_classifier`, each: LUT / FF / block RAM | 1,431 / 985 / 10 | 1,653 / 1,310 / 20 |
| `pw_csr_full`: LUT / FF | 9,036 / 11,443 | 9,560 / 12,620 |

Timing is met. The three worst paths are inside the XDMA IP (+0.073 ns); the
worst path that touches a hash classifier is the per-port seed register to the
entry RAM's address (+0.294 ns; `1cf8288` +0.752), the worst inside the module
+0.769 ns.

On hardware (the two ports joined through a transparent bridge):

- **Previous host software on the new bitstream:** 128-flow map and the
  `classify: header` examples (24 / 4 / 3 / 128 flows) all tx = rx.
- **Regression with the new host software:** 128-flow map `test start` tx = rx
  on every flow, `flow stats`, 200 re-commits with 4 / 32 / 128 flows, 60
  statistics clears -- no loss, duplicate or reordering.
- **Per-flow masks:** three header flows on one port (`vlan: 0`;
  `udp_src: 0, ipv4_src: 0`; none) all tx = rx.
- **Per port:** the same header as two flows, one per direction, loads and both
  run tx = rx; a flow whose `rx_global_port` names the wrong port receives 0 of
  about 1.95 M frames (map and header).
- **Several RX ports:** `rx_global_ports: [1, 0]` shows the total and a line per
  port (1,953,278 on one, 0 on the other); after stop the shares add up to the
  total in frames, bytes and samples; `test run` passes it without the sequence
  check. The GUI shows the per-port lines, and its flow editor wrote a flow
  with `rx` `1,0` and the three new masks to the card.
- **New host software on the old bitstream (`1cf8288`):** `classify: header` is
  refused with the reason, `classify: map` configurations run.

- **`match:` masks for VLAN, source port and source address.** A
  `classify: header` flow can leave fields out of its RX key with
  `match: { vlan: <mask>, udp_src: <mask>, ipv4_src: <mask> }`, next to the
  existing `udp_dst` / `ipv4_dst` / IPv6 prefixes (1 = bit must match, 0 =
  ignored). `vlan: 0` lets a header-classified flow be recognised after a routed
  path that changes or strips the tag; before, the key always carried the
  sender's VLAN id, so only `classify: map` worked there. Refused on a
  `classify: map` flow, where they would do nothing.
- **The masks are per flow.** Every hash table entry stores its own key mask
  and hits when (frame key ^ stored key) & mask == 0. Before, one mask per card
  applied to every header-classified flow, so one flow's `match:` or modifier
  took the field away from all of them. The bucket still has to be found before
  an entry is read, so only the fields ALL header flows of a port match pick
  it; flows that then differ only in a field another flow ignores share a
  bucket, and more than two of them are refused at load. The entry RAM doubles
  in width (+20 block RAM tiles, measured).
- **RX classification is per port.** The flow-id map and the hash table had one
  instance per port, all written alike, so a flow was counted on whichever port
  its frames arrived. An entry is now written only to the port(s) of the flow's
  `rx_global_port`: a frame on another port does not match (and shows as loss),
  and the same header may be different flows on different ports. Each port has
  its own hash index mask and seed.
- **`rx_global_ports: [..]`** lists several RX ports of one card for a flow
  that may arrive on any of them (ECMP / LAG). `flow.stats` reports the totals
  as before plus `rx_ports` with each port's frames, bytes and latency, and
  `pktwyrm flow stats` prints a line per port. The RX checker keeps its sequence
  state per port, so for such a flow lost / duplicate / out-of-order are not
  meaningful (`seq_checks_valid: false`, shown as `-`; `test run` passes it when
  it arrives). The per-port figures are read from snapshots taken just before
  the total's.
- **Web GUI.** The flow editor's rx field takes one port or a list (`1,0` ->
  `rx_global_ports`), and the match section has the three new masks. The
  dashboard's flow table adds a line per RX port under a flow received on
  several, shows `—` for its lost / dup / reorder and keeps those counters out
  of the health verdict, the totals and the event log. `flows` reports
  `rx_global_ports`.
- Registers: entry mask staging at `0x2F40`, per-port index mask + seed at
  `0x2C00`, port bits `[27:24]` in the map / hash entry words, statistics port
  select at `0x011C`; capabilities `HASH_EMASK` (bit 11) and `RX_PER_PORT`
  (bit 12), `0x1FAD` in all. Software from before the change keeps working on
  the new bitstream (an entry without a staged mask takes the index mask, an
  entry without port bits goes to every port). The new host software programs
  `classify: map` flows on an older bitstream as before and refuses
  `classify: header` flows there.
- Tests: `sim_hclass` (entry masks), `sim_dpa` (an entry on one port only, the
  same key on two ports, a flow on both ports with each port's share),
  `tb_csr_full` (staging, port bits, per-port mask / seed, port select), unit
  tests `header_classify_match_fields` and `rx_per_port`, e2e (a flow on two
  ports). The GUI's YAML emit was exercised under node and the dashboard
  opened in a browser against the fake backend (a flow on two ports: the total,
  a line per port, `—` for the sequence counters, no console errors); the flow
  editor's new fields were exercised on hardware (above).

### Fixed (`pktwyrm test run`: background flows)

- `pktwyrm test run` printed `FAIL (no rx)` for a background (TX-only) flow and
  returned a failing exit code, e.g. with `configs/examples/phase3-clsmask.yaml`.
  Such a flow has no RX checker, so its `rx_frames` is 0 by design; the CLI took
  it for a measured flow because `flow.stats` reports `rx_frames` and
  `rx_card_id` for it as well. `flow.stats` now reports `background` per flow
  and the CLI shows those flows as `-- (tx-only)` and leaves them out of the
  verdict. Host software only; `make -C sw e2e` covers it. **Run on hardware**
  (`282fb04`, card at `1cf8288`): the three flows of `phase3-clsmask.yaml` give
  PASS / PASS / `-- (tx-only)`, "PASS: 2 measured flow(s), 0 failed", exit
  code 0; the background flow sent 2,441,608 frames in 10 s.
- **`firmware update --boot`, bridge fallback run on hardware.** With the first
  re-enumeration made to fail (the card's PCI node removed repeatedly during the
  reload), the tool went on to "re-enumerating through its upstream bridge",
  the bridge window was reassigned, BAR 0 (1 MB) and BAR 1 (64 KB) were
  assigned and the card reopened. Not reproduced: a bridge window that is
  really too small for the BARs. A normal run re-enumerates without the
  fallback.

### Changed (generator: scan finds its next slot a block at a time)

`pw_flow_gen_multi` found the next slot of its port across all `NUM_SLOTS` in
one cycle (a rotating priority search). It now searches one block of eight
slots per cycle and goes straight to the next block that holds a slot of the
port, so the scan period is still the number of flows on the port.

**Measured and validated on hardware** as `1cf8288` (build_id `0x6b191520`);
same tool and flow for all three, post-route, one run each. `165c397` is the
first version, in which a block without a slot of the port cost a scan cycle:

| | `5ac9b8d` | `165c397` | `1cf8288` |
|---|---:|---:|---:|
| total CLB LUT | 106,630 (65.53%) | 104,291 (64.09%) | 104,234 (64.06%) |
| total FF | 87,474 | 87,482 | 87,507 |
| block RAM tiles / DSP | 281 / 10 | 281 / 10 | 281 / 10 |
| WNS / WHS | +0.147 / +0.010 ns | +0.095 / +0.010 ns | +0.247 / +0.010 ns |
| generator LUT, port 0 / 1 | 11,690 / 11,967 | 10,737 / 10,686 | 10,576 / 10,830 |
| generator FF, port 0 / 1 | 4,889 / 4,924 | 4,895 / 4,934 | 4,935 / 4,912 |
| scan search, LUT cells, port 0 / 1 | 1,472 / 1,517 | 79 / 71 | 204 / 190 |

Timing is met; WNS is set outside the generators (receive parser 1), the
generators' worst path has +0.358 ns (`pick_q` → `paylen_l`).

| On hardware | `5ac9b8d` | `165c397` | `1cf8288` |
|---|---|---|---|
| 64 flows × 2 ports at 80% load, shortfall | −0.422 .. −0.831% | −0.463 .. −1.087% | −0.421 .. −0.831% |
| ... port averages | −0.600 / −0.602% | −0.701 / −0.699% | −0.600 / −0.601% |
| 128-flow map, port 1 at 80% | −0.423 .. −0.828% | −0.466 .. −1.085% | −0.425 .. −0.831% |
| one 128-byte flow at 450 k / 1 M / 5 M pps | — / 1,000,000.01 / — | 449,999.98 / 999,999.998 / 5,000,000.01 | 450,000.010 / 999,999.991 / 5,000,000.018 |
| `burst_size` 1 / 4 / 16 behind 1518-byte traffic, longest run | 1 / 4 / 16 | 1 / 4 / 16 (30 captures for 16) | 1 / 4 / 16 (10 captures for 16) |

The `165c397` shortfall is the scan period: with 64 flows per port its scan
took 72 cycles instead of 64. With `1cf8288`: `test start` tx = rx on every
flow (128-flow map, 32 flows, one flow at line rate), 2,000 re-commits with 4 /
32 / 128 flows, 60 statistics clears and two soft resets pass with no loss,
duplicate or reordering.

`sim_sched` has a scenario for the shortfall (64 flows of mixed length and rate
in half the table, 80% load, burst 1): worst flow 1.73% with `5ac9b8d`, 1.76%
with `165c397`, 1.73% with `1cf8288` (frames 53,372 / 53,362 / 53,372 of 53,777
nominal); the check fails above 1.74%.

`sim_sched` also changed two checks. The burst check compares the longest run
with what a full bucket allows (`burst_size` frames, the allowance, and what
accrues during the run; 17 for `burst_size: 16` at 450 kpps of 128-byte frames)
instead of with `burst_size`. In simulation `165c397` and `1cf8288` show a run
of 17 there, from the same full bucket from which `5ac9b8d` sends 1 + 16 with
another flow's frame in between; on hardware no run of 17 was seen in 40
captures. The single-flow frame count is taken from the first frame, whose time
is bounded separately.

**Tried and not adopted** (simulation only, nothing synthesized): tying each
slot to two of the 16 per-cycle units by slot number, which would shrink the
eligibility decode. Results equal in every existing scenario, but four fast
flows 8 slots apart then share two units and ran 39.5% under nominal (3.5% with
any unit for any slot). `sim_sched` now runs the fast + slow scenarios with the
fast flows 8 slots apart as well. Fewer units (`HOT` 12 / 8 instead of 16) were
measured too: worst-flow shortfall in the 80% load scenario 1.82% / 1.97%
against 1.73%; `HOT` stays 16.

### Changed (generator: finer rate step, configured rate for `burst_size: 1`)

**Measured and validated on hardware** as `5ac9b8d` (build_id `0x6b18afcf`),
bitstream and host software replaced together; same tool and flow, post-route,
one run:

| | `16f1e58` | `5ac9b8d` |
|---|---:|---:|
| total CLB LUT | 110,189 (67.72%) | 106,630 (65.53%) |
| total FF | 86,512 | 87,474 |
| block RAM tiles / DSP | 281 / 10 | 281 / 10 |
| WNS / WHS | +0.147 / +0.010 ns | +0.147 / +0.010 ns |
| generator LUT, port 0 / 1 | 14,280 / 13,199 | 11,690 / 11,967 |
| generator FF, port 0 / 1 | 4,388 / 4,376 | 4,889 / 4,924 |

Timing is met; WNS is set outside the generators (flow-table staging RAM →
`desc_acc`), the generators' worst path has +0.413 ns (`s2_r` → `ready`).

| On hardware | `16f1e58` + previous host | `5ac9b8d` |
|---|---|---|
| one 128 B flow, 1,000,000 / 100,000 / 10,000 frames/s configured | 964,506.16 / 99,649.26 / 9,998.72 | 1,000,000.01 / 100,000.05 / 10,000.01 |
| same, 1,000 / 100 / 10 frames/s | 1,005.77 / 93.15 / 18.60 | 999.99 / 100.00 / 10.00 |
| same, 1 frame/s | refused | 1.02 (warned: one rate step is 74.5 bit/s) |
| 74 B / 1518 B at 1–200 frames/s | refused or up to +57 % off | within one frame of the configured count |
| 32 flows, 50–205 Mbit/s: difference from configured | −0.131%..−0.006% | −0.062%..−0.017% |
| 32 flows given in frames/s | −0.647%..+2.489% | −0.025%..−0.0001% |
| swept `rate_bps` / `rate_pps` flows | −0.122%..+0.053% | −0.007%..+0.002% |
| 128 flows (map), 64 on a port at 80 % load | −0.834%..+0.020% | −0.827%..−0.008% |
| frames back to back, `burst_size` 1 / 4 / 16 | 1 / 4 / 16 | 1 / 4 / 16 |
| shortest interval, `burst_size` 1 behind other traffic | 335 ticks | 326 ticks |
| `test start`: flows with rx ≠ tx (128 map / 32 / line rate) | 2–9 / 0–3 / rx = tx + 77 | none / none / none |

No flow exceeds its configured rate by 0.1 % in any test. Line rate
(14.2045 Mpps at 64 B), latency, stop / restart, 2,000 re-commits, soft
resets, clears, the pattern matrix (through the daemon and byte for byte) and
6-minute soaks at 32 and 128 flows are unchanged, all with tx = rx and no loss
/ duplicate / reorder. Old bitstream with the new host software is refused
with the `RATE_Q24` diagnostic.

Not improved: with 64 flows sharing a port at 80 % load, most of them still
run 0.5–0.8 % under their rate. A `burst_size: 1` flow there often waits for
the port longer than the allowance covers (128 cycles of its accrual, about
5 % of a frame for these flows), and what accrues beyond that is still
dropped.

**Needs a new bitstream and the matching host software together.** Phase 3
capabilities are now `0x7AD` (new bit 10, `CAP_RATE_Q24`): the flow row's token
rate is Q8.24 bytes per cycle instead of Q16.16. The library refuses to program
flows into a bitstream without the bit (it would read the rates 256 times too
high); an older library on this bitstream would program rates 256 times too
low and is not caught.

- **Rate step 74.5 bit/s** (was 19,074 bit/s). 1 frame/s of 74 B is now 8
  units (0.7 % off, no warning) where it could not be sent at all; the "rate
  too low" refusal and the 1 % warning remain, at the new step.
- **A `burst_size: 1` flow now runs at its configured rate.** Its bucket was
  exactly one frame deep, so whatever accrued between "bucket full" and the
  launch (the few cycles of the launch pipeline, the wait for the port) was
  dropped: on hardware 964,500 frames/s for 1,000,000 configured, and −0.1 % to
  −0.8 % per flow with many flows. Every bucket is now cap plus an allowance of
  one scan period of accrual (rate × number of flow slots), at most half a
  frame. In simulation a single flow's launch intervals are the nominal period
  rounded down or up for every rate tried (24,471 intervals), where the
  previous scheduler sent 5,073 of 24,545 nominal frames fewer; 8 flows at 50 %
  load send 7,320 of 7,320 nominal frames (previously 7,288).
- **What this changes on the wire:** rate-limited flows send slightly more
  frames than before (the configured number). After a flow has waited for the
  port its next frame can follow up to the allowance early; the number of
  frames sent back to back stays within `burst_size` (checked: 1 / 4 / 16).
- The slot that launched last now stays primed in the pick pipeline between
  its frames, not only during them: a flow whose period is a few cycles longer
  than its frame used to alternate early and late launches.
- Generator logic trimmed where behaviour is unaffected: a unit's "holds a
  frame" test and its launch deduction use only the 17 integer bits of the
  41-bit level (a frame's cost is whole bytes), the accrual has one clamp
  comparison instead of two, and units no longer look their row up among all
  slots every cycle (a unit whose row went away is dropped at its next launch
  decision). What this saves is not known until it is synthesized; the token
  values themselves grew from 33 to 41 bits with this change.
- `sim_sched`: the single-flow check is now "every interval is the nominal
  period rounded down or up, frame count nominal" instead of "identical to the
  previous scheduler". `sim_equiv` no longer compares per-flow frame counts
  (contents only).

### Changed (`test start` clears before it starts; oversize request message)

Host software only. **Not run on hardware.**

- `test start` now primes the latency correction and clears the statistics
  **before** enabling the generators, instead of after. With the old order the
  frames sent before the clear and received after it were counted on the
  receive side only (rx = tx + 1 per such frame; rx = tx + 77 for one flow at
  line rate). If flows are already running when `test start` is issued it is
  still a clear under traffic.
- `pktwyrm` no longer sends a request larger than the daemon accepts (1 MB) and
  says so, instead of reporting a dropped connection.

### Changed (statistics clear takes one cycle on the receive side too)

No register, capability or host change. **Measured and validated on hardware**
as `16f1e58` (build_id `0x6b182168`), same tool and flow, post-route, one run:

| | `8da17a8` | `16f1e58` |
|---|---:|---:|
| total CLB LUT | 106,313 (65.33%) | 110,189 (67.72%) |
| total FF | 86,008 | 86,512 |
| block RAM tiles / DSP | 281 / 10 | 281 / 10 |
| WNS / WHS | +0.139 / +0.011 ns | +0.147 / +0.010 ns |
| checker 0 / 1 LUT | 2,712 / 2,209 | 4,394 / 4,501 |
| checker 0 / 1 FF | 1,900 / 1,912 | 2,047 / 2,046 |
| histogram LUT (logic + RAM) / FF | 109 / 50 | 523 / 168 |

Timing is met; WNS is set by the PCIe IP. The checker's worst path has +0.871
ns (was +1.179), `blank` → `rec2` +1.75 ns, the snapshot port's blank flag
+0.937 ns. The cost is about 1,700–2,300 LUT per checker (the 801-bit record
now passes a blank select on both read paths).

On hardware, 128-flow image:

| Clear under traffic | `8da17a8` | `16f1e58` |
|---|---|---|
| 4 flows, clear while running, 24 runs: flows at tx = rx + 1 | in 5–7 runs of 24 | none |
| same: flows at rx = tx + 1 | none | 66 of 96 (expected: sent before, received after) |
| same: histogram total − rx | −11 where the difference showed | 0 for all 96 |
| `test start`, 128 flows: histogram total below rx | 62 flows by 1 | none |
| `test start`, 32 flows (two configurations) | all 32 by 1–2; 24 by 1 | none |
| `test start`, one 74 B flow at line rate | 157 below; rx = tx + 67 | 0; rx = tx + 77 |
| clear while stopped, 8 runs | tx = rx | tx = rx, histogram total = rx |

The full regression was then run on this image with the main host software
(`a3cb97d`): pattern matrix through the daemon (293 flows) and byte for byte
(46,880 frames), the sample configurations, 6-minute soaks at 32 and 128
flows, and a 2-hour soak at 128 flows (69,811,279,455 frames, tx = rx on all
128 flows, no loss / duplicate / reorder, histogram totals equal to the
received counts) -- no mismatch. Two points raised earlier are settled: the
`unmatched` frames seen with `test start` are frames the host sends through
its TAP interfaces shortly after the daemon starts (none without them, and the
same on the previous image), and the latency minimum reads 30 or 31 ticks on
both images from one reload to the next. With the counters of the 2-hour soak
the all-flows statistics reply is 66,592 bytes and reads through every path
(the 1 MB IPC limit, above).

After a reset, a soft reset, ten clears in a row or a clear while stopped,
all 128 records and all 2,048 buckets read empty (min latency / jitter min raw
`0xffffffff`, as before). After a clear, running 4 of 128 flows counts those 4
only, and a bucket that held counts before the clear and was not hit since
reads 0. Injected duplicate / reorder / loss counts, latency correction, stop /
restart, 200 re-commits, soft resets and 20-second runs at 128 flows (map and
header), 32 flows saturated and 64 B line rate are unchanged. Latency minimum
read 31 ticks where the same night's `8da17a8` run read 30; both images show
30 and 31 from one reload to the next. Not run on this image: the pattern
matrix (through the daemon and byte for byte) and a soak -- transmission was
kept to 60 seconds at a time because of the FPGA temperature.

- The RX checker and the latency histogram no longer blank their RAMs with a
  walk that drops arriving events (129 and 2,048 cycles at 128 flows). A clear
  marks every flow blank in one cycle; a blank flow reads as cleared until its
  next event. Only what is mid-update or pending in the cycle of the clear is
  void. This is the cause found for "clear under traffic leaves a flow at
  tx = rx + 1" and for histogram totals below the frame count after
  `test start` (below, "128 flows").
- Still expected after a clear under traffic: a frame sent before the clear
  and received after it counts on the receive side only (rx = tx + 1).
- `tb_lat_histogram` now fails the build on a failed check.
### Changed (generator rates: swept `rate_bps`, rounding, low rates)

Host software only; no bitstream change. **Validated on hardware** as
`1a51dee` on the `8da17a8` bitstream: swept `rate_bps` flows within ±0.07% of
the configured bit rate (were +34%..+679%), a 35-flow mix within
−0.54%..+0.06% (was up to +1,200%), swept `rate_pps` unchanged, low rates
refused or warned as below with the warned frames per second matching the
measured ones to 0.03, and the regression set (line rate, 32 / 128 flows,
pattern matrix byte for byte) unchanged.

- **A length sweep with `rate_bps` now sends `rate_bps`.** The token bucket
  charges every frame the minimum length, so such a flow sent `rate_bps / (8 ×
  minimum length)` frames per second -- on hardware a 130–1518 B sweep
  configured for 45 Mbit/s sent 285.1 Mbit/s. The compiler now scales the
  refill by the sweep's mean length. **Existing configurations that combine
  `rate_bps` with `frame_len_min/max/step` will send fewer frames than
  before.** `rate_pps` flows and fixed-length flows are unchanged in meaning.
- **Rates are rounded to the nearest generator step instead of truncated.** The
  step is 19,074 bit/s (one Q16.16 byte-per-cycle unit). A flow's rate is now
  within half a step of the configured one; compared with before it is either
  unchanged or one whole step higher, e.g. 50 frames/s of 74 B was 32.19 and
  is now 64.4 frames/s on the wire (2 units instead of 1).
- **A rate that rounds to zero is refused** with "rate too low" and the
  smallest rate; such a flow used to load silently and send nothing (on
  hardware: 1–30 frames/s of 74 B).
- **A rate more than 1 % off is reported**: `pktwyrm load` prints a warning
  with the frames per second the flow will really send, `config.load` returns
  it in a new `warnings` list, and the daemon logs it.
- The step itself is unchanged; a finer one needs a wider rate in the
  generator (a bitstream change).
- **`flow stats` for all flows works with 128 flows again.** The reply is about
  600 bytes per flow and grows with the counters; on a 128-flow card it passed
  the 64 KB IPC frame limit during a soak and the CLI failed with "the daemon
  closed the connection or sent a malformed reply" (single-flow reads and
  `/metrics` kept working). The limit (`PW_IPC_FRAME_MAX`, also what the
  gateway relays) is now 1 MB. Covered by an e2e check with 200 flows (a 92 KB
  reply) that fails with the old limit. On hardware (`bf2cf9d`) the 128-flow
  reply reads through the CLI, the gateway and the GUI's HTTP path with
  counters at zero (59,951 bytes), and with the counters of a 2-hour soak
  (66,592 bytes, above the old limit).

### Flow scaling: commit ids used below

The four sections that follow (128 flows, scheduling descriptors in RAM,
scheduler state in RAM, 1 MB register map) quote commit ids of the development
builds that were measured and put on hardware. Those commits are not in this
history; the bitstreams carry their git ids. They correspond to this history as
follows (identical `rtl/` and `fpga/` trees):

| Development build | build_id | Commit here |
|---|---|---|
| `c3ada23` (1 MB map, 32 flows) | `0x6b15768e` | `8c726c0` |
| `46c52d2` (scheduler in RAM, 32 flows) | `0x6b159bc6` | `c27f760` |
| `8da17a8` (128 flows) | `0x6b166d31` | `32e97b4` |

`8f074d4`, `8a573a0` (earlier forms of the scheduler), `c0747d2` (scheduling
descriptors in RAM, 32 flows, build only) and `84b77cc` (128 flows before the
sequence-RAM write was registered) have no counterpart here: `79ed91a` is
`c0747d2` plus that registered write and was not built on its own.

### Changed (128 flows)

Last step of scaling the flow count: **the phase-3 bitstream now has 128 flow
slots** (generator and checker; `num_local_flows` = 128). **Measured and
validated on hardware** as `84b77cc` (build_id `0x6b161c3f`), with the 32-flow
step before it (`c0747d2`, build only) for comparison; same tool and flow,
post-route, one run each:

| | `46c52d2` (32) | `c0747d2` (32) | `84b77cc` (128) |
|---|---:|---:|---:|
| total CLB LUT | 93,818 (57.66%) | 89,854 (55.22%) | 105,494 (64.83%) |
| total FF | 89,376 | 83,249 | 85,866 |
| block RAM tiles | 199.5 | 199.5 | 281 (78.06%) |
| WNS | +0.060 ns | +0.134 ns | +0.013 ns |
| flow table LUT / FF | 4,777 / 5,452 | 1,792 / 1,423 | 3,422 / 2,188 |
| flow table RAMB36 | 42 | 42 | 113 |
| generator LUT, port 0 / 1 | 7,718 / 7,553 | 7,535 / 7,523 | 13,251 / 13,363 |
| generator FF, port 0 / 1 | 3,586 / 3,566 | 3,538 / 3,539 | 4,288 / 4,319 |
| hash classifier RAMB36 (each of 2) | 5 | 5 | 10 |

(LUT counts include LUTs used as RAM.) Going from 32 to 128 flows costs about
15,600 LUT and 81.5 block RAM tiles; the block RAM is mostly the two template
banks per flow in the flow table. Timing is met with +0.013 ns, on generator 0
`pick_qq` → the `sl_mem` write enable; that write is registered in the commit
after it. That version (`8da17a8`, build_id `0x6b166d31`) is **measured and on
hardware**: WNS +0.139 ns (flow-table staging RAM → `beat_acc`), the `sl_mem`
write enable has +2.4 ns or more, total LUT 106,313 (65.33%), FF 86,008, 281
block RAM tiles. With it `flow_commit()` takes 255–306 µs again, the matrix
flow that had lost its first frames reads from the first frame, and rates,
bursts, line rate and the 128-flow tests match `84b77cc` (no flow more than
100 ppm slower).

**Clearing statistics under traffic leaves one flow at tx = rx + 1** in some
runs. Seen in the 2,000 re-commit test, it turned out to be independent of
re-commits and of `8da17a8`: all four combinations of the `84b77cc` / `8da17a8`
bitstream and library show it (5–13 of 24 runs each, always one flow, always by
one, always in this direction), it appears with zero re-commits (7 of 24), and
never when the clear is issued while the flows are stopped (0 of 24 with 2,000
re-commits on either bitstream; 0 of 4 each with 32-flow and 128-flow
configurations on `8da17a8`). Once present the difference does not grow. In the RTL the
transmit counters clear in the cycle of the clear, while the RX checker walks
its record RAM (`NUM_FLOWS` + 1 cycles) and drops events during the walk, and
the latency histogram does the same over `NUM_FLOWS` × 16 cycles: at 128 flows
that is 129 and 2,048 cycles (0.83 and 13 µs), four times the 32-flow windows.
That matches the direction (a frame counted by the generator, its arrival
dropped), the histogram total falling further short than the frame count, and
the direction having been the opposite (rx = tx + 1, a frame sent before the
clear and received after it) on 32-flow images; it has not been confirmed by
an experiment that changes the walk. **Not changed here.**

Observed and not changed:

- The shortest interval of a `burst_size: 1` flow after waiting for the port is
  335 ticks (352 with 32 slots): the kept-token allowance is one scan period,
  which is now up to 128 cycles.
- With `test start`, histogram totals fall short of the received count by one
  or two frames in many flows (60 of 128; all 32 of a 32-flow configuration,
  so not a consequence of 128 flows); with `flow start` all match. `test
  start` clears statistics after generation has begun.

One regression test failed and is addressed below: a byte-for-byte matrix flow
(`ip-sweep-60-1518-131`) lost its first 8–9 frames to the reading tool, which
starts reading when `flow_commit()` returns. That call took 469–893 µs instead
of 269–280 µs because the wait after a commit had been raised to a fixed
400 µs. Frame contents matched; at 1/25 of the rate nothing was lost.

**Needs a new bitstream and the matching host software together** for
`classify: header` flows: the hash exact table is now 512 buckets × 2 entries
(was 128 × 1) so that 128 header-classified flows can be placed, and the
library refuses to program header-classified flows into a bitstream that
reports another geometry (register `0x0028`). Capabilities are unchanged
(`0x3AD`); `classify: map` flows and everything else work across the two.

- Board top: `NUM_FLOWS` 32 → 128, `HASH_DEPTH` / `HASH_WAYS` 128 / 1 → 512 / 2.
- Host: hash geometry constants follow. The wait after a flow commit is now
  the commit walk of the card's row count plus half (128 rows: about 215 µs)
  instead of a fixed time.
- Unit test: 128 header-classified flows of three numbering shapes are placed,
  each in its own table slot.

### Changed (scheduling descriptors and latency correction in RAM)

Third step of scaling the flow count (count still 32). **Not synthesized and
not on hardware yet** — no resource, timing or hardware numbers exist for this
change. No register, capability or host change.

- The flow table's per-slot scheduling descriptors (131 flip-flops per slot)
  are a distributed RAM with two read ports per generator; only each slot's
  valid bit and egress port stay in flip-flops. The generators read them at
  the scan position and the picked slot and take one "mine" bit per slot.
- The per-flow latency-correction table is a RAM too; a per-slot flag makes a
  slot read 0 from reset until it is written, as the reset-to-zero registers
  did.

### Changed (generator: scheduler state in RAM)

Second step of scaling the flow count past 32 (count still 32). No register or
capability change. The first build (`8f074d4`) missed timing (WNS −0.209 ns) and
was not flashed. The restructured one (`8a573a0`, build_id `0x6b158d2b`) meets
timing (WNS +0.198 ns, set by the PCIe IP) and was validated on hardware; at 32
flows it uses more LUTs than before (total 94,175 vs 89,691) and fewer FF. On
hardware it showed one defect — `burst_size` + 1 frames back to back after a
flow had waited for the port — fixed by tying the kept-token allowance to the
scan period. The fixed version (`46c52d2`, build_id `0x6b159bc6`) **meets
timing (WNS +0.060 ns) and is validated on hardware**: runs of 1 / 3 / 16 for
`burst_size` 1 / 4 / 16 and a 352-tick minimum interval, both as before the
change; total LUT 93,818, FF 89,376. Numbers and the hardware comparison:
`docs/design/rtl-modules.md` ("Scheduler state in RAM").

Host fixes found by the same hardware run:

- `pktwyrm firmware update --boot` aborted with "buffer overflow detected"
  right after triggering the reload (a 512-byte buffer passed to `realpath`,
  added with the bridge re-enumeration fallback). The flash was already written
  and verified; the card needed a manual remove + rescan. Fixed and confirmed
  on hardware (three updates, including 1 MB ↔ 64 KB BAR0 changes with the
  bridge window already 2 MB); the fallback itself is still not run on hardware.
- A bitstream without `CAP_WIDE_MAP` is now refused even when there is nothing
  to program, so a daemon started with no flows reports the reason too
  (confirmed on hardware).

- **Per-slot scheduler state moved from flip-flops to RAM**: sequence number and
  swept length in `sl_mem`, token buckets in `tk_mem`. A bucket is evaluated
  lazily from {cycle stamp, tokens} by a scan that visits one of the port's
  flows per cycle; the 16 most recently launched flows keep a per-cycle token
  register (`HOT` units), so a flow that keeps transmitting is paced exactly as
  before. Details and the simulation results table: `docs/design/rtl-modules.md`
  ("Scheduler state in RAM").
- **What changes on the wire: when a frame leaves.** Frame contents, sequence
  numbers and per-flow order are the same. A single flow's launch intervals are
  identical to the previous scheduler in simulation (29,914 intervals). With
  many flows, a flow that is not among the 16 most recent is noticed up to one
  scan period (≤ the number of flows on the port, in cycles) after its bucket
  fills; the tokens it accrues in that time are kept, so its rate is
  unaffected. No flow exceeds its rate.
- `sim_equiv` now requires identical frames per flow rather than identical
  output every cycle. New `sim_sched` compares pacing, rates and bursts with the
  previous scheduler (frozen in `sim/ref/pw_flow_gen_multi_sref.sv`) and checks
  every launch against a token bucket. Six mutations of the new scheduler were
  tried; five are caught, the sixth was redundant logic, since removed.
- `tb_flow_gen_multi` / `tb_flow_gen_encap` now fail the build on a failed
  check (they printed the failure and exited 0).

### Changed (register map: 1 MB BAR0, per-flow windows above 64 KB)

First step of scaling the flow count past 32. The flow count itself is
unchanged (32). **Measured and validated on hardware** as commit `c3ada23`
(build_id `0x6b15768e`), same tool and flow as before, post-route, one run:

| | main `85f4d63` (`0x6b154556`) | `c3ada23` (`0x6b15768e`) |
|---|---:|---:|
| total CLB LUT | 89,966 (55.29%) | 89,691 (55.12%) |
| total FF | 92,195 | 92,225 |
| block RAM tiles | 199.5 | 199.5 |
| WNS / WHS | +0.286 / +0.011 ns | +0.134 / +0.010 ns |
| `pw_csr_full` LUT (total / logic) | 7,571 / 7,103 | 7,201 / 6,733 |
| `pw_csr_full` FF | 11,289 | 11,301 |

Timing is met. The worst path is now flow-table descriptor RAM → generator 0
checksum stage (`dmem` → `csum_qq`, 15 levels, +0.134 ns); the PCIe IP's own
paths follow at +0.186 ns. Worst path into `pw_csr_full` +0.672 ns, out of it
+0.523 ns (main: +1.093 / +0.919 ns). The XDMA IP accepts a 1 MB AXI-Lite
master aperture and the clock converter a 20-bit address.

On hardware: `lspci` shows BAR0 1 MB and BAR1 (XDMA) 64 KB, capabilities
`0x3AD`. 13 line-rate conditions with tx = rx and no loss / duplicate /
reorder (14.205–14.206 Mpps at 64 B), histogram totals, statistics clear,
soft reset, header classification, encapsulation, the 293-flow pattern matrix
through the daemon and byte for byte, RFC 2544, a 6-minute soak and the SPI
flash checks all pass. The relocated latency-correction window was checked by
writing offsets to five slots under traffic: exactly those flows moved by
exactly those amounts. The SPI controller stays idle while 32 flow rows are
written (the aliasing case below). New library against the old bitstream is
refused with the `WIDE_MAP` diagnostic. Not done: a host reboot with the 1 MB
BAR, a two-card latency-correction run.

**Going from a 64 KB image to this one needs the upstream bridge window
re-sized once.** After the reload the kernel assigned BAR0 (1 MB) but not BAR1:
the root port's memory window was 1 MB, sized at boot for two 64 KB BARs, and
re-scanning the card alone does not grow it. Removing the root port in sysfs
and re-scanning gave a 2 MB window and both BARs, without a host reboot.
`pktwyrm firmware update --boot` now does this itself when the plain re-scan
does not bring the card back (**that fallback has not been run on hardware**).
Whether the BIOS sizes the window correctly at a cold boot is untested.

**Needs a new bitstream and the matching host software together.** Phase 3
capabilities are now `0x3AD` (new bit 9, `CAP_WIDE_MAP`). The library refuses
to program flows or hash entries into a bitstream without the bit, and an older
library cannot program this bitstream (its windows are at retired addresses).

- **BAR0 grows from 64 KB to 1 MB** (XDMA AXI-Lite master aperture, clock
  converter and CSR address width 16 → 20 bits).
- **Windows sized by the flow count moved above 64 KB**, each on its own
  64 KB-aligned base with room for several hundred flows:

  | Window | Old base | New base | Per entry | Room |
  |---|---|---|---|---|
  | latency correction | `0x0180` | `0x1_0000` | 8 B | — |
  | flow table | `0x5000` | `0x2_0000` | 640 B | 409 rows |
  | histogram | `0xA000` | `0x6_0000` | 128 B | 512 flows |
  | stats snapshot | `0xC000` | `0x7_0000` | 128 B | 510 flows |
  | hash table | `0x3000` | `0x8_0000` | 64 B | 2048 slots |

  The registers, the fixed-size windows (flow-id map, SPI, classifier, hash
  mask / seed) and the flow commit (`0x9FFC`), snapshot trigger (`0xFFFC`),
  stats clear (`0xFFF8`) and data-plane reset (`0xFFF4`) registers keep their
  addresses. The old low window addresses are retired (writes ignored, reads 0).
- **SPI window writes are gated to the low 64 KB.** The SPI window decodes a
  16-bit offset, so without the gate a flow-table or hash write with the same
  low 16 bits would have landed on the SPI control registers. Covered by a new
  `tb_csr_full` scenario (`no_alias`), which fails with the gate removed.
- Host: `PWFPGA_CSR_DMA_OFFSET` and its probe are removed (0x10000 is a CSR
  window now); window capacity macros follow the new map; the fake backend
  advertises `CAP_WIDE_MAP`.
- The phase-1 / phase-2 board tops share the PCIe IP configuration, so their
  BAR0 is 1 MB too; they decode the low 4 KB as before.
- The library's reason for refusing to program a card (such as the missing
  `WIDE_MAP` bit) is now printed by `packetwyrmd` at start-up and by
  `pw_phase3_loopback` / `pw_soak`; on hardware they had shown only a generic
  "programming failed" line.

### Changed (RX checker: two-cycle read-modify-write)

The bitstream validated on hardware (build_id `0x6b154556`) was built from a
development commit with the same `rtl/` and `fpga/` trees as `3b1be72` and carries
that commit's git id, `3e65369`.

- **The RX checker updates a flow's record over two cycles.** The record read
  from block RAM is registered before the update arithmetic, with forwarding
  from the two preceding events, so the path that set the design's WNS (RAM
  output → update → RAM input, +0.100 ns) no longer starts at the RAM. Counters,
  latency / jitter statistics, histogram events and the lost-event pulse are
  the same, **one clock cycle (6.4 ns) later**; the snapshot read port timing is
  unchanged. `sim_cequiv` checks the new checker against the frozen reference
  with exactly that one-cycle offset. **Measured (`3b1be72`):** timing met, WNS
  +0.286 ns, now set by the PCIe IP; the checker's worst path has +1.5 ns
  (was +0.100). FF +930 per checker. **Validated on hardware** (build_id
  `0x6b154556`): 18 line-rate runs with tx = rx and no loss / duplicate /
  reorder, injected sequence errors counted as before, clears during traffic,
  histogram totals, full regression. The forwarding between consecutive events
  is verified in simulation only: on 10 GbE two events are never closer than
  about ten cycles, so real traffic cannot exercise it.

### Changed (parser: index the held header by word offset)

Commit ids: `bdeafdc` (parser) and `3f3627b` (checker) are the commits in this history.
`402ed51` and `cbf03aa` name development builds of two earlier forms of the
parser change that were measured but are not in this history. The bitstream
validated on hardware (build_id `0x6b151a4a`) was built from a development
commit with the same `rtl/` and `fpga/` trees as `3f3627b` and carries that
commit's git id, `69c35e9`.

- **Parser stages A2 / B read "inner start + c" through a word index.** The
  inner L3, L4 and payload starts are always 14 + 4·k bytes into the frame, so
  the parser now carries k and selects among the reachable positions instead of
  muxing over the whole 176-byte capture with a 16-bit byte offset (stages A2
  and B were 7,833 + 3,704 of a parser's 12,347 LUT cells). Parser outputs are
  unchanged; `sim_pequiv` compares against the frozen reference parser.
  **Measured (`402ed51`):** parser alone 12,347 → 6,339 LUT cells; full build
  total LUT 98,412 → 90,028 (55.33%), each parser 15.2k → 11.0k, timing met
  (WNS +0.070 → +0.076 ns; the worst paths moved from stage A2 to the
  unmodified stage A, which also carried the new index register and lost
  margin). Deriving the index in the consuming stages instead (`cbf03aa`)
  measured total LUT 90,851 and WNS +0.198 ns. Taking the index straight from
  the offset's upper bits (offsets are 4w + 2; `bdeafdc`) measured total LUT
  89,845 (55.21%) with the best parser timing of all, but that build **missed
  timing by 5 ps** on an RX-checker path (next entry).
- **RX checker: registered bypass select.** The checker's read-modify-write
  began with a combinational index compare (`s2_we && s2_idx == s1_idx`)
  selecting between the record RAM and the record just written -- the head of a
  14-level path that had been near the top of the timing report for several
  builds and failed by 5 ps in `bdeafdc`. The select is now a register computed
  one cycle earlier from the incoming event. Checker outputs are unchanged; new
  `sim/chk_equiv_tb` (`make -C sim sim_cequiv`) compares against the previous
  checker (`sim/ref/pw_test_rx_checker_bram_ref.sv`) every cycle. **Measured
  (`3f3627b`):** timing met, WNS +0.100 ns; the failing path is down from 14
  logic levels to 1 (+2.3 ns). Total LUT 89,918 (55.26%), 8,494 below
  `d6072b6`. WNS is now set by the body of the checker's read-modify-write (RAM
  output → RAM input).
- **Hardware validation of the parser and checker changes** (build_id
  `0x6b151a4a`, from `3f3627b`): encapsulation matrix (24 flows, with and
  without VLAN), header classification, a 156-flow generator matrix, punt and
  inject (timestamps included) all pass; 131 injected QinQ / IPv4-option /
  flagged-GRE frames classify as expected. Line rate with 1 / 2 / 4 measured
  flows ends with tx = rx and no loss / duplicate / reorder; injected sequence
  errors are counted exactly. Regression set repeated (loopback, forward, soft
  reset, no retransmission on open, re-commit, rule priority, 6-minute soak).
  Observed and not explained: latency settles at 30-31 or 31-32 ticks per
  reload (previous image recorded at 30-31). Unrelated to these changes but
  seen again: `test start` clears statistics after enabling generation, so rx
  can exceed tx by up to a FIFO's worth of frames (not with `flow start`).

### Fixed (slow-path timestamps over DMA, firmware update re-open, tool cleanup)

**Needs a new bitstream for the timestamps** (capabilities unchanged, `0x1AD`).
Old and new host software and bitstreams interoperate in every combination;
only the timestamps need both sides new.

- **Punt RX and inject TX wire timestamps work again with the DMA slow path.**
  They had read 0 since the CSR punt/inject windows were replaced by XDMA
  (`pw_phase3_inject` failed its `ts_ok` check). `pw_dma_slowpath` now appends
  the punt `rx_ts` as an 8-byte trailer after each frame (header byte 7 bit 0
  flags it; the frame's last beat is padded to 8 bytes with zeros) and latches
  the inject TX timestamp at the frame's first payload beat, read at
  `inject_tx_ts_lo/hi`. `slow_path_rx()` returns the trailer through
  `out_rx_ts`. `pw_phase3_inject` waits for the TX timestamp register to change
  instead of reading it once right after the transfer.
- `pw_phase3_punt` now requires the RX timestamps to be non-zero and strictly
  increasing; its "monotonic" check used to pass on all-zero stamps, which is
  how the missing timestamps went unnoticed.
- **`pktwyrm firmware update --boot` no longer reports "card did not
  re-enumerate" after a successful reload.** `pw_vfio_bind()` built its sysfs
  paths from the BDF as typed, so the short form (`--card 07:00.0`) never
  re-bound the freshly rescanned device. It now normalizes the BDF like the
  rest of the library; the command also retries the re-open for a few seconds.
- **Removed `pw_sfp_test`.** It was the Phase 2 loopback check and wrote the
  Phase 2 register addresses directly; on a Phase 3 bitstream those addresses
  belong to the slice-classifier window. `pw_phase3_loopback` / `pw_rfc2544`
  cover the same ground.
- `pw_tcp_syn`: format-string warning fixed.

### Changed (header-classify hash table: CRC-32 fold, entries-per-bucket parameter)

**Needs a new bitstream.** Phase 3 capabilities are now `0x1AD` (new bit
`HASH_GEOM` = `0x100`). This host software refuses to program
`classify: header` flows into an older bitstream; flows using the default
`classify: map` work on both.

- **The hash key is folded with CRC-32 instead of a plain XOR**
  (`pw_hash_classifier.sv` and the flow compiler, bit-identical; zlib `crc32`
  over the 11 key words as little-endian bytes). The fold only compresses the
  352-bit key to the multiplier's width and the seed only scales it, so flows
  with the same fold share a bucket for every seed. Under XOR, differences in
  two fields cancelled: 32 flows that number the source address and the
  destination port together folded onto 3 values (the largest group 16), two
  addresses numbered together onto **one**, and the compiler failed -- with an
  empty message (`compile error at :`). Under CRC-32 those configurations all
  fold to 32 distinct values and place.
- **`WAYS` (entries per bucket) parameter, default 1.** One entry RAM and one
  key comparator per way, read at the same index in the same cycle (latency
  unchanged). `HASH_WAYS` is a board-top parameter next to `HASH_DEPTH`; the CSR
  window addresses `bucket * WAYS + way` and holds 128 slots, so
  `DEPTH * WAYS <= 128` needs no map change. The host constants
  `PWFPGA_HASH_DEPTH` / `PWFPGA_HASH_WAYS` must match.
- **Geometry register** `0x0028` (read-only: log2 buckets, entries per bucket,
  fold id) behind capability `HASH_GEOM`. `pw_program_card_tables` refuses a
  program with hash entries when the bit is missing ("bitstream predates the
  CRC-32 hash table ...") or the geometry differs ("hash table geometry
  mismatch ...").
- **Diagnostics.** More than `PWFPGA_HASH_WAYS` flows with one fold are rejected
  before the seed search with `PW_E_INVAL` at `card[N].hash`, naming two flows
  by their `id:` ("collide for every hash seed (their keys have the same
  CRC-32 ...)"); with CRC-32 that takes a constructed pair. A seed search that
  finds no placement reports the flow / bucket / way counts, and the
  identical-key message names flows by `id:` instead of RX slot.
- **Measured (`05cf63b`, build_id `0x6b1458da`, same flow, one run):** total LUT
  96,676 -> 97,366 (59.84%), FF 87,808, block RAM 200 tiles and DSP 6
  unchanged; each `pw_hash_classifier` 823 -> 1,783 LUT (FF 983, 5 RAMB36,
  3 DSP unchanged); WNS +0.272 ns (worst paths in the generator and the PCIe
  IP; the hash classifier's tightest path is the existing seed -> multiply ->
  RAM address at +0.81 ns). Warning counts identical. Out-of-context synthesis
  of the classifier alone: XOR 428 CLB LUTs; CRC-32 1,408 with `WAYS` = 1,
  1,511 with 2 (10 RAMB36), 1,760 with 4 (20 RAMB36); the fold stage goes from
  2 to 3-4 LUT levels with > 4 ns estimated slack.
- **Validated on hardware (arran 07:00.0):** identity `0x6b1458da`, capabilities
  `0x1AD`, geometry `0x010107`. Four 32-flow `classify: header` configurations
  numbered together (three of which the XOR compiler rejected) run with every
  flow received and loss / dup / out-of-order 0; the two pairs from the
  original report run; a constructed equal-CRC pair is refused by flow id with
  the running configuration kept. With the previous bitstream (`0x6b13de35`)
  the new daemon ran a map-classified configuration and refused a
  header-classified one with the reason. Regression: the 11 example
  configurations, 156 generator patterns through the daemon and byte-exact
  against the host model, and the direct tools (see the hardware log).
- Tests: `tb_hash_classifier` pins the fold to zlib values, reads the DUT's
  fold register, and runs a 2-way instance (two keys in one bucket, a
  way-1-only entry, invalidating one way); `tb_csr_full` reads the geometry
  register; unit tests `header_classify_fold_is_crc32`,
  `header_classify_sequential_flows`, `header_classify_fold_collision`,
  `program_hash_geometry`.

### Changed (generator: host-built template + FPGA patch engine)

Commit ids in this section name the commit whose `rtl/` and `fpga/` trees were
built and measured. The builds themselves were made from a development branch
with the same trees but different commit ids, so the git id embedded in each
bitstream is the development one:

| commit here | change | built as | build_id |
|---|---|---|---|
| `9fbb236` | template + patch generator | `f6bb75c` | `0x6b11adfa` |
| `542997e` | TX counters in distributed RAM | `50d091a` | `0x6b12171d` |
| `0d5c4d7` | parser capture by beat number | `d4be153` | `0x6b122933` |
| `df24ffc` | classifier priority matrix | `06633f1` | `0x6b124b56` |
| `faa343e` | stats shadow in distributed RAM | `0c978e3` | `0x6b12cae6` |
| `1476622` | reset on a global buffer | `2581ef7` | `0x6b12d275` |
| `e44176b` | atomic row replacement | `9e557f4` | `0x6b13093b` |
| `44747d2` | punt FIFO out of the soft reset (+ tools) | `3da6eb6` | `0x6b132f16` |
| `6f9cec1` | DMA bridge and MAC CDC FIFO resets | `854a983` | `0x6b13de35` |


- **`pw_flow_gen_multi` no longer builds headers.** The host compiles each flow
  into a finished header image (24 × 64-bit beats) plus per-16-bit-lane patch
  selectors and checksum bases (`flow_template.c`, `pwfpga_flow_row_build`); the
  generator streams the image from block RAM and emits `T ^ (M & D)` with `D`
  chosen per lane from 22 per-frame sources (sequence number, its xorshift32
  scrambles, launch timestamp, length fields, IPv4 header checksums, partial L4
  checksum). No header byte buffer, no variable-offset muxing. Scheduling
  (round-robin, token bucket, pipeline priming, seq commit at launch) and the
  `pw_ts_insert` checksum contract are unchanged. All generator features are
  kept and are bit-identical to the previous generator.
- **One frame-layout implementation.** `flow preview` runs the same row builder
  and a C model of the patch engine (`pwfpga_flow_row_emit`), replacing its
  separate layout code.
- **Flow window wire format changed (not backward compatible).** The window
  moved `0x6000 → 0x5000` (commit register stays at `0x9FFC`), the row stride is
  640 B (160 words, 152 used) and the window holds 32 rows. A new capability bit
  `CAP_FLOW_TEMPLATE` (0x80; Phase 3 capabilities `0x2D → 0xAD`) marks the
  format; `pw_program_card()` refuses to program TX flows into a card without it
  ("bitstream ... FLOW_TEMPLATE"), and rows carry a magic word so old-format
  rows are inert on a new bitstream. **Daemon and bitstream must be updated
  together.**
- **Commit walk** is now 160 words per row: ≈ 33 µs for 32 rows (was ≈ 13 µs);
  `bar_flow_commit()`'s 200 µs wait still covers it.
- **Row liveness guard.** A row is live only if valid, magic-tagged and written
  whole, in ascending word order, since reset. Previously unwritten *words* were
  substituted with zero; now a partially rewritten row is inert.
- **Raw L2/L3 template + encapsulation** is rejected with `PW_E_INVAL` at
  compile / `flow_write` (the validator already forbade it; the old RTL would
  have emitted a frame for a hand-built row).
- **`flow preview` now shows exactly the generator's bytes** (except that it
  still fills in the UDP/IPv4 checksum the wire carries as 0). Visible
  differences from the old preview: VLAN PCP is 0 (the generator never emitted
  the configured PCP), an `ip`-template frame carries the flow's L4 protocol
  number, and an explicit `ttl: 0` / `tcp_flags: 0` is shown as 0 rather than
  a default.
- **Measured (AS02MC04, Vivado v2025.2, default strategies, post-route, one
  run each; `1599772` → `9fbb236`):** total LUT 153,149 (94.12%) → 132,000
  (81.12%); generator 19,548 / 18,585 → 11,230 / 9,530 LUT per port; flow table
  4,982 → 3,319 LUT and 44 → 35.5 block RAM tiles; total FF 125,845 → 119,590.
  Timing met in both (WNS +0.045 → +0.054 ns, not a significant difference).
  Details in `docs/design/rtl-modules.md`.
- **Generator TX counters moved to a distributed RAM.** The per-slot frame /
  byte counters (3,584 FF and a 32:1 read mux per generator) are now a RAM read
  one slot at a time by the stats walk; a per-slot flag emulates the one-cycle
  `stats_clear`. Counter values and read timing are unchanged (the equivalence
  testbench compares them every cycle, including a clear landing on a frame's
  last beat). Generator ports changed: `stats_rd_addr_i` in, scalar
  `tx_count_o` / `tx_bytes_o` out. **Measured (`542997e`, same flow):** total
  LUT 132,000 → 124,350 (76.42%), FF 119,590 → 112,292; generator 7,074 / 5,956
  LUT and 5,510 / 4,485 FF per port; the RAM infers as distributed RAM; timing
  met (WNS +0.059 ns). Cumulative from `1599772`: 153,149 → 124,350 LUT.
- **Parser header capture written by beat number.** An out-of-context
  synthesis showed about half of each parser (11,176 of 21,908 LUT cells) was
  the capture write `hdr[byte_off + k]`; header byte b is now written from lane
  b%8 during beat b/8. Parser outputs are unchanged for streams whose non-final
  beats are full (always true from the MAC RX path); new `sim/parser_equiv_tb`
  (`make -C sim sim_pequiv`) compares it with the previous parser
  (`sim/ref/pw_parser_axis_ref.sv`) every cycle. **Measured (`0d5c4d7`):**
  parser alone 21,908 → 12,347 LUT cells (capture 11,176 → 215); full build
  total LUT 124,350 → 110,935 (68.18%), each parser 21.2k → 15.7k; timing met
  (WNS +0.021 ns, worst paths in the field classifier). Cumulative from
  `1599772`: 153,149 → 110,935 LUT.
- **Field classifier: rule priority order precomputed at rule-write time.**
  The priority winner compared every pair of rule priorities combinationally
  (32 × 31 eight-bit compares); the pairwise order is now a register matrix
  maintained when a rule is written. Classification results are unchanged; new
  `sim/fclass_equiv_tb` (`make -C sim sim_fcequiv`) compares against the
  previous classifier (`sim/ref/pw_field_classifier_ref.sv`) every cycle.
  **Measured (`df24ffc`):** classifier alone 19,298 → 9,951 LUT cells; full
  build total LUT 110,935 → 103,345 (63.51%), FF +1,583; WNS +0.021 → +0.256 ns
  (the former worst path, `cmatch_q` → `result_o`, 14 → 9 logic levels).
  Cumulative from `1599772`: 153,149 → 103,345 LUT.
- **Stats snapshot: per-flow shadow moved to a distributed RAM.** The shadow
  was NUM_FLOWS × 128 bytes of flip-flops with a NUM_FLOWS:1 read mux; the walk
  writes one row per cycle and the host reads one dword at a time, so it is now
  a RAM (asynchronous read, per-flow valid bit in place of the reset). Snapshot
  contents and read timing are unchanged; new `sim/stats_equiv_tb`
  (`make -C sim sim_sequiv`) compares against the previous module
  (`sim/ref/pw_stats_snapshot_ref.sv`) every cycle. **Measured (`faa343e`):**
  the module 8,137 LUT / 27,057 FF → 1,292 / 977; total LUT 103,345 → 96,372
  (59.23%), total FF 113,878 → 87,802; timing met (WNS +0.212 ns, now set by the
  data-plane reset net, which lost its automatically inserted global buffer).
  Cumulative from `1599772`: 153,149 → 96,372 LUT, 125,845 → 87,802 FF.
- **Board top: explicit global buffer on the data-plane reset.** After the
  reductions above, Vivado no longer inserted a BUFG on `dp_rstn_sync[1]` by
  itself and the fabric-routed reset became the worst timing path (`faa343e`).
  The buffer is now instantiated in `pwfpga_top_phase3_board.sv`. **Measured
  (`1476622`):** WNS +0.212 → +0.354 ns; reset recovery +0.212 → +1.273 ns; no
  new warnings; LUT / FF unchanged (96,367 / 87,799). The worst path is now in
  the MAC TX clock domain (TX CDC FIFO → MAC CRC), outside this work.
  Cumulative from `1599772`: LUT 153,149 → 96,367 (94.12% → 59.22%), FF
  125,845 → 87,799, WNS +0.045 → +0.354 ns.
- **Replacing a transmitting flow's row is atomic per frame.** As first
  written, the template flow table overwrote a row's template in place during
  the commit walk and switched its descriptor at the end of the row, so a frame
  launched in between could carry the new template with the old descriptor (the
  pre-template table switched whole rows). Rows now have two template banks:
  the walk fills the idle one and flips the bank together with the descriptor
  and scheduling entry, and the generator stages the bank with the descriptor
  and keeps it for the frame. New `sim/flow_recommit_tb` (`make -C sim sim_recommit`)
  re-commits a running flow between two configurations and requires every frame
  to equal the host model of one of them. Template RAM depth doubles.
  **Measured and validated (`e44176b`, build_id `0x6b13093b`):** total LUT
  96,512 (59.31%), FF 87,793, block RAM 192 → 200 tiles (template RAM 2K × 148:
  8 RAMB36 + 1 RAMB18 per port), timing met (WNS +0.169 ns; the new bank paths
  have > +3.8 ns). On hardware, 4 flows at 8 Gbit/s with all four rows
  re-committed between two different configurations: the previous image
  (`1476622`) shows 1,485 unmatched frames and loss / duplicate / reorder
  counts over 2,000 commits; this image shows none over 20,000 commits
  (about 24.6 M frames). Starting / stopping other flows 21,316 times while four
  flows transmit: no loss, duplicate or reorder, and a 1 Mbit/s flow keeps its
  rate (commits do not disturb token buckets).
- **Hardware validation of `1476622`** (AS02MC04, flashed, build_id
  `0x6b12d275`): identity / capabilities `0xAD`; loopback loss 0 with latency
  31-32 ticks as before; RFC 2544 128-1518 B at 100.0 % with loss 0; 64 B single
  flow at `burst_size: 1` 14.206 Mpps TX and RX; L4RAW / L3RAW / L2RAW 64 B;
  modifiers, IPv6, VLAN, encapsulation matrix, header classification with 4 /
  24 / 32 flows through the daemon; forward and punt; per-flow statistics
  (tx = rx after stop, clear, monotonic over 294 reads); 6-minute 32-flow soak
  with no loss / reorder / duplicate; data-plane reset recovery. The same set
  was repeated on `e44176b` with the same results, plus rule priority (17
  cases: lowest priority value wins, ties to the lowest index, re-prioritising
  one rule, all 32 rules enabled). Not run: the bitstream / daemon mismatch
  refusal (would need the old image re-flashed).
  `pw_phase3_inject` fails only its timestamp check (the DMA receive path
  returns `rx_ts = 0`; unchanged code).
- **Fixed: a data-plane soft reset replayed punt frames already delivered.**
  Found during hardware validation (present before this work): after
  `DP_RESET`, frames that had already gone to the host reappeared on the DMA C2H
  stream. `pw_dma_slowpath` applied the soft reset to the dp side of the punt
  `taxi_axis_async_fifo` only; in frame-FIFO mode that zeroes the read pointer
  in the XDMA clock domain but not the synchronized commit pointer, so the FIFO
  looked non-empty and its old RAM contents were read out again. The punt FIFO
  is now reset at power-on only (new `dp_fifo_rst` input), and the bridge's
  store-and-forward stage handles the soft reset itself: a frame still being
  received is dropped, a frame being handed to the FIFO is completed.
  **Behaviour change:** complete punt frames already queued in the bridge
  (up to one FIFO, 16 KB) are delivered after a soft reset instead of being
  flushed. `sim_dma` gained three scenarios (the replay reproduced in
  simulation before the fix; a reset at every offset into the hand-off; a reset
  mid-receive). The vendored taxi FIFO is untouched; the inject FIFO still takes
  the soft reset on its dp (read) side, which code reading suggests is not
  affected (not tested). Built and on hardware as `44747d2` (build_id
  `0x6b132f16`, WNS +0.237 ns): after a soft reset no frame reappears (6 of 6
  runs, where the previous image replayed 15-16 each time), and resets issued
  while punt traffic flows give no duplicate, corrupt or out-of-order frame.
- **Fixed: the DMA bridge FIFOs replayed frames after a reset of one clock
  domain.** The same hardware run showed the replay is not specific to the soft
  reset: stale punt frames still appeared when a new process opened the card
  (vfio resets the device), and `pw_phase3_inject` lost frames after punt
  traffic. Simulation of the bridge reproduces both directions: a reset of only
  the XDMA side replays stale *inject* frames into the data plane, a reset of
  only the dp side replays stale *punt* frames to the host, each depending on
  the parity of the FIFO's commit handshake (hence the varying amounts seen on
  hardware). `pw_dma_slowpath` now synchronizes each domain's reset into the
  other and resets both sides of both FIFOs whenever either asserts.
  `sim_dma` covers XDMA-only, dp-only and staggered resets in both parities.
  It turned out not to be the cause of the hardware symptoms (next entry);
  it closes the hazard simulation showed in the bridge itself.
- **Fixed: old frames were retransmitted on the wire every time the card was
  opened.** Hardware investigation: opening the card makes vfio do a PCIe bus
  reset, which resets the whole data plane (`dp_rst`) while the MAC clocks keep
  running. `pw_mac_axis_cdc` reset only the write side of each port's TX async
  FIFO on `dp_rst`; the read side kept a stale commit pointer, looked non-empty,
  and the frames still in its RAM went out on the wire again at line rate (up to
  one FIFO, 16 KB, per open) -- then looped back, matched the still-programmed
  punt rule and reached the host, which is what looked like "stale punt frames".
  `pw_mac_axis_cdc` predates this work and is unchanged by it until now.
  `dp_rst` now drives the same stretched two-sided flush as the soft reset. The
  mirror image on the RX FIFO (an `rx_rst` alone -- the PHY RX resetting --
  re-delivers frames received earlier to the data plane; reproduced in
  simulation, not observed on hardware) is fixed as well: `rx_rst` also resets
  the read side, 8 cycles later so the FIFO first terminates a frame it is
  delivering. `sim_cdc` gained scenarios for both (reproduced before the fix).
  **Measured and validated (`6f9cec1`, build_id `0x6b13de35`):** total LUT
  96,676 (59.41%), FF 87,833, block RAM 200 tiles, WNS +0.305 ns; the added
  reset synchronizers appear in the CDC report as taxi reset-synchronizer
  preset inputs covered by the existing false paths. On hardware, where the
  previous image (`44747d2`) retransmitted on every open: reopening the card
  with a 100 Mbit/s flow running leaves port 1 RX at 0 (was 124); a read-only
  process after a drained run receives 0 frames (was 27-29); 24 consecutive
  runs in separate processes are all clean (14 were contaminated).
  `pw_phase3_inject` now returns its frame after punt traffic in every sequence
  that failed before, and port counters match (8 sent / 8 received, was
  0 / 64) -- so the inject failures were this FIFO too, though the DMA bridge
  fix is in the same image and the two were not separated. Eleven tools run
  back to back without a reboot all pass with nothing stale discarded. Full
  regression repeated: loopback, 14.206 Mpps line rate, RFC 2544, forward,
  punt, soft-reset recovery, the 11 daemon configurations, statistics,
  re-commit of transmitting flows, rule priority, 6-minute 32-flow soak. The
  RX-side case (a PHY RX reset alone) was not produced on hardware.
  Cumulative from `1599772`: LUT 153,149 → 96,676, FF 125,845 → 87,833.
- **Still open after validation (none introduced by this work):** DMA receive
  returns `rx_ts = 0`, so `pw_phase3_inject` / punt timestamp checks fail; a
  host that falls behind the 16-descriptor C2H ring can see 1-2 duplicate
  frames; `pktwyrm firmware update --boot` reports "did not re-enumerate"
  although the card did (it is not re-bound to vfio-pci); the flow-id map and
  checker state survive a soft reset, so direct tools depend on what ran before
  them; the bitstream / daemon mismatch refusal is covered by unit tests only.
  The unit-test count differs by user: 4631 assertions as root, 4615 otherwise
  (two tests that create a TAP device are skipped).
- **Hardware test tools start from a quiet card.** `pw_phase3_modgen`,
  `pw_phase3_ipv6gen`, `pw_phase3_punt` and `pw_phase3_inject` now commit
  all-disabled flow rows and discard punt frames until none has arrived for
  ~50 ms (`pw_tool_quiesce`), instead of polling once; they previously picked up
  frames left by the tool run before them. Compiled only -- not run on hardware.
- **Verification.** New `sim/flow_gen_equiv_tb` (`make -C sim sim_equiv`)
  compares the previous generator (kept as `sim/ref/pw_flow_gen_multi_ref.sv`,
  simulation only) with the new one cycle by cycle over a directed feature
  matrix and random configurations, driving the new one from rows built by the
  real host code over DPI-C. `sim/wire_vectors_tb` now replays the BAR image
  into the real table + generator and compares the generated frames with the
  host model's. `sim_ftb` (flow table unit test) joined `sim_all`.

### Fixed (code-review sweep)

- **Frame preview: clamp too-short TEST frames instead of overrunning the
  buffer.** `pw_flow_build_preview()` wrote the 32-byte test header with direct
  stores that skipped the `PUT()` bounds check; a TEST frame shorter than
  header+IP+L4+32 could write past `cap` when a caller passed `cap == frame_len`.
  It now clamps `frame_len` up to the generator's minimum-legal-frame floor
  (mirroring `flow_compiler`'s `pw_flow_min_legal_frame` / the RTL clamp) and
  re-checks `frame_len <= cap`, so the preview shows the same frame the HW emits
  and can no longer overrun the buffer.
- **Prometheus exporter: escape config-derived label values.** Flow names went
  into `name="…"` labels unescaped; a name containing `"`, `\`, or a newline
  could break the `/metrics` exposition or inject bogus series. Added a
  label-escape helper applied to the flow name.
- **`pktwyrm flow preview --json`: build output with json-c.** The JSON was
  hand-printed with the flow name inserted raw, so a name with a quote/backslash/
  newline produced invalid JSON. It is now assembled via json-c (name and hex
  properly escaped).
- **`pktwyrm flow preview --flow ID`: error when the ID is absent.** Previously
  returned success with no output; it now prints `flow id N not found` and exits
  non-zero, matching the daemon path.

## v0.1.0 — 2026-07-11

First tagged release of PacketWyrm — an FPGA-based, line-rate 10G network
tester (XCKU3P, 2× SFP+ 10GBASE-R). As a first release there is no prior
version to diff against; this is a snapshot of the full working system.

What's in it:

- **Data plane (FPGA):** 64-bit AXIS packet generator + RX checker at line
  rate. Per-flow traffic (frame templates, per-packet field modifiers), loss /
  duplicate / reorder / sequence-gap detection, one-way latency + jitter with a
  hardware histogram. 32 flows, a generic classifier + flow-id map, IPIP / GRE /
  EtherIP encap (v4/v6) and stateless TCP generation.
- **Cross-card:** true one-way latency between two cards via J5 GPIO time-sync
  (software offset/skew servo + per-flow hardware latency correction).
- **Host stack (software):** `packetwyrmd` daemon (owns the card over vfio/BAR,
  JSON-RPC control socket), `pktwyrm` CLI, `libpacketwyrm`, and the
  `packetwyrm-proxyd` HTTPS gateway serving a Web GUI + remote RPC. Explicit
  test start/stop, live packet preview, and a no-FPGA fake backend for
  development.
- **Observability & ops:** Prometheus exporter + bundled Grafana dashboard,
  Debian package with systemd units, shell completions and man pages, and a
  tag-triggered `.deb` release workflow.

Split-licensed: the host software (`sw/`, shipped in the `.deb`) is MIT; the
FPGA gateware (`rtl/phase3`, `fpga/`) and the vendored Taxi submodule are
CERN-OHL-S-2.0. See `LICENSE`, `LICENSE.sw`, `LICENSE.rtl`.

Known limitations and next steps are tracked in `README.md` and `NEXT-STEPS.md`.
The detailed development log that produced this release is preserved below.

## Pre-release development log

Grouped by type; within each type entries are in the order they were logged
during pre-release development (roughly newest first).

### Added
  - **Generated-frame preview (CLI + Web GUI).** `pktwyrm flow preview
    <config.yaml> [--flow ID] [--seq N] [--json]` builds and decodes/hex-dumps
    the exact on-wire frame a flow's generator emits (Ethernet [+VLAN] /
    [IPIP|GRE|EtherIP outer] / IPv4|IPv6 / UDP|TCP / 32-byte test header), and
    the Flows editor gains a **👁 Preview frame** button (with a `seq` box) that
    previews the live-edited flow. One builder in `libpacketwyrm`
    (`pw_flow_build_preview`) backs the CLI and the new daemon `flow.preview`
    RPC, mirroring the RTL layout — the departure timestamp is 0 (HW-stamped at
    egress) and IPv4/L4 checksums are computed so the hex is a valid, decodable
    packet. Validated against a scapy-style decode for v4/v6, UDP/TCP, and all
    three encapsulations; e2e_proxyd covers the GUI path. The builder applies
    the per-packet field MODIFIERS (inc/rand src/dst IP, ports, MAC, VLAN;
    v6 128-bit lanes) for the requested `seq`, matching the RTL xorshift/lane
    salts exactly, so stepping `seq` shows the same variation the wire carries.

  - **UX sweep (2026-07-09): explicit test start, richer CLI, GUI, packaging,
    observability.** SW/GUI/packaging only (no RTL). Validated on the fake
    backend + all test suites (unit 531, e2e_smoke, e2e_proxyd 51, tinet,
    schema) AND HW-smoked on arran 07:00.0 (build 0x6a4d2892): config.load
    leaves flows idle (tx=rx=0) until `test run`, which PASSed at line rate
    (36.7M frames, loss=0); a 33-flow config was rejected with the concrete
    "33 requested but device supports 32"; per-flow Prometheus metrics served
    with real latency (min 198.4 / avg 204.8 / max 217.6 ns); `firmware update`
    wrote+verified the 12.3 MB boot image live over PCIe.
    - **Explicit test start (behavior change).** `packetwyrmd` no longer puts
      traffic on the wire when flows are programmed. Flows are staged IDLE at
      startup and on every `config.load`; generation begins only at an explicit
      `test.start` (which also clears counters + re-primes cross-card
      correction for a clean baseline). `test.stop` freezes; `test.arm` honors
      the current run-state. `-a`/`--autostart` restores the legacy
      generate-on-program behavior. `test.arm`/`test.start` report
      `servo_converged` (+ a warning) for cross-card flows armed before the J5
      servo has a coherent offset.
    - **CLI**: `test run [--duration 10s]` (arm+start+wait+stop → per-flow
      PASS/FAIL, CI exit codes); `firmware update <bin> --card BDF [--boot]`
      (validate + live-flash + verify + optional ICAP reload + build_id check,
      replacing the pw_flash/pw_reboot two-step); `init [--out FILE]`
      (env-config skeleton from discovered cards); errno-hinted connect errors
      (ECONNREFUSED/ENOENT/EACCES...) instead of "rpc call failed"; `--json` on
      `hist latency`; s/ms/m duration suffixes.
    - **libpacketwyrm**: `pw_pci_normalize_bdf` (accept `07:00.0` short forms
      everywhere); capacity rejection now carries the concrete
      requested/supported flow counts.
    - **Web GUI**: per-flow health badges, an error-event timeline, rx-bps +
      latency-band sparklines, copy-as-CLI buttons, and a multi-flow latency
      histogram overlay with a log-scale toggle.
    - **Prometheus exporter**: per-flow series (`packetwyrm_flow_tx/rx_frames`,
      `_tx/rx_bytes`, `_lost/duplicate/out_of_order_packets`, `_latency_ns`
      with a `stat` label) sourced from the same snapshot as `flow.stats`.
    - **Packaging**: Ubuntu/Debian `.deb` (`make -C sw deb`), a Grafana
      dashboard (management + per-flow panels), bash/zsh completions, and
      man pages. Units install disabled and never auto-start traffic.
  - **Output contract documented** (`rpc-protocol.md`): JSON is the
    machine-readable, additive-only surface; the pretty CLI tables are
    human-only and may change — scripts must use `--json`.

  - **Web GUI UX pass (action safety, live monitoring, config editing).** Built on
    the ES-module split above:
    - *Action safety + feedback:* destructive actions (Stop all, delete flow/
      forward, Apply, Env Save) now confirm via a modal; every RPC button runs
      under a pending state (disable + spinner, no double-submit); results surface
      as auto-dismissing toasts; the connection badge starts at "connecting…".
    - *Live monitoring:* a sticky at-a-glance status bar (test/tx/rx/loss/health/
      temp, health mirroring the Health panel); anomaly highlighting (lossy flow
      rows + per-port FCS/drops go red); inline-SVG sparklines for per-flow rx pps
      + latency and per-port rx pps (RAW — no rate smoothing, so momentary changes
      stay visible); the latency histogram auto-selects the first flow and
      live-refreshes (with a stale-result guard).
    - *Config editing:* vendored **js-yaml** (same-origin `/vendor/`) gives
      client-side YAML syntax validation with line numbers before Apply-raw / Env
      Save; light inline field validation (MAC / port / range / hex) flags bad
      fields red and blocks Apply; the raw-YAML footgun is fixed (form changes no
      longer silently clobber hand-edited YAML — a dirty-state hint + "Regenerate
      from form" button make the relationship explicit); the YAML editor inserts
      spaces on Tab; Env Save shows a diff vs the loaded file before writing.
    - *Flows & Forwards editor rework:* each flow/rule is now an expandable row
      (single-open accordion) so it's clear which one is being edited; edits are
      STAGED in a per-item working copy (shared `js/staging.mjs`, keyed by object
      identity) with a "● modified" badge, an "Apply edit" that commits into the
      config/YAML (not the card) and a "Revert"; the top button is "Write to card"
      (config.load, shared across both tabs — validates + warns on uncommitted
      edits across flows *and* forwards) and refuses to silently discard
      hand-edited raw YAML. The rate field shows a live SI-unit conversion (e.g.
      "= 1 Gbps"). YAML can be saved to / loaded from a local file (client-side).
    - *Polish + accessibility:* a light/dark theme toggle (persisted); responsive
      header/nav + horizontally-scrollable cards so wide tables don't break narrow
      screens; ARIA tablist/tab/tabpanel wiring, `:focus-visible` rings,
      `<th scope>`, aria-labels on icon buttons; thousands separators on big
      counters and raw-tick tooltips on latency cells; the latency-histogram
      dropdown no longer rebuilds every poll (was disrupting selection); the
      Aggregate-counters table gained tx/rx bps columns and thousands separators.
  - **Per-flow tx/rx byte counters (real HW) + tx/rx bps.** The RTL had no
    per-flow byte counters, so `flow.stats` tx_bytes/rx_bytes were always 0 and
    the dashboard's bps read blank. Added true byte accumulators: the generator
    (`pw_flow_gen_multi`) sums the emitted L2 length per slot; the parser
    (`pw_parser_axis`) exports `frame_len` aligned with the key, threaded through
    the same 4-stage RX delay as the wire-stamp to the checker
    (`pw_test_rx_checker_bram`), which accumulates rx_bytes per flow (record
    737→801 bits); `pw_stats_snapshot` packs them at the struct's byte offsets
    8/24. GUI dashboard gains a "tx bps" column (rx bps now populates too).
    HW-validated on pwhost1 (build_id 0x6a4bd931, WNS +0.086, LUT 96.81%):
    tx_bytes/rx_bytes = frames×128 on all 32 flows, loss=0.
  - **Cross-card one-way latency calibration (`-C CAL_TICKS`, Phase 2).** The
    GPIO-sync offset can't see the direction-asymmetric TX-stamp/RX-wire-stamp
    capture bias, so a card pair's two directions read a few ticks apart. The
    daemon now folds a signed calibration into the servo/prime correction,
    antisymmetric by card-id order. (Correction, 2026-07-07: the "8-tick gap"
    originally reported here was inflated by the servo-starvation bug fixed
    below — with the servo healthy the TRUE steady-state direction asymmetry is
    only ~3 ticks (the J5 sync-path capture delay), so `-C` is essentially
    unnecessary on this rig; it remains available as a manual per-rig tweak.)
    Arm AFTER the servo converges — an arm during a startup transient captures a
    large un-settled offset.

  - **Cross-cutting (whole-system) review — no P0.** A system-level pass
    (end-to-end secret/auth/privilege, cross-thread concurrency, failure-mode
    recovery, fd/mem/DMA lifecycle across module boundaries, generator↔consumer
    contract consistency, adversarial data-plane timing) found the system
    robust: production control socket fail-closes, proxyd is a stateless
    secret-less relay with thread caps + timeouts, `config.load` rolls back and
    reports out-of-sync honestly, `flow_meta` is 1:1 with the config,
    the DMA in-band header/length contract matches host↔RTL, and tinet is
    hardened. Two residual items, neither a code bug:
    - The `pktwyrm --host` unverified-TLS MITM exposure is the **owner-accepted,
      already-documented lab tradeoff** (see `docs/design/web-gui.md`) — no
      change.
    - **`test.arm` / `config.load` are not hitless** — `program_backends` pulses
      the data-plane soft reset (intentional, to avoid wedging a reprogram over
      a running plane) and the card worker's DMA slow path isn't paused around
      it, so slow-path punt/inject/forward traffic takes a brief hit. Measured
      on HW (07:00.0, build 0x6a4a18ad): rapid reloads during a control-plane
      ping across the DUT gave ~23 % transient loss, recovering cleanly (no
      wedge, no error latch). Documented in `docs/design/rpc-protocol.md` as a
      by-design characteristic; a worker-quiesce to make reload closer to
      hitless is a possible future improvement (not built — it only narrows the
      inherent DP-reset window and there's no safety impact).
  - **Tooling / kernel / CI hardening (part-review #8).** Scope: pktwyrm-tinet,
    kernel skeleton, CI, docs. None touch the FPGA data path (validated by unit
    tests + the kernel build, not card HW). Three fixes:
    - **P1: `pktwyrm-tinet` root lifecycle commands no longer trust a tamperable
      out-dir.** `up`/`down`/`conf` run as root and pipe a `tinet`-generated
      shell script (named by the state file under `--out-dir`) to `sh`. With the
      documented `/tmp/lab-frr` workflow, a local user who pre-creates or can
      write that dir could plant a hostile state / tinet YAML → root command
      execution. Now: `up` creates the out-dir `0700` root-owned; all three
      commands refuse an out-dir not owned by the invoking (root) user or that
      is group/world-writable, refuse a state whose `tinet_yaml` resolves
      outside the out-dir, and `write_state` writes atomically at `0600`. Tests
      + a getting-started security note added.
    - **P2: the kernel probe validates BAR0 length before reading CSRs.**
      `pw_probe` read up to `PW_REG_NUM_FLOWS` without checking
      `pci_resource_len(pdev,0)`; a short/partial BAR (malformed endpoint, wrong
      bitstream, ID collision) would be an out-of-range MMIO read. Now rejected
      with `-ENODEV` + a `dev_err` before the first `ioread32`.
    - **P2: the CI kernel-module build is deterministic.** It installed
      `linux-headers-$(uname -r)` (often unavailable on the Azure runner kernel)
      and skipped if missing, so `kernel/` compile regressions could land
      unnoticed. It now builds against `linux-headers-generic` with a pinned
      `KDIR`, and fails if that isn't installed.
    - No P0. sw test 476/476, tinet 41, kernel builds, check-schema 20 green.
  - **RTL data-plane SAF timing-contract fix (part-review #6).** Scope: RTL
    data-plane / DMA. **P1 (bitstream rebuild required):** `pw_frame_saf`'s
    store-and-forward buffer takes its keep/drop decision one cycle after the
    frame's `tlast` and holds only a SINGLE speculative frame. But
    `pw_data_plane_axis` fed it the RAW ingress stream while the classifier
    decision (`rx_kv_d`) lands `tlast + 8` cycles later (parser is 4-stage —
    `eof_q`→`validA`→`validA2`→`key_valid` — plus the +4 hash-classifier
    realignment). So back-to-back frames (line-rate min IFG ≪ 8 cycles) stream
    into the SAF before the prior frame's decision, and a prior DROP's rollback
    (`wr_spec ← wr_commit`) discards the FOLLOWING FORWARD/PUNT frame's already
    buffered beats → forward/punt frame corruption, loss, or a drain stall. It
    was latent because the loss=0 line-rate test is pure TEST_RX (SAF output
    unused) and cRPD forward/punt is sparse (gaps ≫ 8 cycles); a line-rate
    forwarding workload (or forward/punt interleaved with drop/test on one
    ingress) would hit it. **Fix:** delay the stream into the SAF by 7 cycles so
    its `tlast` lands at `+7` and the decision at `+8 = tlast+1`, restoring the
    module's contract (`pw_frame_saf` itself is unchanged and correct). A
    constant delay preserves inter-frame gaps, so the MAC's "≥1 idle cycle
    between frames" invariant still holds; `frame_ts` is snapshotted from the
    delayed stream so punt metadata stays frame-aligned. The extra registers are
    FFs (not LUTs), negligible for fit. Reproduced + verified in sim: a new
    `tb_data_plane_axis` scenario sends a DROP frame immediately followed by a
    FORWARD frame and asserts the FORWARD frame emerges intact (fails at delay 4,
    passes at 7). sim_all green, Verilator lint (phase1 + phase3 core) OK.
    **Re-check (1 follow-on P2):** the new delay pipeline + `frame_ts` state now
    reset with `dp_rst_n` (the datapath soft-reset), not the global `rst_n`, so a
    `dp_soft_rst` mid-forward/punt flushes the delay line together with the SAF
    it feeds (they were in different reset domains, so a soft reset would have
    leaked pre-reset delayed beats into the emptied SAF). `pw_frame_saf` also
    now refuses to commit a **zero-beat** "keep" (`wr_spec == wr_commit`) — the
    only way that arises is a reset-boundary race, and committing it would push
    a descriptor the drain can never advance (a stuck-descriptor wedge on the
    very reset meant to recover from a wedge). SAF unit test covers the
    zero-beat guard (bare keep drains nothing + the next frame still drains).
    **Re-check #2 (1 follow-on P2):** if `dp_soft_rst` releases MID-frame the
    delay line would feed the SAF the frame's TAIL beats (its head was dropped
    during reset), and that frame's still-in-flight decision could then commit a
    PARTIAL forward/punt frame (the 0-beat guard doesn't catch it — beats are
    present). Added a per-port `rxd_armed` gate: after `dp_rst_n` the delay line
    holds intake off until the raw stream goes idle once (a clean frame
    boundary), then stays armed. With the 7-cycle delay + the 0-beat guard, the
    straddling frame's decision reaches the empty SAF before the next frame's
    beats propagate through the delay, so it drops cleanly and the next whole
    frame forwards intact. New `tb_data_plane_axis` scenario asserts a whole
    frame forwards after a `dp_soft_rst`. sim_all (30 PASS blocks) green, lint OK.
    **HW-VALIDATED (build_id 0x6a4a18ad):** gated Vivado build met all timing
    (dp_clk WNS +0.204 ns, axi_aclk +0.451 ns, "all user specified timing
    constraints are met"), LUT 94.94% (154493/162720, +0.13% for the delay
    line — fits), registers 36.08%. Flashed to 07:00.0 + ICAP-rebooted; on the
    new bitstream a loopback TEST_RX flow ran loss=0 (tx/rx 486k) and a ping
    ACROSS the DUT (exercising the SAF punt path both ways: inject → DAC → punt)
    was 200/200 0% loss, drops 0, FCS 0, LED clean. (Part-review #7 —
    top/board/CSR/PCIe-bridge/control modules — found no issues, so this is the
    only RTL change this round.)
  - **CLI + gateway + GUI hardening (part-review #5).** Scope: `pktwyrm`,
    `packetwyrm-proxyd`, GUI `index.html`. Six fixes:
    - **P1: `pktwyrm --host` HTTPS request can't over-read the stack.**
      `https_rpc_call` built the request with `snprintf` into a fixed buffer but
      used the returned length (which is the *would-be* length) in the
      `SSL_write` loop, so a near-`PW_IPC_FRAME_MAX` body could send stack bytes
      past the buffer onto the wire. It now rejects a truncated `snprintf` and
      an oversize body up front.
    - **P2: `pktwyrm --host` validates the HTTP response.** It now requires a
      `200` status, rejects a truncated (buffer-filling) response, and enforces
      a declared `Content-Length` exactly — a 4xx/5xx gateway/relay error or a
      short read is no longer handed up as a daemon reply.
    - **P2: the GUI keeps the secret in `sessionStorage`, not `localStorage`.**
      Per-tab, cleared when the tab/browser closes (and the old persistent
      `localStorage` copy is removed on load) — it no longer lingers on disk to
      widen a future XSS's blast radius.
    - **P2: `packetwyrm-proxyd` frees the listen socket + TLS context on a
      bind/listen failure** (was a leak on the error path).
    - **P3: `parse_listen` rejects a trailing-junk port** (`8443abc`) via a
      strict `strtol` parse instead of `atoi`.
    - **P3: `pktwyrm --host` parses `HOST[:PORT]` without mangling IPv6** —
      `[v6]:port` / bare `[v6]` are handled, a bare IPv6 literal isn't sliced by
      `strrchr(':')`, and an over-length host is rejected (no silent truncation
      to a different target).
    - No P0; no direct DOM-XSS found (GUI renders responses via `textContent`).
      **HW-validated on arran 07:00.0 (build 0x6a48854f):** loopback measured
      flow `tx→DAC→rx` **loss=0** (tx/rx 485k, latency 30–31 ticks), and
      `pktwyrm --host` over HTTPS through `packetwyrm-proxyd` returned live card
      + flow stats; `--listen …:PORTabc` correctly refused. sw test 476/476,
      e2e+proxyd 35, check-schema 20, sim_all green.
  - **`packetwyrmd` daemon hardening (part-review #4).** Scope:
    `sw/packetwyrmd/src/main.c`. Seven fixes:
    - **P1: `config.save` no longer follows a symlink at its temp path.** It
      wrote a fixed `<env>.tmp` with `open(O_CREAT|O_TRUNC)`, which follows a
      symlink — a local user with write access to the config directory could
      pre-plant one and make the root daemon truncate/write an arbitrary file.
      It now `mkstemp`s a uniquely-named temp in the same directory (`O_EXCL`,
      0600, no symlink follow), applies the preserved mode/owner, then renames.
    - **P1: `setup_taps` can't overflow the TAP table.** `taps[]` is a fixed
      `PW_HOST_PLANE_MAX_BINDINGS` (32) array, but the per-card bind limit
      doesn't bound the *global* count (N cards × per-card can exceed 32), so a
      config with enough logical interfaces overran the stack array. `setup_taps`
      now takes a `max_taps` and refuses to exceed it.
    - **P2: OOM is handled, not dereferenced.** `setup_taps` checks the
      `calloc`/`pw_host_plane_init` result (frees + fails cleanly); `config.load`
      NULL-checks `pw_program_new()`/`pw_config_new()` and returns
      `out of memory`.
    - **P2: `setup_taps` rewinds on a fatal failure** (closes the TAP fds it
      opened + frees the host-planes) via a `goto fail` cleanup, rather than
      relying on process exit to reclaim them.
    - **P2: `test.arm` doesn't clear counters when re-programming hard-fails.**
      A failed `program_backends` (card drop / BAR error / partial apply) used
      to still `STATS_CLEAR` every card and report only a `failed` count — a
      failed arm looked armed. It now skips the clear and returns
      `programmed:false`.
    - **P3: RPC dispatch rejects a non-object request and a non-string `rpc`.**
      A top-level array/scalar, or an `rpc` field that isn't a string, is
      refused rather than silently stringified into an unintended method name.
    - **Re-check (1 follow-on): the new non-object branch leaked the request.**
      `json_object_put(req)` sat inside the dispatch `else` block, so the
      just-added "request must be a JSON object" branch never freed its
      (non-NULL) `req` — a repeated `[]`/`"x"` frame slowly leaked daemon
      memory. The free is now common post-processing (`if (req)
      json_object_put(req)`), reached on every path.
    - No P0. sw test 476/476, e2e+proxyd 35, check-schema 20, sim_all green.
  - **libpacketwyrm device-driver / IO hardening (part-review #3).** Scope:
    pci/tap/sfp/spi_flash/gpio_sync/ipc. Eleven fixes:
    - **P1: SPI flash — 24-bit address range validated.** `pw_flash_program`
      rejects `offset ≥ 16 MB`, `len > 16 MB`, or `offset+len > 16 MB`
      (`PW_E_OUT_OF_RANGE`, computed in 64-bit) — `addr3()` silently dropped
      high bits, so an out-of-range write could erase/program the WRONG region.
    - **P1: SPI flash — page-program no longer crosses a physical page.** For a
      non-256-aligned offset the first chunk is now clamped to the bytes left in
      that page; a page-program overrun wraps to the page start on most SPI NOR
      and would corrupt the page head.
    - **P1: TAP interface names are validated, not truncated.** `pw_tap_open` /
      `set_up` / `set_mac` / `set_mtu` reject a name `≥ IFNAMSIZ`
      (`PW_E_INVAL`) instead of `strncpy`-truncating — a truncated name targets
      a *different* netdev.
    - **P1: SFP I2C CSR errors propagate.** A latched-error flag in the bit-bang
      bus turns a mid-transaction BAR/VFIO `write32`/`read32` failure into
      `PW_E_IO` from `pw_sfp_read`/`pw_sfp_write`, instead of reading it as
      ACK=0 / data=0 and reporting a successful transfer of zeros.
    - **P1: `pw_ipc_listen` validates the path before touching the filesystem
      and only unlinks a socket.** It no longer `unlink()`s before the length
      check, and refuses (`PW_E_IO`) to replace a non-socket at the path — the
      root-run daemon won't clobber a regular file/dir sharing the name.
    - **P2: `pw_sfp_read` bounds its range to the 256-B page** (matched
      `pw_sfp_write`).
    - **P2: `pw_flash_read_id` NULL-checks its output.**
    - **P2: `pw_gpio_sync_write_correction` bounds the slot** to the flow-table
      capacity (a wild `slot*8` could write past the correction table into the
      flow-id-map window).
    - **P2: IPC writes use `send(MSG_NOSIGNAL)`** so a peer close surfaces as
      `PW_E_IO` rather than SIGPIPE-killing a library user that hasn't ignored
      it.
    - **P3: `logical_if.netns` is rejected at validate** (parsed but the TAP
      layer isn't namespace-aware — was silently ignored, leaving the TAP in
      the daemon's namespace).
    - **The SPI-flash and SFP-I2C serialization contract is documented** in
      `spi_flash.h` / `sfp.h` (not internally synchronized; the caller — the
      daemon's single-threaded control loop — serializes per-card access; the
      card worker never touches those CSRs). A cross-process race is an operator
      hazard no in-process lock addresses.
    - **Re-check (1 follow-on):** (P2) `pw_sfp_probe` now distinguishes a
      CSR/backend fault from an empty cage. The SFP error-propagation fix above
      made a CSR failure return `PW_E_IO` — the same code an I2C NAK (no module)
      returns — so `probe` would report a BAR/VFIO fault as "no module". The
      I2C-error latch now yields `PW_E_BACKEND` (a hard error `probe` propagates)
      while an actual NAK stays `PW_E_IO` (empty cage). A failing-CSR-backend
      unit test asserts `pw_sfp_probe` does not return `PW_OK`.
    - **Re-check #2 (same finding, remaining path):** the early NAK-returns in
      `pw_sfp_read`/`pw_sfp_write` returned `PW_E_IO` *before* the final
      `b.err` check, so a CSR fault coinciding with an apparent NAK (ACK bit
      reads high) still mis-reported as an empty cage. Every early NAK-return
      now prioritizes `b.err` (`return b.err ? PW_E_BACKEND : PW_E_IO`), and the
      ACK-poll loop breaks + reports `PW_E_BACKEND` on a latched fault. A second
      unit test (write32 fails, read32 returns SDA-high) covers the early path.
    - No P0. sw test 476/476, e2e+proxyd 35, check-schema 20, sim_all green.
  - **libpacketwyrm config/flow-compiler hardening (part-review #2).** Eight
    fixes in the config/validate/compile layer:
    - **P1: a cross-card background (load) flow no longer aliases a real flow's
      RX slot.** It speculatively numbered `rx_local_flow_id` from
      `rx_cp->n_flow_rows` but then returned without appending an RX row, so a
      later real flow on the same RX card reused that slot — and the daemon's
      `servo_lat_correction` (which writes every cross-card flow's slot) would
      corrupt the real flow's correction, plus `flow.stats` reported the wrong
      RX counters. `pw_flow_meta` gains `rx_slot_valid` (false for background);
      the compiler points a background flow's `rx_local_flow_id` at its TX slot
      and the daemon skips `!rx_slot_valid` flows in the servo, priming,
      `flow.stats` RX read, and `flow.hist`. Unit test asserts the flag + no
      slot collision.
    - **P1: the flow compiler fails early at flow-table capacity.** `append_flow`
      grew rows unboundedly, so a config with >`PWFPGA_FLOW_TABLE_ROWS` flows on
      a card compiled into a program with out-of-range `local_flow_id`s that
      only `pw_program_card_tables` would reject at write time. `compile_one_flow`
      now returns `PW_E_NO_RESOURCES` (with a per-flow diagnostic) when either
      the TX or RX card is at capacity.
    - **P2: duplicate YAML mapping keys are rejected** (was silent first-wins —
      a flow with two `id:`/`traffic:` lines dropped one without warning).
    - **P2: multiple top-level YAML documents are rejected** (was: the parser
      stopped at the first `DOCUMENT_END`, silently ignoring trailing docs).
    - **P2: unknown TOP-LEVEL config keys are rejected** (`flowss:`, `systm:` →
      parse error via a new allow-list check); the `config.h` doc is corrected
      to state that nested-mapping keys are still ignored (JSON schema is the
      authoritative allow-list) rather than over-claiming full rejection.
    - **P2: `l2.pcp` is range-checked 0..7** (802.1Q PCP is a 3-bit field; 8..255
      slipped through before).
    - **P2: background flows reject `measurements`** at validate (TX-only; loss/
      latency/jitter can't be measured — was silently unmeasured at runtime).
    - **P3: `pw_parse_mac` rejects trailing junk / extra octets** (`%n`-checked
      full consumption), matching the earlier `pw_parse_u64` hardening.
    - **Re-check (3 follow-ons from the above):** (P2) `pw_stats_aggregate()`
      now honors `rx_slot_valid` too — a background flow reports
      `latency_valid=false` and zero RX-derived counters even if the caller
      passes bogus RX stats (the library API matched to the daemon contract).
      (P2) the `flows` RPC (`build_flows`) reports `latency_valid:false` +
      `latency_method:"none"` + a new `background` boolean for background flows,
      so it agrees with `flow.stats`/`flow.hist`. (P3) the multi-document
      rejection now counts document-starts instead of `root != NULL`, so a
      stream whose *first* document is empty (`---\n---\nsystem:…`) is still
      rejected. Tests cover all three.
    - No P0. Build clean, sw test 461/461, e2e+proxyd 35, check-schema 20,
      sim_all green.
  - **libpacketwyrm backend/DMA boundary hardening (part-review #1).** Seven
    defensive fixes at public-API boundaries (the daemon's compiler already
    constrains normal inputs; these stop a corrupt/hand-built input from
    mis-programming the FPGA):
    - **P1: `pw_program_card_tables()` now validates the program up front.**
      Rejects (`PW_E_INVAL`) counts over the CSR-window capacities
      (`n_fc_cmps/udfs/rules`, `n_hash_entries`) and indices past their windows
      (map `flow_id ≥ FLOWID_MAP_DEPTH`, hash `index ≥ HASH_DEPTH`), plus
      non-zero-count/NULL-array pairs. Without this a wild index became a CSR
      offset that could alias a *different* in-BAR window (the per-write size
      check only catches offsets past the BAR end). Unit test asserts the
      rejections.
    - **P1: BAR row/lfid offsets computed in 64-bit.** `bar_flow_write` /
      `bar_flow_stats_read` / `bar_flow_hist_read` / `bar_port_stats_read`
      built `window + id*stride` in `uint32_t`, so a huge `row`/`lfid` could
      wrap to a small value that passed the range check and aliased another
      window. All windowed accessors now route through a new `csr_range_ok()`
      helper that computes in 64-bit **and** accounts for `csr_off` (the actual
      access is `csr_off + off`, which the old `base + len > size` checks
      ignored — P2, harmless at today's `csr_off = 0` but wrong for the probed
      `+0x10000` layout).
    - **P2: C2H (punt) channel-status errors are now observed.** `dma_slow_path_rx`
      reads `PWFPGA_XDMA_CH_STATUS`; on `STAT_ERR` it rate-limit-warns and clears
      the latched error (so a stalled punt is visible in the log instead of
      looking idle). It deliberately does **not** stop/re-arm — the
      continuously-armed ring's re-arm timing is fragile (documented history),
      so recovery stays a manual restart.
    - **P2: `pw_stats_aggregate()` rejects sizes that would wrap** (`n_flow_meta
      * 2`, `sizeof(*out) * n_flow_meta`) + NULL `flow_meta` guard, before the
      capacity checks — closes an OOB read/write on a corrupt count.
    - **P3: fake backend matches the real backend's input contract** —
      `fake_flow_write` rejects NULL `f`; `fake_slow_path_tx` rejects
      `frame==NULL && len>0` (no memcpy-from-NULL).
    - **P3: `pw_vfio_map_dma()` enforces its documented page-alignment**
      (`vaddr`/`len` vs `_SC_PAGESIZE`) and IOVA-range non-wrap, returning
      `PW_E_INVAL` instead of flattening a misaligned request to an opaque
      ioctl `PW_E_IO`.
    - **P1 (re-check): per-window index ceilings, not just the BAR.** The first
      pass fixed 32-bit wrap + `csr_off`, but a valid in-BAR offset could still
      alias the *adjacent* window (flow-table `row=64` → histogram window base;
      a large histogram `lfid` → stats window). Added `PWFPGA_FLOW_TABLE_ROWS`
      / `FLOW_HIST_SLOTS` / `FLOW_STATS_SLOTS` capacity macros (csr.h) and bound
      each windowed accessor to its own window; `pw_program_card_tables` rejects
      `n_flow_rows` over the flow-table capacity and clamps the
      invalidate-to-capacity loop so a misreported `num_local_flows` can't
      alias either. Unit test asserts the row-over-capacity rejection.
    - **P1 (re-check #2): the last flow row stays usable.** The first ceiling
      derived the row count from the flow-commit register and required the full
      256-B *stride* to fit before it → 63, wrongly rejecting the 64th row on a
      64-flow card. But the commit register sits in the unused tail of row 63's
      slot (row 63's 244-B write ends at 0x9FF4, before commit at 0x9FFC), so
      all 64 rows are valid. `PWFPGA_FLOW_TABLE_ROWS` is now derived from the
      next window (0xA000) = 64, and `bar_flow_write` bounds by the *actual*
      `sizeof(*f)` extent vs the commit register (keeps row 63, refuses row 64,
      and catches a future struct-growth overrun). BAR-backend test asserts
      row 63 accepted / row 64 rejected.
    - No P0 found; worker/main thread-safety in this layer (atomic host-plane
      counters, mutex'd fake FIFO, worker-owned BAR DMA state) held up.
  - **`ipc_listen_connect` unit test honors `$TMPDIR` (review #11).** The test
    hard-coded `/tmp/pw-ipc-test-<pid>.sock`; in a sandbox / CI runner where
    `/tmp` is not bindable for `AF_UNIX` (`bind()` → `PW_E_IO`) the test failed
    even though the IPC code is correct. It now binds under `$TMPDIR` (falling
    back to `/tmp`) and quietly skips if the resulting path would exceed
    `sun_path` (~108 B) — a portability guard, not a code change. `make -C sw
    test` no longer depends on `/tmp` being bindable. It also surfaces
    `errno`/`strerror` + the path on a listen/connect failure, and — when
    `bind()` is denied outright by the environment (`EPERM`/`EACCES`/`EROFS`,
    e.g. a seccomp-restricted sandbox) — skips gracefully like the TAP test
    does on missing `CAP_NET_ADMIN`, while any other errno still fails the
    assert so a real bind regression is caught. Review #11 otherwise found no
    P0/P1 (this was the sole finding, a P2 test-portability nit).
  - **Control-socket default path unified to `/run` (review #10).** The
    compile-time default (`PW_IPC_DEFAULT_PATH`), the `config.c` fallback, docs,
    README, and the example env config all wrote `/var/run/packetwyrm/packetwyrmd.sock`
    while the shipped systemd units use `/run/packetwyrm/packetwyrmd.sock`.
    `/var/run` is a symlink to `/run` so the two resolve identically, but the
    mismatch was confusing; everything now uses `/run/...` to match packaging.
    No behavior change. Review #10 otherwise found no P0/P1 (the remaining
    flagged items are the owner-accepted `pktwyrm --host` unverified-TLS lab
    tradeoff, already documented, and the documented kernel skeleton).
  - **Background-flow `flow_meta` fix + proxyd loopback default (review #9).**
    - **P1: a background (load) flow left its `flow_meta` zero-initialized.** The
      flow compiler filled `prog->flow_meta[i]` *after* the background flow's
      early return, but the daemon requires `cfg->flows[i]` ↔ `flow_meta[i]` to
      be 1:1 — so `flows`/`flow.stats` RPCs, `test.start`/`test.stop`, and the
      `config.load` quiesce all read flow_id 0 / card 0 / slot 0 for a background
      flow (wrong card/enabled, wrong stats slot, un-quiesceable). `flow_meta` is
      now populated before the early return (`latency_valid=false`, TX-only);
      unit test asserts the background flow's meta id/slot.
    - **P3: the shipped `packetwyrm-proxyd` unit binds `127.0.0.1:8443` by
      default.** It bound `0.0.0.0`, which correctly fail-closes without a
      `system.secret` — but the first-install seeded config has none, so proxyd
      failed to start out of the box. Loopback is a clean default; exposing it is
      a deliberate opt-in (set a secret + `--listen 0.0.0.0:8443`).
  - **Stats-counter data race + proxyd Content-Length + TLS-tradeoff docs
    (review #8).** Three items:
    - **P2: host-plane stats counters are now atomic.** The per-binding
      punt/inject counters were plain `uint64_t` incremented by the card worker
      thread while the main thread read them for the stats snapshot — a C data
      race (UB / torn 64-bit reads). They are now `_Atomic uint64_t` (the `x++`
      RMW and the stats read are well-defined); ordering is not relied on.
    - **P3: proxyd parses `Content-Length` strictly.** It used `strtoul` at any
      offset with no validation; it now matches only at a header-line start,
      requires a purely-numeric value (digits then CR/LF), rejects overflow, and
      rejects a duplicate `Content-Length` (a request-smuggling vector behind a
      reverse proxy).
    - **P1 (accepted tradeoff, documented): `pktwyrm --host` unverified TLS.**
      The remote channel is encrypted but not authenticated (self-signed,
      unverified), so a MITM could capture the secret. Kept as an accepted lab
      tradeoff (use over a trusted network / SSH tunnel / VPN) — the one-time
      warning now spells out the MITM risk, and `web-gui.md` documents it with
      the mitigations; cert/fingerprint pinning is tracked as a future addition.
  - **First-install config seed + proxyd relay timeout + kernel CI (review #7).**
    "No serious issues"; three P2/P3 + CI-gap items:
    - **P2: the shipped unit's config file is now seeded on first install.**
      `packetwyrmd.service` runs `-c /etc/packetwyrm/packetwyrm.yaml`, but
      `make install` only shipped `*.yaml.example`, so a fresh `systemctl start`
      failed on a missing config. `install` now seeds `packetwyrm.yaml` from
      `single-card.yaml` **only if absent** (0640; never clobbers operator
      edits) and the post-install note says to edit it.
    - **P3: the proxyd→daemon relay is now bounded by a timeout.** `daemon_relay`
      connected and read the daemon's reply with no timeout, so a busy/wedged
      (single-threaded) daemon could pin a proxyd worker — and eventually all of
      `PROXYD_MAX_THREADS` — indefinitely. It now sets a 10 s
      `SO_RCVTIMEO`/`SO_SNDTIMEO` on the daemon socket.
    - **CI gap: the kernel skeleton is now built in CI** (best-effort — installs
      the runner's `linux-headers`, builds if kbuild is present, skips gracefully
      otherwise) so a compile break (like the earlier `pci_dev` mistype) is caught.
  - **Lab-tool safety + concurrency contract + injection guards (fresh-context
    review #6).** No P0 blocker (all CI green); one P1 + several P2/P3:
    - **P1: `pktwyrm-tinet down` could kill an unrelated process.** `LabState`
      stored only the daemon PID and `pid_alive()` was a bare `os.kill(pid,0)`;
      a stale state file whose PID was recycled would let `down` (run as root)
      SIGTERM/SIGKILL a different process. The state now also records the daemon's
      `/proc/<pid>/stat` starttime, and up/down/conf verify identity
      (`daemon_alive_and_ours`: starttime + a packetwyrmd cmdline) before acting —
      a recycled PID is never signalled. Regression test added.
    - **P2: documented the backend concurrency contract** (`backend.h`): a card's
      ops run from both its worker thread (slow path) and the main thread
      (control RPCs); a backend with shared mutable state must lock internally.
      The fake backend now mutex-guards its slow-path FIFO (the one genuinely
      shared structure); the BAR backend's worker/main state is disjoint
      (documented) so it needs none.
    - **P3: `pktwyrm-tinet` validates lab-YAML values that reach FRR config.**
      router name (charset), `router_id`/neighbor (IP), `network` (CIDR) are now
      validated at load, so a value with a newline/control char can't inject FRR
      directives (shell was already `shlex`-quoted). Injection test added.
    - **P4: doc drift fixed** — `risks.md` claimed a headless `make synth` CI job
      (CI is Verilator sim + lint, no Vivado); `daemon.md` process model now marks
      the `epoll`/SPSC/stats-aggregator design as target vs the implemented
      main-thread `poll()` + per-card workers.
    - **P5: kernel skeleton** `struct pw_card.pci` retyped `pci_dev __iomem *` →
      `pci_dev *` (a PCI device pointer, not MMIO).
  - **Operational-safety hardening (fresh-context review #5).** No P0/P1 found
    (all CI targets pass); four P2/P3 operational items fixed:
    - **proxyd refuses `--no-tls` on a non-loopback bind.** With
      `--no-tls --listen 0.0.0.0:…` the access secret (in the JSON body) would
      cross the network in plaintext even when the daemon requires one. It now
      refuses unless `--insecure-no-auth` (or a loopback bind); `--no-tls` on
      127.0.0.1 (localhost / SSH tunnel) is still fine.
    - **`config.load` topology check compares the actual binding, not just ids.**
      `same_topology` only compared card/lif *ids* + counts, so a combined YAML
      that kept the ids but changed a PCI BDF, a port's `global_port`, or a lif's
      `name`/`vlan`/`global_port`/`mac` was accepted as "same topology" — the env
      part silently discarded, flows applied on the *old* topology, a false
      success. It now also compares pci/ports and lif name/vlan/global_port/mac.
    - **`scripts/check-schema.sh --strict`** (used by CI) fails instead of
      skipping when `python3`/`yaml`/`jsonschema` are missing, so a future CI
      change that drops the deps can't silently stop catching schema drift.
    - **`pktwyrm-tinet` no longer leaks the daemon log fd** — `_start_daemon`
      now opens it in a `with` block so the parent's copy is closed on both the
      success and error paths (the child keeps its inherited dup).
  - **Config-name consistency + JSON-schema catch-up (fresh-context review #4).**
    A fourth from-scratch review found:
    - **`pktwyrm-tinet` ignored a custom `logical_interfaces[].name`.** The daemon
      names the TAP after the lif's `name` (or synthesizes `tap-pw-p<gp>-v<vlan>`
      when absent); the lab tool always synthesized the name, so a custom-named
      lif made the tool wait for the wrong netdev and time out. It now mirrors the
      daemon (use `name` if set, else synthesize).
    - **The validator now rejects duplicate `logical_if` names and over-length
      names.** The name becomes the Linux TAP netdev name (IFNAMSIZ), so two lifs
      with the same name would collide and a name ≥ 16 chars would be silently
      truncated — the comment claimed name-dup was checked but only `id` was.
      Added both checks + a `validate_lif_name_rules` unit test.
    - **JSON schema caught up to the split env/test config + Phase 3 flow
      features.** The schema still required a single combined file
      (`system`+`cards`+`logical_interfaces`+`flows`, `udp` mandatory) and lacked
      `forwards`, `system.secret`, and the flow keys `tcp` / `ipv6` / `modifiers`
      / `classify` / `encap` / `rx_expect` / `background` / `frame_template` /
      l2 `ethertype`, so only 2 of the 20 example configs validated. Made it
      split-aware (no section strictly required; env-only / test-only / combined
      all valid) and added the missing properties + a `forward` def. **All 20
      `configs/examples/*.yaml` now validate**, and `scripts/check-schema.sh`
      (run in CI) was broadened from 2 files to every example, so schema drift is
      actually caught going forward.
  - **Packaging / CI-coverage / docs fixes (fresh-context review #3).** A third
    from-scratch review (Codex ran the CI targets + a staged install) found
    coverage gaps and a shipped-unit config bug:
    - **`config.save` would fail under the shipped systemd unit.**
      `packetwyrmd.service` has `ProtectSystem=strict` with `ReadWritePaths`
      that omitted `/etc/packetwyrm`, so the atomic env-file rewrite
      (`config.save`, GUI/CLI env edit) would hit a read-only `/etc` — a failure
      the non-systemd e2e can't see. Added `/etc/packetwyrm` to `ReadWritePaths`.
    - **FPGA lint now covers the Phase 3 production data-plane core**, not just
      the Phase 1 top. Added `scripts/lint-phase3.sh` (Verilator lint of
      `pwfpga_top_phase3`: data plane + DMA slow path + classifiers + GPIO/ICAP/
      SPI, with the taxi submodule) and wired it into `make lint` and the CI step
      (renamed to reflect phase1 + phase3-core; the vendor-heavy phase3 *board*
      wrapper stays a Vivado-synth check).
    - **CI now runs the `pktwyrm-tinet` unit tests and `scripts/check-schema.sh`**
      (added `python3` + `python3-yaml` + `python3-jsonschema` to the host job) —
      previously neither ran in CI, so tinet regressions and example-YAML vs
      JSON-schema drift could land unnoticed.
    - **Doc phase-drift corrected:** `project_phase3.tcl` header (said "Phase 2"),
      `fpga/as02mc04/README.md` ("make targets build the Phase 1 top" — the
      Makefile defaults to `PHASE=3`), and `docs/design/architecture.md` (listed
      cross-card latency as out-of-scope "no clock sync" though it's implemented
      via J5 GPIO time-sync).
    - Noted (not code, HW/design): `pktwyrm --host` TLS is unauthenticated
      (self-signed, lab tradeoff — CA/fingerprint pinning is a future option),
      and Phase 3 RTL changes still want a Vivado `report_cdc`/timing gate.
  - **proxyd request-parse memory safety + doc/tooling fixes (fresh-context
    review #2).** Another from-scratch review (Codex, empty context, ran the CI
    targets) found:
    - **proxyd HTTP request-line parse could read past the buffer.**
      `read_request()` filled a `PROXYD_REQ_MAX` buffer with no NUL terminator,
      then `serve()` ran `sscanf(buf, "%7s %255s", …)` on it as a C string — a
      malformed request with no whitespace/NUL in the received bytes could scan
      past the received data into adjacent heap (DoS / info-exposure on a
      network-facing process). The buffer is now `PROXYD_REQ_MAX + 1` and
      NUL-terminated at the received length before parsing.
    - **`pktwyrm-tinet up` no longer leaks containers on a mid-bringup failure.**
      If `tinet conf` failed after `tinet up` succeeded, the netns/containers
      leaked (no state file is written on that path, so `down` couldn't clean
      them). `cmd_up` now best-effort `tinet down`s on the exception path.
    - **README / `daemon.md` / `csr-map.md` brought in line with the DMA slow
      path.** They still described the slow path as the BAR-polled punt/inject
      windows, implied a BAR-open auto-fallback to the fake backend (it needs
      `-F`), and listed cross-card latency as *rejected* (it's supported via J5
      time-sync). Updated to: PCIe-DMA slow path (`pw_dma_slowpath`, the legacy
      CSR windows are non-DMA-bitstream only); fake backend only with `-F`;
      cross-card latency supported.
  - **CI-breaking FPGA lint fix + input hardening (fresh-context review).** A
    from-scratch review (Codex, empty context) that actually RAN the CI targets
    caught three items the prior static rounds missed:
    - **FPGA `make lint` was FAILING on main (CI red).** The DMA slow-path work
      rewired `pcie_axi_lite_bridge` to the XDMA **AXI-Stream** ports
      (`m_axis_h2c_*_0` / `s_axis_c2h_*_0`) but the Verilator lint stub
      `pcie_gen3_stub.sv` still declared the old **MM master** ports (`m_axi_*`)
      → 10 `PINNOTFOUND` errors; and `pwfpga_top_phase1` didn't connect the
      bridge's new DMA stream ports → `PINMISSING`. Re-synced the lint stub to
      the AXI-Stream IP (dropped `m_axi_*`, added the H2C/C2H AXIS ports) and
      tied those ports off in the phase-1 top. `make -C fpga/as02mc04 lint` is
      green again (the `rtl-sim` CI job runs it).
    - **Unsigned config parser accepted negatives / overflow.** `pw_parse_u64`
      (base for u32/u16/u8) called `strtoull` without rejecting a leading `+/-`
      or checking `ERANGE`, so `rate_bps: -1` or an overflowing literal became a
      huge value (an unbounded rate/count). It now rejects a sign, an empty /
      underscores-only string, no-digit / trailing junk, and `ERANGE`.
    - **`pktwyrm-tinet` shell-quotes YAML-derived values.** The lab emitter builds
      shell fragments run as **root** (`tinet … | sh`); router/TAP names, addrs
      and MTU are now `shlex.quote`d so a crafted lab YAML can't inject commands.
      New unit tests for the quoting; the golden was regenerated.
  - **`config.save` mode-apply is now fatal (9th full-codebase review).** The
    tmp-file `fchmod` (which carries the env file's mode — the file holds
    `system.secret`) ignored its return; a failure would leave a wrong-mode
    file. It now aborts the save (`close`+`unlink`+error) on `fchmod` failure;
    `fchown` (owner preservation) stays best-effort. (The 9th review otherwise
    found **no High/Medium issues** — this was the sole remaining Low item.)
  - **proxyd accept-timeout check (8th full-codebase review).** The gateway's
    per-connection `SO_RCVTIMEO`/`SO_SNDTIMEO` `setsockopt` returns were ignored;
    the worker now drops the connection (closes, exits the thread) if the DoS-
    guard timeout can't be armed — symmetric with the daemon's `set_conn_timeout`.
    (The 8th review otherwise found **no High/Medium issues** — this was the sole
    remaining Low hardening item.)
  - **IPC layer robustness (7th full-codebase review).** Three items in the Unix
    control-socket layer (`ipc.c`); SW-only, covered by unit + e2e (no data-path
    or validated-socket-behavior change, so no HW re-run):
    - **Over-length socket paths are rejected, not silently truncated.**
      `sockaddr_un.sun_path` is ~108 B while `system.control_socket` is 128 B, so
      a configured path could fit the config struct but overflow the socket API —
      binding/connecting to a *different* (prefix) path. A shared
      `fill_sockaddr_un` helper now rejects `path >= sizeof(sun_path)` with
      `PW_E_OUT_OF_RANGE` in both `pw_ipc_listen` and `pw_ipc_connect`; new unit
      test `ipc_path_too_long`.
    - **`chmod` on the socket is now fatal on failure.** The mode is the access
      ACL when no secret is set, so a silent `chmod` failure could leave the
      socket at the umask default; `pw_ipc_listen` now `close`+`unlink`+errors
      instead of `(void)chmod`.
    - **Stale IPC comments corrected** (`ipc.h`, `ipc.c`, the main.c socket
      comment) — they still described the old `0666` / "future daemon group"
      model instead of the shipped `0660 root:packetwyrm` (prod) / `0666` (-F).
  - **Socket-group ACL + proxyd packaging fix (6th full-codebase review) —
    HW-validated.** The previous round's 0660 control socket (root:root) broke
    the shipped `packetwyrm-proxyd` gateway, which runs unprivileged — a
    regression the review caught:
    - **The daemon now group-owns the production socket `root:packetwyrm`** (0660)
      so the unprivileged proxyd (User/Group=`packetwyrm`) reaches it via group
      membership; a local non-root, non-`packetwyrm` user still cannot. Done with
      a best-effort `chown` after listen (via `getgrnam`); if the group isn't
      installed the socket stays root-only with a warning. Dev/CI (`-F`) keeps
      `0666`.
    - **`packaging/packetwyrm.sysusers` now creates the `packetwyrm` USER**, not
      just a group (`g` → `u`). The proxyd unit runs `User=packetwyrm`, so a
      group-only entry failed the unit with "User packetwyrm not found" on a
      clean install. Verified with `systemd-sysusers` (creates user+group) on the
      rig; the daemon then chowns the socket to `root:packetwyrm` (confirmed
      `srw-rw---- root packetwyrm`).
    - **Docs/comments updated** for the 0660 model (`web-gui.md`,
      `rpc-protocol.md`, the proxyd unit comment) — they claimed `0666`.
    - **e2e packaging check:** the proxyd unit's `User=` must be created as a user
      in the sysusers file (guards the group-only regression).
  - **Daemon honesty & socket-privilege hardening (5th full-codebase review) —
    HW-validated.** Four items (2 Medium, 2 Low; no new High). Re-validated on
    07:00.0 (daemon restarted `-F`-less on the new binary — control socket now
    `srw-rw----` 0660 root:root, no false fatal, cRPD dual-stack control plane
    reconverged: v4/v6 ping 0 % loss, OSPFv2/v3 Full, IS-IS L1+L2 Up, BGP v4+v6
    Established):
    - **`config.load` no longer claims success when the rollback itself fails.**
      On a staging failure the daemon re-programs the previous config; that
      restore's return was discarded and the reply was always "previous config
      still running". Now, if the restore ALSO fails (real card drop / BAR fault /
      window mismatch), it returns "stage failed … AND rollback failed …; device
      may be OUT OF SYNC — re-arm (test.arm) or restart". e2e regression: a new
      fake-backend sticky fault mode (`PW_FAKE_FAIL_FLAG_STICKY`) fails both the
      staging and the rollback commit; the existing rising-edge `PW_FAKE_FAIL_FLAG`
      now fails only staging (rollback succeeds) so both paths are covered.
    - **Production control socket is 0660 (root-only), not world-writable.** The
      daemon runs as root, so a client that can write the socket gets
      root-equivalent device ops (flow control, config.save, flash.write). It is
      now created `0660` unless `-F` (dev/CI keeps `0666` so non-root tests work),
      on top of the `system.secret` check.
    - **`setsockopt` timeout failures are no longer ignored** — the accept path
      uses a `set_conn_timeout` helper and drops the connection (with a warning)
      if the DoS-guard timeout can't be armed, rather than proceeding unbounded.
    - **(noted) `TIMING-9` (Unknown CDC Logic)** in `fpga-known-warnings.md`
      still needs a `report_cdc -details` pass at the next bitstream sign-off —
      an investigation that requires a Vivado run (deferred, documented).
  - **Daemon availability hardening (4th full-codebase review) — HW-validated.**
    Five items where the single-threaded daemon could hang or come up
    unmanageable. Re-validated on 07:00.0 (daemon restarted on the new binary
    without `-F`, no false fatal on the real card + TAPs, cRPD dual-stack control
    plane reconverged — v4/v6 ping 0 % loss, OSPFv2/v3 Full, IS-IS L1+L2 Up, BGP
    v4+v6 Established):
    - **A stalled local IPC client can no longer wedge the main loop.** The
      control socket is 0666 and the daemon is single-threaded, so a client that
      sent a 4-byte length header and then stalled blocked the whole loop (servo,
      metrics, every RPC) forever — a pre-auth local DoS. Accepted control-socket
      (and Prometheus) connections now get a 5 s `SO_RCVTIMEO`/`SO_SNDTIMEO`, so a
      stalled peer times out and the connection closes. e2e regression: a client
      that announces a body and never sends it, after which a normal RPC still
      succeeds.
    - **Initial FPGA programming failure is fatal without `-F`.** Startup used to
      only warn if `program_backends` failed (BAR error / card drop / window
      mismatch) — leaving the daemon alive with an out-of-sync device. Now fatal
      unless `--allow-fake` (dev/CI keeps the warning).
    - **Control-socket bind/listen failure is fatal.** It was a warning, leaving
      a daemon that looks healthy under systemd but is unmanageable (no
      config.load / flow control / stats / proxyd). Now a fatal startup failure.
      e2e regression: a control_socket path under a regular file (ENOTDIR) exits
      nonzero with a diagnostic.
    - **`ipc.h` auth comment corrected** — it claimed `0660 root:packetwyrm`
      while the daemon creates the socket `0666`; now describes the actual
      `system.secret` model + 0666 default.
    - **RTL standalone defaults aligned:** `pw_field_classifier` /
      `pw_slice_match` `HDR_BYTES` default 160 → 176 to match the production
      `pw_data_plane_axis` (the top always overrides; this only affects
      standalone instantiation / future reuse).
  - **Daemon failure-mode hardening (3rd full-codebase review) — HW-validated.**
    Four items where the daemon could come up "alive but dead" or diverge from
    the documented contract. Re-validated on 07:00.0 (restarted the daemon on the
    new binary, no false fatal on the real card + TAPs; cRPD dual-stack control
    plane reconverged — v4/v6 ping 0 % loss, OSPFv2/v3 Full, IS-IS L1+L2 Up, BGP
    v4+v6 Established):
    - **`config.load` rollback now restores the EXACT prior flow-enable state.**
      The quiesce step (stop running flows before staging the new config) wrote
      the disable into the daemon's authoritative staged rows, so a failed stage
      rolled back to *all-flows-disabled* despite the "previous config still
      running" message. `set_flow_enable` gained a `persist` flag; the quiesce
      writes the disable to the FPGA only (`persist=false`), leaving the staged
      program untouched so rollback re-programs the real prior state. Guarded by
      an `e2e_smoke` regression test: a fake-backend fault hook
      (`PW_FAKE_FAIL_FLAG` + a DP_RESET-armed commit) fails the reload's staging
      commit, and the test asserts the running flow stays `enabled` after the
      rollback (it reads back `enabled:false` if the quiesce regresses to
      mutating the staged rows — verified against the reintroduced bug).
    - **A real card that fails to open is now a startup failure (no `-F`).**
      `open_all_backends` returns a failure count; without `--allow-fake` the
      daemon exits instead of running with an unprogrammed data path (socket up,
      FPGA doing nothing). CI/e2e keep using `-F`. Matches `daemon.md`.
    - **A configured `logical_if` that can't get a working TAP is fatal (no
      `-F`).** `setup_taps` now propagates TAP open / MAC / MTU / up / bind
      failures (previously the ioctl returns were ignored) — a missing/down TAP
      blackholes the control plane. `-F` tolerates it for non-root dev/CI.
    - **`config.save` fsyncs the parent directory after the atomic rename**, so
      the new directory entry (for the file holding `system.secret`) is durable
      across a crash/power loss, not just the file contents.
  - **Operational / packaging hardening (2nd full-codebase review).** Five
    non-datapath items from a follow-up review:
    - **systemd unit no longer strips the capabilities the hardware backend
      needs.** `packetwyrmd.service` clamped `CapabilityBoundingSet=CAP_NET_ADMIN`
      while running as root — dropping `CAP_SYS_RAWIO`/`CAP_SYS_ADMIN` etc., so
      `systemctl start` could fail to mmap the BAR / prep PCI even though a manual
      `sudo packetwyrmd` worked. Removed the clamp (root keeps the full set) with
      a comment on why, and getting-started now tells operators to verify the
      service reached the card via `journalctl`.
    - **Prometheus exporter binds `127.0.0.1` by default.** `-p` now takes
      `[ADDR:]PORT` (default `127.0.0.1`); the unauthenticated `/metrics` endpoint
      is loopback-only unless the operator explicitly opts into `-p 0.0.0.0:9100`.
      The shipped unit's `-p 9100` is now loopback. (Was `INADDR_ANY` — LAN-public
      by default, inconsistent with how proxyd gates remote access.)
    - **Generator vs control-plane jumbo made explicit.** Documented that the
      traffic generator's `frame_len` cap (1518) is deliberate and separate from
      the MTU-9000 control-plane/slow-path jumbo — the RTL generator's length
      fields are 12-bit, so generator jumbo would need an RTL widen + rebuild
      (config.c + yaml-schema.md). Fixed the JSON schema `frame_len` minimum
      64 → 60 to match the parser's pre-FCS floor.
    - **Legacy CSR punt/inject windows in `csr.h` marked LEGACY (non-DMA
      bitstream only)** so they're not mistaken for a production fallback (the
      DMA bitstream uses `pw_dma_slowpath` exclusively).
    - **Removed stale "Unauthenticated for Phase 0" wording in `daemon.md`**
      (superseded by the `system.secret` access-control model).
  - **All SW binaries now embed the build-time git revision in their version
    string.** `pw_version_string()` — the single funnel for `pktwyrm version`,
    the daemon `version` RPC / `packetwyrm_build_info` metric, the proxyd
    `/proxyd/version` endpoint and the Web GUI versions panel — now returns
    e.g. `0.1.0 (5c5e9abb1f0a+dirty)`. The Makefile computes the short SHA (+
    `+dirty` when tracked files differ from HEAD, `unknown` outside a git tree)
    and injects it via `-DPW_GIT_REV` into `version.o`, which is rebuilt every
    `make` so the stamp stays current. Mirrors the FPGA bitstream's per-build
    `build_id`/`git_hash` so a running SW binary can be traced to its source.
  - **PCIe-DMA slow path (`pw_dma_slowpath`) integrated into the Phase 3 core
    — RTL + sim (host driver pending).** The CSR-window inject/punt slow path
    (512 B inject / 2048 B punt, ~200 ms MMIO-per-word) is replaced by a
    PCIe-DMA engine so control-plane routing (cRPD IS-IS, MTU-padded hellos,
    1500 B data, jumbo) works across the DUT. Approach **A2**: the Xilinx XDMA IP
    is reconfigured for **AXI-Stream** H2C/C2H (`xdma_axi_intf_mm=AXI_Stream`),
    keeping the AXI-Lite-master CSR **register map** unchanged (its offset within
    BAR0 moves to `0x10000` — BAR0 grows to 128 KB and the host adds that offset
    when `HAS_DMA`; see the design doc §5a-bis). `pw_dma_slowpath` bridges the
    256 b @ `axi_clk` XDMA streams to the 64 b @ `dp_clk` data-plane inject/punt
    AXIS (async CDC + width conversion via the taxi async-FIFO adapter, plus an
    8-byte in-band metadata header: inject carries egress port, punt carries
    `logical_if_id` + ingress). It is wired inside `pwfpga_top_phase3` (new
    `axi_clk`/`axi_rst`/H2C/C2H ports driven from `pcie_axi_lite_bridge`), driving
    the inject AXIS and sinking the punt AXIS; the CSR-window `pw_punt_rx_window`
    is removed and the `pw_inject_tx_window` decommissioned. `PW_PHASE3_CAPABILITIES`
    now advertises `CAP_HAS_DMA` in place of the retired `CAP_HAS_PUNT`
    (`0x0000_002D`). Verified in Verilator: the standalone `sim_dma` bridge tb and
    the integrated `sim_top` (ARP punt now observed on the C2H stream with the
    correct in-band `lif_id`/`ingress`) both pass; full `sim_all` (40 TBs) green.
    **Gated build passed** (build_id `0x6a47e2bc`, LUT 94.84 %, all clocks WNS>0),
    **flashed to 07:00.0 and HW-validated (2026-07-04):** the full cRPD 2-node
    control plane now works across the DUT over the DMA slow path — **dual-stack:
    IPv4 (ARP, ICMP ping 0 % loss ~2.2 ms, BGP, OSPFv2 Full, IS-IS L1+L2) AND IPv6
    (ND, ICMPv6 ping, BGP-over-IPv6 Established, OSPFv3 Full, IS-IS IPv6)**, with
    both routers learning each other's v4+v6 loopbacks via OSPF/OSPFv3 and IS-IS.
    IS-IS and >512 B frames, blocked on the old CSR window, now traverse. The
    IPv6 control plane is gated on `ipv6_nd: true` (punts ICMPv6 ND); the flow
    compiler then also emits the IPv6 punt variants of OSPFv3 / BGP-over-IPv6,
    sharing comparators with the IPv4 rules (11/12 field comparators). The P2 host
    DMA driver lives in `sw/libpacketwyrm` (`csr.h` XDMA reg map + 32-B SG
    descriptor; `vfio` `MAP_DMA`/`UNMAP` + `map_region` for BAR1; `backend_bar.c`
    DMA backend, capability-gated so `pw_host_plane` is unchanged). HW bring-up
    corrected the design's assumptions (all reflected in the code): the IP exposes
    **two 64 KB BARs** (BAR0=CSR@0 unchanged, BAR1=XDMA regs — not a 128 KB split);
    the single-descriptor completed-count **resets on RUN** (H2C inject waits for
    count != 0); the **C2H length is not in `desc.bytes`** (recovered from the
    frame's L2/L3 headers); **C2H uses a continuously-running circular descriptor
    ring** (per-frame stop/re-arm wedges the engine); the daemon punt-reap poll cap
    was cut 100 ms→1 ms; and cRPD binds the TAP as `interface net0` (not `net0.0`,
    + TUNSETCARRIER to mark the tun carrier up). See `docs/design/dma-slow-path.md`
    §5c and `configs/examples/lab-crpd-2node/`.
  - **Jumbo (MTU 9000) across the DUT — HW-validated (build_id 0x6a481d26).** Raised
    the data path's frame-size caps together — MAC BASE-R `cfg_*_max_pkt_len`
    1518→9600, MAC↔dp CDC FIFO 2048→16384 B, data-plane forward/punt SAF
    `SAF_DEPTH_BEATS` 512→2048, `pw_dma_slowpath` async-FIFO 2048→16384 B (the taxi
    DEPTH is in bytes), and host `PW_HOST_FRAME_MAX` 2048→9600. Validated: v4 pings
    to 8900 B + a v6 8000 B ping at 0 % loss with the full dual-stack control plane
    (OSPFv2/v3 Full, IS-IS L1+L2 Up, BGP v4+v6 Established) still up. Gated build
    WNS +0.084 all clocks, LUT 94.79 %, BRAM 53 %.
  - **Punt in-band header carries the frame length (`byte_len`) — HW-validated
    (build_id 0x6a48854f).** `pw_dma_slowpath` now runs a small dp-domain
    store-and-forward on the punt path that counts each frame's bytes and writes
    them into the in-band header (bytes 5-6, LE) ahead of the frame; the host
    reads the length directly instead of recovering it from the frame's L2/L3
    headers (that parse is kept only as a `byte_len==0` fallback). This generalises
    punt to arbitrary ethertypes/VLAN/QinQ. Validated on 07:00.0: the debug log
    read `len=8062` straight from the header on a jumbo punt; full dual-stack
    control plane + v4/v6 jumbo pings (2000–8900 B) all 0 % loss. Gated build WNS
    +0.165 all clocks, LUT 94.81 %, BRAM 54.31 %.
  - **DMA slow-path robustness follow-up (full-codebase review) — HW-validated.**
    Five hardening items from a codebase review, re-validated on 07:00.0 (build
    0x6a48854f unchanged; cRPD dual-stack control plane reconverged after a daemon
    restart on the new binary: v4/v6 ping 0 % loss, OSPFv2/v3 Full, IS-IS L1+L2
    Up, BGP v4+v6 Established; 317 punt frames, `overrun=0`, no errors):
    - **VFIO DMA IOVA no longer aliases the userspace VA.** `pw_vfio_map_dma` now
      bump-allocates device IOVAs from a dedicated base (4 GiB) instead of reusing
      `(uintptr_t)vaddr` — a process VA is not guaranteed to be a valid IOVA within
      the IOMMU aperture. Decouples IOVA from VA for portability.
    - **H2C completion wait is bounded by a monotonic deadline + reads channel
      status.** The inject completion poll was a fixed 1M-iteration spin that never
      looked at `CH_STATUS`; it now aborts on a channel error bit
      (`PWFPGA_XDMA_STAT_ERR`) or a 200 ms deadline, logs the status, and clears
      the latched error via `STATUS_RC` so a wedged engine can't spin forever or
      hide its cause.
    - **C2H ring overrun is now observable.** When the host falls behind the 16-desc
      ring and drops punt frames, `dma_state.c2h_overrun` counts them and a
      rate-limited warning (once per 16 dropped) hits the daemon log — previously
      the loss was silent (it surfaces as BGP/OSPF/ND flaps).
    - **RTL punt SAF guards against an oversize frame** (`pw_dma_slowpath.sv`): a
      frame exceeding `PSAF_BEATS` (10240 B) now enters a `PS_DROP` state that
      swallows it to `tlast` without emitting, so `psaf_wr` can never index past
      the BRAM. Unreachable at the current 9599 B MAC ceiling — defensive for a
      future cap change. Verified by a new `sim_dma` oversize-drop/no-desync case.
      (RTL source + sim only; ships on the next bitstream.)
    - **Docs: the pre-silicon §5a-bis BAR0+0x10000 premise is marked SUPERSEDED**
      (real silicon uses two 64 KB BARs, CSR at BAR0:0 — see §5c point 1).
  - **Punt DMA buffer raised to cover the full configured frame ceiling
    (`PW_DMA_FRAME_CAP` 9216 → 16384).** Review follow-up: the MAC accepts up to
    9599 B (`cfg_*_max_pkt_len`) and `pw_dma_slowpath`'s punt SAF buffers up to
    PSAF_BEATS×8 = 10240 B, but the host C2H descriptor buffers were only 9216 B,
    so a punt of `{9209..9599 B frame + 8 B header}` could truncate on C2H. The
    buffer now matches the RTL async-FIFO DEPTH (16384) and clears both ceilings
    (host-side only — no reflash; the MTU-9000 traffic HW-validated earlier is
    ≤~9018 B, so this hardens the configured-max edge). Also fixed the stale
    `PW_HOST_FRAME_MAX` and `pw_dma_slowpath.sv` header comments (the punt header
    carries `byte_len` too), and added a `sim_dma` case that punts a 100-B frame
    (partial `tkeep` + C2H backpressure) verifying `byte_len` and payload integrity.
  - **Unmatched frames split out of `drops`; LED no longer red on no-match
    (RTL + SW).** A classifier **no-match** is no longer counted as a drop or
    treated as an error. Per-port `drops` (`rx_bad_frame`) now counts **real
    drops only** — a store-and-forward forward-buffer overflow. Frames that were
    received (and counted in `rx_frames`) but matched no flow/forward/punt rule
    are counted separately in the new `rx_unmatched` counter — informational,
    e.g. the host TAP's own IPv6 ND/MLD looped back to the port. The front-panel
    error LED (`err_sticky`) now latches on per-flow `lost` + `rx_fcs_error` +
    real SAF-overflow `drops` **only**; `rx_unmatched` is deliberately excluded,
    so benign stray traffic no longer turns the LED red. A per-port capture of
    the most recent unmatched frame's identity (`last_unmatched_ctx` =
    `{l3_proto, ethertype, is_arp, action, hit, is_ipv6, is_ipv4, is_test}` +
    `last_unmatched_flowid`) lets a rare miss be attributed at a glance: a real
    test-frame miss carries `is_test` + a known `flow_id`; stray/garbage traffic
    does not. Surfaced through `ports.stats` (`drops`/`rx_unmatched`/
    `last_unmatched`) and the GUI health panel (real drops as an error cause,
    unmatched as an informational note + a new `unmatched` port-table column).
    Per-port snapshot block: `rx_unmatched`@byte76, `last_unmatched_ctx`@80,
    `last_unmatched_flowid`@84; `struct pw_port_stats` updated to match (the
    interim `drop_nomatch`/`drop_saf`/`last_drop` fields are removed —
    unreleased). RTL change — timing gated. (Supersedes the interim per-port
    DROP-classification entry; the diagnostic pinned the phantom-drop cause to
    host-TAP ICMPv6, which this reclassifies as `rx_unmatched`, not a drop.)
  - **Host-plane TAP status + statistics (`tap.stats` RPC + `pktwyrm tap` + GUI
    panel).** SW-only. Reports, per logical-interface TAP netdev, its kernel name
    (e.g. `tap-pw-p0-v100`), `logical_if_id`, MAC/VLAN/MTU, admin/oper up state,
    the host-assigned IP addresses (incl. the auto link-local IPv6 whose ND/MLD
    shows up on the loopback as `rx_unmatched`), the Linux netdev rx/tx/dropped
    counters, and the PacketWyrm host-plane bridge counters (`to_tap`/`from_tap`
    ok+dropped). New `pw_tap_query()` in libpacketwyrm (getifaddrs-based) feeds
    the daemon's `build_tap_stats`; surfaced in the GUI **Host-plane TAPs**
    dashboard panel and `pktwyrm tap [--json]`. Makes the punt/inject TAPs and
    their traffic visible so unmatched-frame sources are attributable.
  - **frame_len minimum lowered 64 → 60 (the true 64-byte wire frame).**
    `frame_len` is the pre-FCS L2 length, so the smallest legal Ethernet frame
    (64 B on the wire *including* FCS) is 60 B pre-FCS — the old floor of 64
    forced a 68 B wire frame. With `frame_len: 60` + a raw `frame_template`, the
    generator now emits a true 64-byte wire frame: HW-measured **14.88 Mpps
    (10.0 Gbps, loss=0)** on build_id 0x6a46138b — the canonical 64 B line-rate
    point (`frame_len: 64` remains valid and is also full line rate at 68 B/frame
    = 14.20 Mpps). Validator range is now [60,1518]. SW-only, no bitstream change.
  - **Generator frame templates — raw payload + true 64-byte frames (RTL).**
    A new per-flow `frame_template` (`traffic.frame_template: test|raw|ip|eth`)
    selects which layers `pw_flow_gen_multi` emits. `test` (default) is the
    full Eth/IP/L4 + 32-byte PacketWyrm test header, unchanged. The three raw
    templates carry no test header, dropping the 32-byte payload floor so a
    **true 64-byte minimum frame** is emitted instead of clamping to 74 B:
    `raw` (full Eth/IP/L4 headers, raw zero payload), `ip` (Eth[+VLAN]+IP+
    payload), `eth` (Eth[+VLAN]+ethertype+payload, `l2.ethertype` override).
    Raw templates require `classify: header` and forbid measurements/encap
    (validator-enforced): the RX checker keys on the test-header magic, so raw
    frames count `rx_frames` only (no seq/loss/latency, no LED trip; loss is the
    tx-vs-rx count) and the compiler zeroes the absent-layer hash-key words so
    header classification matches the zero-payload frame. Raw frames are marked
    non-stampable (`m_tstampable=0` → `tuser=0`) so egress `pw_ts_insert` leaves
    them untouched. Wire row extended to 244 B (`frame_template` @240,
    `l2_ethertype` @242), drift-locked by the C `_Static_assert`s + the
    gen_bar_vectors/tb_wire_vectors golden image.
  - **Small-frame line rate — generator pipeline priming (RTL).** A single
    small-frame flow was capped below line rate (HW: 64 B `burst_size: 1` →
    12.0 Mpps) by a per-frame pipeline bubble: with a 1-frame bucket, each
    frame's token deduction empties the bucket, drops the slot's eligibility, and
    drains the generator's ~5-stage pick/precompute pipeline (~5 idle cycles/
    frame). Fix: keep the currently-emitting slot speculatively "eligible" through
    its own emit (`eligible[s] |= active && s==sel`) so the round-robin pick and
    precompute pipeline stay PRIMED — the next frame launches ~1 cycle after the
    current ends (bubble 1, not ~5). Rate limiting + strict cap=1 pacing are
    preserved by moving the real token check to the launch decision (gated on a
    registered per-slot ready flag); fairness holds (the active slot is the
    round-robin last choice). A single 64 B flow now reaches **14.2 Mpps / line
    rate at `burst_size: 1`** (HW-validated on build_id 0x6a46138b, loss=0), with
    no loss of single-frame pacing. Post-route WNS +0.148 ns (all clocks; the
    launch-decision restructure to a registered ready flag also lifted the
    critical path above the prior +0.068 baseline). Multi-flow already saturated.
  - **LED-state readback, on-chip SYSMON telemetry, per-port pps/bps (RTL).**
    The front-panel LED's `err_sticky` is now software-readable: GLOBAL_STATUS
    exposes it at bit 3 (+ activity at bit 5), wired from the data plane (same
    clock domain, no CDC). New `pw_sysmon` DRP reader + a SYSMONE4 instance in
    the board top expose die temperature + VCCINT/VCCAUX at REG_SYSMON_TEMP/
    SUPPLY. The daemon's `cards` RPC now reports `err_sticky`/`activity` and
    `temp_c`/`vccint_v`/`vccaux_v`; a new `ports.stats` RPC returns per-port MAC
    counters (frames/bytes/FCS/link) and `flow.stats`/`ports.stats` include the
    FPGA timestamp so clients derive exact pps/bps from counter deltas. The GUI
    Health panel now shows the *real* LED state (not just an inference),
    Versions shows temperature/voltages, the Ports table shows per-port pps/bps,
    and flow stats add rx bps. (Requires a bitstream rebuild; older images omit
    SYSMON/err_sticky and the GUI falls back to inferred health.) Also:
    Control-tab Start/Stop-all now refreshes the per-flow state.
  - **Web GUI review round 3 (correctness).** `set_flow_enable` now writes a `set_flow_enable` now writes a
    copy to the backend and only updates the staged row (reported as `enabled`)
    on write+commit success, so flows/flow.stats can't show a state the FPGA
    doesn't have. `config.save` reports `restart_required` for *any* change (it
    writes the file but never live-applies, so a secret/system change needs a
    restart too — not just topology) plus a separate `topology_change` bool;
    the GUI message reflects both. `config.get_test` preserves a flow's rate
    mode (`rate_mode`+`rate`, bps or pps) so Load current → Apply round-trips a
    rate_pps flow instead of emitting invalid `rate_bps: 0`. GUI: latency cells
    show "—" for flows without valid latency (no NaN), and the histogram bucket
    bounds use `2**i` (no 32-bit `<<` overflow past bucket 31).
  - **Web GUI dashboard depth + hardening (review round).** Dashboard gained a
    Versions panel (daemon / proxyd / per-card FPGA device/version/build/git via
    new `cards` fields + `GET /proxyd/version`), a derived Health/LED panel per
    card (mirrors the front-panel R/G LED from data-plane stats, lists the
    causing counters), Aggregate counters (total / per rx-card / per rx-port
    with frames/s rates), per-flow Started/Stopped state + a state-aware toggle
    (new `enabled` field on `flows` / `flow.stats`), tx/rx frame rates, red
    highlighting of non-zero lost/dup/reorder, SFP values capped to 3 decimals,
    and a latency histogram labeled in ns/µs/ms. Security/robustness fixes:
    `config.get_raw` now redacts the secret **structurally** (only the
    `secret:` line, no blanket value replacement — no infinite loop, no
    collateral clobbering); `config.save` recognizes the redaction sentinel and
    **preserves the running secret** (saving the redacted view can't lock you
    out) and preserves the file's mode/owner; `packetwyrm-proxyd` sets
    send/recv timeouts on client sockets so a slow client can't tie up the
    thread pool.
  - **Web GUI + remote access via `packetwyrm-proxyd`.** A new separate gateway
    process terminates HTTPS, serves an embedded single-page Web GUI (`GET /`),
    and relays `POST /api/rpc` verbatim onto the daemon's Unix control socket.
    It is a stateless relay: it shares no state with `packetwyrmd` and holds no
    secret (the client's `secret` is forwarded and the daemon stays the sole
    auth authority), so TLS/HTTP work never blocks the daemon's control/servo
    loop. TLS uses an auto-generated in-memory self-signed cert by default
    (fingerprint printed) or `--tls-cert/--tls-key`; `--no-tls` for
    localhost/tunnel. It refuses a non-loopback bind when the daemon has no
    secret (unless `--insecure-no-auth`), and ships an unprivileged systemd
    unit. The GUI covers a live dashboard (cards/ports/SFP/flow stats +
    latency histogram), point-and-click flow/forward editors (full flow schema
    incl. collapsible match / modifiers / encap sections) that emit config YAML
    and apply it via `config.load`, test/flow control, and an environment
    editor. New daemon RPCs `config.get_raw` (env file text, secret redacted),
    `config.get_test` (the active flows/forwards as both YAML text and
    structured form-model JSON, so the GUI's "Load current" populates both the
    point-and-click form — match/modifiers/encap included — and the raw editor,
    round-tripping existing flows losslessly), and `config.save`
    (validate + atomic write of the env file, reports `restart_required`).
    `pktwyrm --host HOST[:PORT]` sends every RPC through
    the gateway over HTTPS (default port 8443); `pktwyrm rpc` now injects the
    secret too. See `docs/design/web-gui.md`.
  - **Environment/test config split + control-socket secret.** The config now
    divides into an environment part (rarely changed: `system`, `cards`,
    `logical_interfaces`, and a new `secret`) and a test part (changed often:
    `flows`, `forwards`). `packetwyrmd -e ENV [-t TEST]` (env default
    `/etc/packetwyrm/packetwyrm.yaml`; `-c` is an alias); `pktwyrm load` ships
    flows/forwards only and the daemon merges them onto its running environment
    (`config.load`). A combined single file still works. When `system.secret` is
    set, the daemon requires a matching `secret` on every control-socket request
    (constant-time compare, else `unauthorized`); `pktwyrm` supplies it from
    `--secret` / `$PACKETWYRM_SECRET` / the env config (`--env`), so **read
    permission on the env config file is the access gate**. No secret = auth off.
    New lib: `pw_config_parse_*_ex` (PW_CFG_TEST_ONLY), `pw_config_clone_env`.
    Build fix: `-MMD` header-dependency tracking (a header change now rebuilds
    dependent objects instead of leaving a stale, mismatched-layout `.o`).
  - **Front-panel R/G health LED.** The previously-unconnected bicolor status LED
    (led_r=A13 / led_g=A12, active-low) now shows data-plane health: **red** =
    sticky error since the last `stats.clear` (a checker sequence-loss event, or
    a nonzero RX FCS/runt or port-drop count); **green blinking** = up + clean +
    traffic flowing; **green solid** = up + clean + idle; **off** = PCIe down /
    not configured (red overrides green). SFP link state is intentionally NOT
    shown here (the per-cage SFP LEDs already do that). The data plane exports two
    aggregate levels (err_sticky, activity — a retriggerable one-shot); the board
    top 2FF-synchronises them into the 100 MHz LED domain and drives a ~3 Hz
    blink. New checker `lost_event_o` pulse feeds the sticky-error latch.
  - **SFP+ module identifier + DOM read (`pw_sfp`).** New per-SFP I2C management
    bus (CSR `REG_SFP_I2C` 0x0150, open-drain SCL/SDA per cage via board-top
    IOBUFs on C13/C14 and D10/D11) lets software bit-bang the module EEPROM. New
    `libpacketwyrm/sfp.{c,h}` reads + decodes SFF-8024/8472: identifier, vendor,
    part, revision, serial, date code, nominal bit rate (0xA0 @ i2c 0x50), and —
    for DDM-capable optical modules — live DOM (temperature, Vcc, TX bias, TX/RX
    optical power, 0xA2 @ 0x51). New `pw_sfp <bdf> [port|both] [raw]` tool prints
    it (with dBm). A passive DAC reports the identifier but no DOM. Pad inputs are
    2FF-synchronised + false-pathed; the I2C lines idle high via PULLUP.
    `pw_sfp_write()` + `pw_sfp <bdf> <port> write <0x50|0x51> <offset> <hexbytes>
    [commit]` also write the module EEPROM (single-byte writes with ACK-poll for
    the write cycle; no RTL change -- same bit-bang CSR). Guarded: a dry run
    (current vs new) unless `commit` is given, then it writes + reads back to
    verify. WARNING: writing the base ID page can re-code / brick a module;
    intended for deliberate lab use on modules you own. `pw_sfp <bdf> <port>
    unlock <password_hex>` enters the SFF-8472 write password (A2 0x7B) to unlock
    protected-region writes (`pw_sfp_unlock` / `pw_sfp_try_write_password` in the
    lib), and `pw_sfp <bdf> <port> findpw [start] [end] [stride]` searches for a
    working write password (range-bounded + resumable, with rate/ETA -- a full
    2^32 sweep is impractical over bit-bang I2C, ~weeks). HW-validated: password
    0x0 unlocks the dev-card Finisar modules; a base-ID write then verifies and
    is restored.
  - **`sfp.info` RPC + `pktwyrm sfp`.** The daemon exposes SFP identifier + DOM
    over JSON-RPC (`sfp.info`, optional `card`/`port` filter), reading each open
    card's module via `pw_sfp_probe`. `pktwyrm sfp [--card N] [--port P] [--json]`
    pretty-prints it (vendor/part/serial/bit-rate + DOM temp/Vcc/bias/TX+RX in
    dBm). HW-validated on the dev card (both Finisar 10G-LR read via the daemon).

  - **Per-flow cross-card latency correction (Stage 2).** The single global
    `lat_correction` CSR (0x0144/0x0148) is replaced by a per-flow window
    (`0x0180 + slot*8`, atomic LO-stage/HI-commit) feeding a data-plane
    `lat_corr_table[NUM_FLOWS]`. The RX checker now corrects each flow's slot
    independently (`lat = (rx_wire_ts + corr[slot]) - tx_ts`), so a single RX
    card may mix same-card flows (corr 0) with cross-card flows from different TX
    cards (each its own offset) — the Stage-1 global-per-card validator
    constraint is removed. To hold dp_clk timing the per-flow table mux is
    registered one extra cycle (+5) before the checker, off the latency-calc cone
    (the SAF/drop/punt path stays at +4). Daemon servo + prime write per-slot
    corrections (`pw_gpio_sync_write_correction(be, slot, corr)`).
  - **Cross-card latency HW correction (`lat_correction` CSR).** The RX checker
    now takes a signed 64-bit correction (CSR `0x0144/0x0148`, broadcast to every
    port's checker) and computes `lat = (rx_wire_ts + lat_correction) − tx_ts`, so
    cross-card latency is corrected **per sample in hardware** — min/max/sum and
    the histogram all accumulate the true one-way value. This supersedes the
    earlier SW read-time single-offset correction, which left max/avg smeared by
    the ~1.6 ppm clock skew over a long accumulation (and forced avg-omit +
    histogram-unsupported for cross-card). Same-card flows use `lat_correction = 0`
    → bit-identical to before. The free-running counter is still never disciplined
    (Gray-CDC safe); only this computation is. Daemon servo + `flow.stats` cleanup
    land alongside. Robustness: the CSR commits atomically (LO stages a shadow,
    HI commits the 64-bit pair in one cycle -- no torn transient); the daemon
    primes the correction + `stats.clear`s on (re)program so the startup window
    can't pollute min/max/hist; the validator enforces the stage-1
    global-per-card limit (a cross-card RX card may not also receive a same-card
    flow, nor cross-card traffic from >1 TX card); the servo reads an
    EDGE-COHERENT offset (`pw_gpio_sync_offset_coherent` brackets the two-card
    read with seq re-reads, rejecting a sample where a sync edge landed mid-read
    -- which would otherwise write a ~1-period-wrong offset), skipping the write
    on an incoherent read; `flows`/`flow.stats` report `latency_method` with
    `latency_valid: true` for cross-card; and `pw_stats_aggregate` now surfaces
    cross-card latency too (`latency_valid: true` + a `cross_card` flag) instead
    of zeroing it. The servo period is tunable via `packetwyrmd -S SERVO_MS`
    (default 10 ms): the residual from the ~1.6 ppm clock skew between updates is
    `skew x period` (~16 ns at 10 ms, ~1.6 ns at 1 ms), so a tighter period
    sharpens cross-card max/jitter with no bitstream change (the J5 edge refreshes
    every ~210 us, the floor below which it's moot). `flow.stats` `offset_ticks`
    surfaces the live (edge-coherent) offset the servo is applying.
  - **Cross-card one-way latency in packetwyrmd/pktwyrm.** A flow whose TX and RX
    ports are on different cards now reports latency (previously rejected as
    "cross-card flow does not support latency/jitter"). The daemon brings up the
    J5 GPIO time-sync on load (one master, others slave); new `pktwyrm latency`
    prints per-flow one-way latency (same-card exact / cross-card corrected).
    HW-validated: cross-card min ~30 ticks (~192 ns), matching the single-card
    wire-to-wire figure. Library helpers `pw_gpio_sync_*`
    (libpacketwyrm/gpio_sync). Needs the J5 headers wired. **Correction now
    happens per sample in hardware** (see the `lat_correction` entry above) --
    this superseded the initial read-time offset scheme, which left avg/max
    smeared and the histogram cross-card-unsupported.
  - **RX ingress wire-stamp.** Received frames are now timestamped in the MAC RX
    clock domain at SOF (a second `pw_ts_gray_cdc` per port, dp_clk→`sfp_rx_clk`),
    carried through the RX async FIFO as widened `tuser` (`pw_mac_axis_cdc`
    `RX_USER_W` 1→65 = `{rx_wire_ts, fcs_err}`) and through `pw_parser_axis`
    aligned with the key. The RX checker now computes latency as
    `rx_wire_ts − tx_wire_ts` (both SOF-referenced) = true **wire-to-wire**, free
    of the store-and-forward FIFO + parser + classifier pipeline delay and
    frame-size independent. The same stamp is the servo-facing RX event time in
    the punt metadata (previously a post-FIFO dp_clk sample). Single-card payoff
    is modest (loopback jitter already ~0); the real value is cross-card one-way
    latency once two cards share a time base via the J5 GPIO sync.
  - **Stateless TCP segment generation.** A flow selects `tcp:` instead of
    `udp:` (mutually exclusive) to emit fixed-form TCP segments — a 20-byte TCP
    header (data-offset 5, configurable `flags` byte defaulting to 0x02 SYN,
    window 0xFFFF, seq = test sequence, ack/urgent 0) with a correct L4 checksum
    for both IPv4 and IPv6, the 32-byte test header carried in the TCP payload so
    loss/latency/sequence measurement is identical to UDP. This is a generator,
    NOT a connection engine (no handshake / ACK tracking / retransmit / window).
    The per-proto minimum legal frame (IPv4/TCP ≥ 86 B, IPv6/TCP ≥ 106 B) clamps
    a smaller `frame_len` up. RX test-header classification covers TCP up to the
    parser capture depth (the deepest v6-encap TCP test header is not RX-classified
    at the current 160-byte depth; TX generation is unaffected).
  - **IPv6 source/destination classifier matching.** Forward rules accept
    `ipv6_dst` / `ipv6_src` (address or `addr/prefix`) compiled to masked field
    comparators (all four IPv6-src words are now selectable; `/64` costs 2 of the
    12 per-card comparators + 1 `is_ipv6` guard, `/128` costs 4 + 1; the compiler
    dedups and returns `PW_E_NO_RESOURCES` with a diagnostic when over-subscribed).
    `classify: header` flows accept `match: { ipv6_dst_prefix / ipv6_src_prefix }`
    to narrow the hash key (the key mask is per-card global).
  - **Full 128-bit IPv6 address modifiers.** `src_ipv6` / `dst_ipv6` modifiers
    accept a full IPv6-literal mask (rotate the whole 128-bit address); a bare
    ≤32-bit hex still rotates the low 32 bits (back-compatible). Each 32-bit lane
    is field+lane-salted so a full-mask rotation emits four distinct words and
    src ≠ dst (de-duplicated deterministic streams, ~2³² period). Increment mode
    and all existing v4/port/MAC/VLAN modifiers are byte-identical to before.
  - (Stateless line-rate TCP segment generation is implemented on the
    `phase3-tcp-gen` branch but deferred from this build: A+B+C together exceed
    the xcku3p routing budget (~93% LUT), so TCP ships after a dedicated
    LUT-reduction pass.)

  - **TCP SYN generator (`pw_tcp_syn`) over the slow-path inject.** Reuses the
    existing `slow_path_tx` arbitrary-frame path: the host composes a complete
    Ethernet/IPv4/TCP-SYN frame with the IPv4 + TCP checksums computed in
    software and the FPGA emits it verbatim — no RTL/bitstream change. Per-packet
    randomized src ip / src port / sequence (SYN-flood realism). HW-validated:
    frames egress and arrive on the loopback (fcs=0, correct size); the SW IPv4
    and TCP checksums fold to 0xFFFF (a DUT will accept them). This is the slow
    path (one frame per CSR sequence, tens of k pps — fine for protocol/
    functional SYN testing and low-rate floods); a *line-rate* TCP generator
    would need the streaming generator (`pw_flow_gen_multi`) to emit a TCP header
    + checksum, a separate RTL change.

  - **Variable frame length in the generator + RFC 2544 driver** — the test
    generator (`pw_flow_gen_multi`) now honors `frame_len_min/max/step`: each
    slot emits a total L2 frame length that is fixed (`min==max`, RFC 2544) or
    sweeps `min→max` by `step` (IMIX). Previously these fields were plumbed
    through the config/window but ignored — every flow emitted a fixed 74 B
    frame regardless of `frame_len`. The L4 payload pad is generated on the fly
    (the 176 B header buffer is unchanged; the FSM streams zero pad out to the
    frame length), and the IPv4/IPv6/UDP length fields + length-dependent
    checksum terms track the per-frame size. New `pw_rfc2544` tool automates the
    RFC 2544 methodology (throughput binary-search to zero sequence loss,
    latency at throughput, loss@line-rate) across the standard frame sizes on
    the loopback/DUT. Also bumped the MAC↔dp_clk frame FIFO (`pw_mac_axis_cdc`
    DEPTH 1024→2048 B): the taxi FRAME_FIFO drops oversize frames, so the 1 KB
    buffer silently capped frame size at ~1 KB — invisible while the generator
    only ever emitted 74 B. Validated: `tb_flow_gen_multi` sweeps {128,192,256}
    with matching IPv4 total_len + valid header checksum; full Verilator suite
    green; on HW the loopback shows real per-size results — latency scaling
    493/698/1107 ns for 128/256/512 B at ~line rate, loss=0 (1280/1518 B need
    the 2048 B FIFO). (64 B is below the 74 B test-frame floor — eth+IPv4+UDP+
    32 B test header — so it reports n/a.)
  - **Punt RX wire-timestamp (servo-facing PTP hook)** — punted frames now carry
    a 64-bit RX timestamp: the free-running counter latched at the frame's SOF in
    the data plane, threaded through the SAF in the punt metadata and exposed at
    `PWFPGA_REG_PUNT_RX_TS_LOW`/`_HIGH` (0x1010/0x1014; `PWFPGA_PUNT_DATA` moved
    to 0x1020). `slow_path_rx()` gained an `out_rx_ts` argument (read before the
    POP releases the slot). This is the RX-event capture a software PTP servo
    needs (e.g. Sync arrival time); the TX (inject) egress timestamp + the full
    two-clock servo loop follow (the latter gated on a second card). Validated:
    `tb_punt_window` RX_TS readback + `pw_phase3_punt` reports a monotonic
    `rx_ts` per punted frame.
  - **Inject TX wire-timestamp (servo-facing PTP TX hook)** — the inject window
    (`pw_inject_tx_window`) latches the free-running counter at the injected
    frame's first egress beat and exposes it at `PWFPGA_REG_INJECT_TX_TS_LOW`/
    `_HIGH` (0x0D08/0x0D0C). With the punt RX timestamp this gives a servo both
    event times (e.g. Delay_Req departure). Validated single-card: `pw_phase3_
    inject` injects a frame, reads its `tx_ts`, loops it back, and confirms the
    punt `rx_ts > tx_ts` (the loopback latency). Completes #60's TX/RX wire-
    timestamp exposure; the full two-clock servo loop remains gated on a 2nd card.
  - **Hash exact classifier — high-count payload-agnostic flows, wide masked
    key** (`pw_hash_classifier`; CSR window `PWFPGA_WIN_FC_HASH` @ 0x3000, mask
    window `PWFPGA_WIN_HASH_MASK` @ 0x2F00, seed reg `PWFPGA_REG_HASH_SEED`).
    Classifies a frame by an EXACT, MASKED match on a WIDE header key — 11
    field-aligned 32-bit words covering the full IPv4/IPv6 **5-tuple** (src+dst
    IP, src+dst port, proto) **+ VLAN + ethertype** — scaling payload-agnostic
    classification to the checker's `NUM_FLOWS` (vs the field comparators' ~`NCMP`
    cap) and without the test-header `flow_id`, so the payload stays free.
    Direct-indexed BRAM hash table (1 read + 1 full-key verify, NOT an N-way
    parallel match, so it routes): the key XOR-folds to 32 bits, a Dietzfelbinger
    multiply-shift (seed) chooses the bucket, and the stored full key is compared
    for an exact hit (the hash only picks the bucket — no misclassification). A
    **global key mask** (ANDed into both the hash input and the verify) selects
    which bits participate: masking out a field/bits lets a generator **modifier
    randomize** them while the flow still classifies. The compiler routes
    `classify: header` flows here, builds the global mask (key everything, then
    relax the bits any flow randomizes via modifiers or narrows via match masks),
    and searches a hash **seed** that places the masked keys collision-free; the
    field+UDF classifier then carries only punt/forward. Data-plane precedence:
    flow-id **map > hash classifier > field classifier**. Bit-identical HW/SW
    hash + key build. Completes Phase 5 of `docs/design/generic-classifier.md`.
    Examples: `phase3-header-classify.yaml` (24-flow exact scale test),
    `phase3-header-random.yaml` (randomized src port, masked out of the key).
  - **Classifier redesign — unified field+UDF comparator engine; legacy
    classifier retired** (`pw_field_classifier` + `pw_slice_match`; CSR windows
    `PWFPGA_WIN_FC_CMP`/`_UDF`/`_RULE` @ 0x2000). Replaces the parallel
    `pw_classifier` (an N×~600-bit masked-key compare that hit the xcku3p route
    wall at ~16 entries) AND the interim slice classifier with one engine:
    `NCMP` (12) **field comparators** each `{src,mask,value}` over a 32-bit lane
    selected from the parser's canonical fields (mux-free — the parser already
    extracts + position-normalizes them, so a 128-bit IPv6 addr is 4 comparators
    over its lanes); `NUDF` (2) **UDF comparators** `{offset,mask,value}` over the
    raw inner-frame window (for DSCP/TTL/flow-label/TCP-flags/arbitrary bytes);
    and `NRULE` (32) **rules** that AND a `care` subset of the comparator bits
    into `{action,egress,lfid,lif}`. The per-rule compare is only NCMP+NUDF bits,
    so it routes far past the legacy ~16 wall — and **retiring the legacy 600-bit
    classifier frees the RX-region routing budget** so the engine + the 32-flow
    data plane fit together on the xcku3p (the interim slice classifier could not
    route at 32 flows alongside the legacy one). Handles every action the legacy
    did (TEST_RX / PUNT / MIRROR / FORWARD / DROP); the compiler lowers
    header-defined test flows (`classify: header`) + punt + forward rules to
    comparators + rules, while structured high-count TEST_RX still rides the
    flow-id map. **Payload-agnostic**: a flow classified by header carries no
    dependency on the test `flow_id`, so its payload is free. The parser exposes
    the header byte-window (`window_o`) + inner-L3 base (`base_o`) aligned with
    `key_valid_o` (encap-aware UDF offsets). The RX checker now counts
    **non-test** frames too (rx_frames only; loss = tx-vs-rx count), so
    arbitrary-payload or external DUT traffic is countable, while structured test
    frames keep full seq/latency/jitter. (The standalone `pw_phase3_{punt,
    forward,modgen,inject,ipv6gen}` tools still target the legacy classifier and
    need migration to the field-classifier programming.)
  - **TEST_RX flow-id map — scalable flow classification** (`pw_flowid_map`,
    `PWFPGA_WIN_FLOWID_MAP` @ 0x0400). A test frame's parsed `test_flow_id`
    directly indexes a BRAM table → its checker slot (gated by the parser's
    magic/`is_test`), so TEST_RX flows no longer need a per-flow classifier
    rule. This removes the route-congestion wall that capped the parallel
    classifier at ~16 entries on the xcku3p — test-flow count is now bounded by
    the checker/generator (`NUM_FLOWS`), not classifier routability. The
    parallel classifier (`pw_classifier`, 16) now carries only the few non-test
    rules (PUNT/FORWARD/DROP) and routes comfortably. The compiler emits a map
    entry per TEST_RX flow (`flow_id → local slot`) instead of a classifier
    rule; the data plane overrides the classifier result for map-matched test
    frames. Keying on the stable `flow_id` also makes header-field modifiers
    (udp_dst/ip rotation) irrelevant to RX classification. First piece of the
    generic slice-based classifier (`docs/design/generic-classifier.md`);
    `pw_slice_match` (the programmable offset/mask/value extractor for the
    flexible front-end) is also landed + unit-tested.
  - **Classifier IPv6 dst-address match** — a TEST_RX rule for an IPv6 flow now
    matches the inner IPv6 **destination** address exactly, in addition to
    udp_dst + l3_proto + magic + flow_id. The 40-byte `pwfpga_match_key` has no
    room for a 128-bit address, so the dst key + mask live in the classifier
    row tail (bytes 96..127 — the entry was 96 B of a 128 B stride, so no row
    growth); `pw_classifier_window` decodes them (network byte order, matching
    `pw_parser_axis`). The match is exact (`==`), so the compiler skips it when
    a dst modifier rotates the address (shared `dst_ipv4` field, low 32 bits of
    v6) — udp_dst+magic+flow_id still identify the flow there. The `pw_classifier`
    match logic + parser extraction already existed; this wires the host path.
  - **Per-flow IPDV jitter** — `pw_test_rx_checker` now tracks each flow's
    previous-sample latency and accumulates `|latency[n] - latency[n-1]|` into
    per-flow jitter min / max / sum (RFC-3393 instantaneous packet delay
    variation; the first sample only seeds `prev_latency`). Surfaces in the flow
    stats block at jitter_min@104 / jitter_max@108 / jitter_sum@112 and is
    printed by `pw_phase3_loopback` (with a derived average over n-1 deltas).
    min/max (and the internal `prev_latency`) are 32-bit — a single inter-arrival
    delta never approaches 2^32 ns, and the snapshot fields are u32 anyway — while
    `sum` stays 64-bit (it accumulates over the whole run); this reclaims the
    dp_clk LUT headroom that a fully-64-bit jitter path had pushed to ~90%.
  - **Per-port link health + FCS errors** — `pw_data_plane_axis` 2-FF
    synchronizes the async MAC/PCS `link_up` / `block_lock` status into `dp_clk`
    and edge-counts link-up / link-down transitions and block-lock losses
    (`link_up_count@64` / `link_down_count@68` / `block_lock_loss@72`, sticky
    across `stats_clear`); RX `tuser`-on-`tlast` errored frames are counted into
    `rx_fcs_error@16`. A `set_false_path` constrains the status synchronizer.
  - **Per-flow TX counters (true loss = tx − rx)** — the generator keeps a
    clearable per-slot TX frame counter that merges into the flow stats block's
    `tx_frames`; `pw_phase3_loopback` prints `tx / rx / loss(tx−rx)`. (The
    snapshot reads tx and rx non-atomically, so a single frame in flight shows
    as loss(tx−rx)=±1; `lost_packets_estimated` is the authoritative loss.)
  - **Per-port Tx/Rx frame + byte counters** — `pw_data_plane_axis` now counts
    every frame/byte at each port's ingress (rx_frames/rx_bytes) and egress
    (tx_frames/tx_bytes), 48-bit (zero-extended to the 64-bit snapshot fields),
    filling the previously-zeroed `pw_port_stats` slots. The SAF forward-buffer
    overflow (previously a silent drop) folds into `port_drops`, and a stats
    clear now re-baselines the port counters + `port_drops`. `pw_phase3_loopback`
    prints them. NUM_FLOWS dropped 32→24 for the LUT headroom (80.7%, dp_clk
    +0.038 met). HW-validated: per-port counters track the loopback (p0 tx ==
    p1 rx), encap matrix still loss=0.
  - **Encapsulated packet generation + RX decap (IPIP / GRE / EtherIP)** — a flow
    can set `encap: { type, outer: {ipv4|ipv6} }` to wrap its inner IP/UDP/test
    frame in a tunnel: IPIP (outer-IP proto 4/41), GRE (proto 47 + 4-byte GRE),
    or EtherIP (proto 97 + 2-byte EtherIP + inner Ethernet, whose MAC is set by
    an optional `encap.inner_l2` block or defaults to the flow MAC). The outer family is
    independent of the inner — every v4/v6 inner × v4/v6 outer combination is
    supported. The generator builds the full stack and the outer IPv4 header
    checksum; egress timestamping rewrites the inner test header's tx_timestamp
    and fixes up the inner UDP checksum at its (encap-dependent) deep offset; the
    RX parser auto-decapsulates recognized tunnels and classifies on the inner
    test flow. `rx_expect: inner|tunneled` records whether the DUT decapsulated
    the return traffic. Full stack: config/wire/compiler, RTL (generator,
    `pw_ts_insert`, `pw_parser_axis`, flow table/row), sims (`sim_fge` byte-level
    + gen→decap round-trip, `sim_tsi` deep-offset cases, `sim_ftb`), and docs.
    **Validated on HW** (KU3P, SFP+ DAC loopback): all four combos — IPIP v4/v4,
    IPIP v6/v6, GRE v4-in-v6, EtherIP v4/v4 — run loss=0 at line rate, latency
    70–82 ns, 0 drops (`configs/examples/phase3-encap{,-matrix}.yaml` via
    `pw_phase3_loopback`).
  - **BRAM-backed flow table** (`pw_flow_table_bram`) — to fit the encap-widened
    data plane on the fabric: the 32-wide registered flow-row array + its fan-out
    + the per-generator 32:1 row mux (the routing wall, ~92% LUT) were replaced
    with a block-RAM table (decoded once via a commit walk into a per-generator
    BRAM copy) + a compact per-slot scheduling FF array; the dead legacy
    `gen_*_o` selection was removed. LUT 92%→87%, FF 78%→66%, +34 RAMB36. The
    parser was split 2→3 stages (L2+decap-descent / inner L3-L4 / test extract)
    and the quasi-static shadow→live commit paths multicycled, to recover dp_clk
    margin. Host CSR/wire format unchanged.
  - **Background (load) flows** — a flow can set `background: true` to generate
    TX-only traffic with no RX classifier rule and no measurement. Background
    flows don't consume a classifier entry, so a config can run more generator
    flows than the classifier capacity (e.g. 32 gen slots / 16 measured). SW
    only (the compiler emits the TX flow row but skips the TEST_RX rule).
  - **Bitwise (TCAM-style) classifier matching on dst port + dst IPv4** — the
    classifier compares `(key & mask) == (rule_key & mask)` for `l4_dst`/
    `udp_dst` and `ipv4_dst`, so a rule can match only part of a field. Enables
    using a generator modifier on a *classified* field (the rule matches the
    fixed bits; the compiler auto-relaxes the mask to exclude the rotated bits)
    and classifying arbitrary-payload traffic by header bits via a YAML
    `match: { udp_dst, ipv4_dst }` block. All-ones mask = exact (back-compatible
    with the prior boolean match); 0 = wildcard. The wire format is unchanged
    (the per-entry mask already carried the bytes; the RTL stopped OR-reducing
    them to a boolean). `sim` gains a partial-port match/non-match scenario;
    unit test covers the compiler mask emission + auto-relax + background.
  - **MAC / VLAN field modifiers** — extends the generator's field-modifier
    scheme to `src_mac` / `dst_mac` (48-bit mask) and `vlan` (low 12 bits),
    same `mode` (static/increment/random) + `mask` syntax as the address/port
    modifiers. These only rewrite the Ethernet header (not in any checksum),
    so they sit off the dp_clk checksum-critical path. Wire row gained the
    MAC/VLAN modifier fields at bytes 140..156 (256 B stride unchanged);
    `pw_field_mod.mask` widened to 64-bit to carry the 48-bit MAC mask.
    `sim_fgm` checks src-MAC and VLAN-ID rotation; unit test covers the
    config → wire mapping (MSB-first MAC mask, 12-bit VLAN mask).
  - **IPv4/IPv6 generator feature parity** — IPv6 flows gained the features
    previously IPv4-only: (1) **address field modifiers** — `src_ipv6` /
    `dst_ipv6` (YAML, same syntax as the v4 keys) rotate the low 32 bits of
    the address (host / interface-ID) per frame for DUT hashing / ECMP
    testing; the modified address is folded into the IPv6 UDP checksum in
    hardware. The wire reuses the existing address-modifier slots (a flow is
    one family), applied to the active family. (2) **DSCP / traffic class**
    and **TTL / hop limit** are now emitted from config for *both* families
    (`ipv4.dscp` -> IPv4 TOS, `ipv6.dscp` -> IPv6 traffic class; `ttl` /
    `hop_limit` -> the respective header field) — previously both were
    silently hardcoded (TOS=0, TTL=64), so the IPv4 `dscp` config was a
    latent no-op; the IPv4 header checksum now includes TOS + TTL. Defaults
    (dscp 0, ttl/hop_limit 64) keep existing configs byte-identical.
    `sim_fgm` checks both families' DSCP, TTL/hop-limit, and the IPv6
    address modifier (rotates low bits, keeps high bits, checksum valid).

- **Phase 3 data plane on silicon (AS02MC04 / KU3P)** — the 64-bit
  streaming data plane runs on hardware at line rate, loss=0:
  - Rewrote the unroutable wide `pw_frame_t` bus into a 64-bit AXIS
    streaming plane (`pw_parser_axis`, `pw_flow_gen_multi`,
    `pw_frame_saf`, `pw_data_plane_axis`); closes timing at 156.25 MHz.
  - Scaled to **32 flows / 16 classifier rows / 16 latency bins**;
    bidirectional + 16 concurrent flows validated at loss=0.
  - **Store-and-forward FORWARD validated on silicon** — a classifier
    `FORWARD_PORT` rule routes ingress frames through `pw_frame_saf` to
    the egress port; HW test (`pw_phase3_forward`) crossed the DAC twice
    at line rate with loss=0.
  - **FORWARD egress port now host-selectable** — added
    `egress_local_port` (byte 92) to the classifier wire struct and
    decoded it in `pw_classifier_window`; the data plane already routed
    by the classifier result's `egress_port` (previously hardwired to
    0). `pw_phase3_forward [fwd_egress]` validates routing to either
    port; `sim_vec` covers the new wire byte.
  - **FORWARD rules from config** — a top-level `forwards:` YAML section
    (ingress/egress port + optional ethertype/ip_proto/udp_dst/vlan
    match) compiles to classifier `FORWARD_PORT` rows; ingress/egress
    must be on the same card. Example `configs/examples/phase3-forward.yaml`;
    schema in `docs/design/yaml-schema.md`.
  - **Timing margin recovered** — pipelined `pw_parser_axis` key extract
    into two stages; WNS +0.003 → +0.020 ns at 156.25 MHz, HW-revalidated
    at loss=0.
  - **IPv6 test-flow generation** — the generator now emits IPv6/UDP
    frames (ethertype 0x86DD, 40-byte header) with a correct, non-zero
    UDP checksum (IPv6 mandates it). The generator computes a *partial*
    checksum (IPv6 pseudo-header + UDP + payload, **minus** the
    tx_timestamp) and `pw_ts_insert` folds the egress departure stamp into
    it at the MAC, yielding the final valid checksum on the wire — so IPv6
    flows get the same DUT-accurate egress timestamping as IPv4 (see
    below). Selected per flow via a YAML `ipv6: {src,dst,hop_limit}` block
    (mutually exclusive with `ipv4:`); the flow-table row stride grew
    128→256 B to carry the 16-byte addresses. The test header is unchanged
    so RX loss/latency is identical. Example
    `configs/examples/phase3-ipv6.yaml`; `sim_fgm` checks the IPv6 partial
    checksum, `sim_tsi` checks the egress finalization + a forwarded
    IPv6/UDP frame left untouched; HW tool `pw_phase3_ipv6gen`. (Field
    modifiers remain IPv4-only in v1; IPv6-address modifiers are a
    follow-up.)
  - **IPv6 egress hardware timestamping + UDP-checksum fixup** —
    `pw_ts_insert` now detects the L3 family and overwrites tx_timestamp at
    the correct IPv6 offset (byte 82, +4 VLAN), and finalizes the IPv6 UDP
    checksum by adding the four departure-stamp words to the generator's
    partial sum (RFC 768 `0→0xFFFF`). One-pass, no buffering: the csum
    field (@60) precedes tx_ts, so only the new (SOF-latched) stamp is
    needed. Gated by a "generator test frame" marker the egress arbiter
    raises (`sel_gen`), carried as AXIS `tuser` through the MAC-TX CDC, so
    forwarded / injected IPv6/UDP traffic is never rewritten; the marker is
    consumed in the stamper (MAC sees `m_tuser=0`).
  - **Timing: registered flow-table decode + generator checksum
    precompute** — recovering the margin the 256-byte rows + IPv6 checksum
    cost, without cutting flows/scale. (1) `pw_flow_window` registers the
    decoded `flow_rows_o`; with 256-byte rows the decode fan-out into the
    generators was a dominant `dp_clk` path (commit lands one cycle later,
    harmless). (2) `pw_flow_gen_multi` precomputes the modifier-applied
    header fields + IPv4/IPv6 checksums one stage ahead, registered
    alongside the round-robin `pick` (same 1-cycle staleness, so they align
    with the built row), so the frame-build cycle only lays out bytes
    instead of running mod32/scramble + the checksum adders. Made possible
    by excluding the live tx_timestamp from the IPv6 checksum (it is folded
    in at egress), which makes the whole checksum pick-stable. (3) The IPv6
    UDP checksum is summed as a single multi-term expression rather than
    sequential `+=`, so synthesis maps it to a balanced adder tree instead
    of a deep carry chain — this cone was the dp_clk-critical path.
  - **Generator field modifiers + correct IPv4 checksum** — per-field
    modifiers (`static` / `increment` / `random` with a bitmask) on
    `src_ipv4` / `dst_ipv4` / `udp_src` / `udp_dst` rotate the masked bits
    per emitted frame (driven by the slot's sequence number, no extra
    per-slot state), so one generator slot looks like many flows to the
    DUT. The test header (magic/flow_id/seq/ts) is never modified, so RX
    loss/latency measurement is unaffected. `build()` now emits a correct
    IPv4 header checksum (was 0), recomputed from the modified addresses.
    Configured via a `modifiers:` block per flow (`forwards`-style); see
    `configs/examples/phase3-modifiers.yaml` and `docs/design/yaml-schema.md`.
    Sim (`sim_fgm`) verifies the dst-IP rotation (masked) + a valid on-wire
    IPv4 checksum.
  - **SAF buffer BRAM-backed** — `pw_frame_saf`'s 512-beat frame buffer
    now infers as block RAM (reset-less write port + registered read-ahead
    drain) instead of ~37k FFs/instance + a wide mux. Frees ~24% of device
    FFs and ~14% LUTs across the two instances, which de-congested the
    route-dominated paths: **WNS +0.005 → +0.143 ns** with no feature or
    scale change. HW-revalidated (loopback loss=0, FORWARD, PUNT, inject
    round-trip).
  - **PUNT / slow-path RX to the host** — `pw_punt_rx_window` sinks the
    data plane's punt AXIS (`PUNT_TO_HOST` / `MIRROR_TO_HOST`) into a
    CSR-polled single-frame buffer (`PWFPGA_WIN_PUNT_RX`, BAR, no DMA).
    The SAF now carries each frame's `logical_if_id` + ingress port as
    metadata; `bar_slow_path_rx` drains frame + lif, and the daemon
    `host_plane` routes them to the per-`logical_if_id` TAP. New
    `sim_punt` unit tb; the `sim_top` punt scenario reads the frame back
    over the CSR BAR (lif verified).
  - **PUNT / slow-path TX from the host** — `pw_inject_tx_window` is the
    host → FPGA complement: the host composes a frame in a CSR buffer
    (`PWFPGA_WIN_INJECT_TX`, 512 B max), sets length + egress, writes GO;
    the window emits it into that egress port's TX arbiter (priority
    between forwarded frames and the generator). `bar_slow_path_tx`
    drives it. New `sim_inj` unit tb + a `tb_data_plane_axis` inject
    scenario (arbiter routes inject to the chosen egress). HW round-trip
    (`pw_phase3_inject`): inject out egress 0 → DAC → RX1 → PUNT → read
    back byte-identical, proving both slow-path directions on silicon.
  - **BRAM-backed latency histogram** (`pw_lat_histogram`) — freed the
    FF wall that capped flow scaling; read live via the CSR window.
  - **Egress hardware timestamping** (`pw_ts_insert` + `pw_ts_gray_cdc`)
    — tx_timestamp applied at the MAC (PTP one-step style), so measured
    latency reflects the DUT, not the tester's own TX queuing.
  - **CSR data-plane soft-reset** (`REG_DP_RESET`) — recover a wedged
    data plane without a JTAG reconfig.
  - **Wide CSR address map** — classifier/flow/stats windows 16 KB,
    histogram 8 KB (128 B stride); commit/trigger/clear above the data
    region. (ABI change; see `docs/design/csr-map.md`.)
- **In-system flash + reconfiguration**
  - `pw_spi_flash` CSR SPI master via STARTUPE3 — erase/program/read the
    config flash live over PCIe (no JTAG); `pktwyrm flash` / `pw_flash`.
  - `pw_icap_reboot` (ICAP IPROG via `REG_REBOOT`) — reload the bitstream
    from flash in-band; `pw_reboot`. The full-feature image is flashed as
    the cold-boot image.
- **Lab integration: pktwyrm-tinet**
  - `tools/pktwyrm-tinet/` generates a [tinet](https://github.com/tinynetwork/tinet)
    topology + per-router FRR configs from a small lab spec that
    references an existing PacketWyrm config. Each router runs in a
    container; its assigned PacketWyrm TAP is moved into the
    container's network namespace via tinet `postinit_cmds`, so
    PacketWyrm stays the data-plane truth and tinet handles the
    container lifecycle.
  - v1 supports BGP (asn / router_id / neighbors / advertised
    networks). OSPF / IS-IS can be added under the same `routing:`
    shape when needed.
  - Lifecycle CLI: `pktwyrm-tinet up LAB.YAML` starts `packetwyrmd`,
    waits for TAPs to appear, runs `tinet up` + `tinet conf`, and
    persists state (pid, tinet.yaml, TAP list) under
    `<out_dir>/.pktwyrm-lab.json`. `conf`, `down`, and `status`
    operate against that state file. `down` is idempotent and falls
    back to a best-effort `tinet down` when the state file is gone
    but a tinet.yaml is still present.
  - `make -C tools/pktwyrm-tinet test`: 35 / 35 tests in pure Python
    (PyYAML + `unittest.mock` only). No docker / tinet / FPGA
    required. Covers golden YAML/FRR rendering, lab-spec schema
    validation, state-file round-trip, shell command construction,
    and the up/down/conf orchestrator (with mocked subprocess).
  - Worked example at `configs/examples/lab-frr-2node/` with two FRR
    routers peering eBGP across a DUT.
  - Lab spec lives in its own file (referencing the PacketWyrm config
    by path); the core daemon and its JSON Schema are untouched.
- **Parser & classifier**
  - QinQ (802.1ad outer + 802.1Q inner) tag decoding
  - IPv6 (40-byte fixed header, source/dest extraction, next-header
    routing to TCP / UDP / ICMPv6)
  - Unified `l4_src` / `l4_dst` for TCP and UDP
  - Protocol class flags: `is_arp`, `is_ipv4`, `is_ipv6`, `is_tcp`,
    `is_udp`, `is_icmp`, `is_icmp6`, `is_ospf`
  - Matching mask bits for each new field
- **Test RX checker**
  - Per-flow min / max / sum / sample-count latency stats
  - Power-of-two latency histogram
- **Flow generator**
  - Token-bucket rate limit with Q16.16 bytes/cycle + burst-byte cap
- **CSR / BAR backend**
  - Wire-format structs (`pwfpga_classifier_entry`,
    `pwfpga_flow_config`, `pwfpga_test_hdr`, DMA descriptor /
    completion) are now `__attribute__((packed))` so the host
    and the RTL share a byte-for-byte view.
  - CSR window strides + commit register offsets centralised in
    `csr.h` (`PWFPGA_CLASSIFIER_STRIDE`,
    `PWFPGA_REG_CLASSIFIER_COMMIT`, etc.).
  - `pw_bar_backend_*` ops are functional end-to-end:
    classifier_write / flow_write / classifier_commit /
    flow_commit / stats_snapshot / port_stats_read /
    flow_stats_read / flow_hist_read all use word-aligned BAR
    writes/reads against the documented window layout.

- **Host stack**
  - `libpacketwyrm/tap.h` &mdash; create / configure TAP devices via
    `/dev/net/tun` + ioctl (no libnl dependency)
  - `libpacketwyrm/host_plane.h` &mdash; FPGA punt &harr; TAP fd
    bridge using slow-path RX/TX FIFOs on the backend
  - `libpacketwyrm/ipc.h` &mdash; length-prefixed JSON over Unix domain
    socket
  - Fake-backend slow-path FIFOs + `pw_fake_backend_inject_punt` /
    `_drain_tx` test helpers
  - `pw_pci_discover()` &mdash; sysfs-based PCI enumeration
  - `pw_bar_backend_open()` &mdash; mmap of
    `/sys/bus/pci/devices/<bdf>/resource0`
- **`packetwyrmd`**
  - Long-running event loop with TAP creation, host_plane stepping,
    SIGINT / SIGTERM clean shutdown
  - **Per-card worker threads**: one pthread per opened card runs
    its own `poll()` over its TAP fds + `pw_host_plane_step()`.
    The main thread keeps the control socket and Prometheus
    listener, so slow-path latency on one card cannot be starved
    by a busy control socket or by another card. Workers exit on
    a `stdatomic` stop flag set by the signal handler.
  - Initial program push to backends at startup
  - JSON-RPC server on a Unix socket:
    `version`, `cards`, `ports`, `flows`, `stats`,
    `flow.start`, `flow.stop`, `flow.stats`, `flow.hist`,
    `test.arm`, `test.start`, `test.stop`, `config.load`
  - **Live config reload** (`config.load`): the daemon accepts
    a fresh YAML body over RPC, parses / validates / compiles
    it, stops old flows, pushes the new program to every open
    backend, and swaps the cfg+prog atomically. Topology
    changes (cards / logical_ifs) are explicitly rejected
    because live TAP/backend swap isn't safe yet.
  - Prometheus `/metrics` exporter on `-p PORT`
- **`pktwyrm`**
  - Offline: `cards`, `ports`, `map`, `load`, `flow show`, `version`
  - Online: `rpc <method>`, `stats [--watch]`, `flow start|stop`,
    `flow stats`, `test arm|start|stop`, `hist latency --flow N`,
    `load <config.yaml> --socket PATH` (live deploy)
- **Packaging**
  - `make install` target with `DESTDIR` / `PREFIX` / split dirs
  - systemd unit (`packetwyrmd.service`), sysusers entry,
    tmpfiles entry, udev rule
- **Examples**
  - `configs/examples/container-frr/` &mdash; FRR-on-TAP via
    `ip netns` recipe, including a smoke-tested `start-r1.sh`
- **AS02MC04 (FPGA side)**
  - Phase 1 Vivado project skeleton with reverse-engineered pin
    assignments sourced from Julia Desmazes (Essenceia) and Alex
    Forencich (Taxi)
  - Verilator lint of the shared + AS02MC04 RTL
  - OpenOCD + J-Link JTAG bring-up recipe
- **Simulation**
  - `make -C sim sim`: Verilator-driven `tb_data_plane.sv`, 38 / 38
    assertions across scenarios: drop, punt, loopback, loss, dup,
    vlan, forward, ooo, rate, qinq, bgp, ospf, ipv6
  - `make -C sim sim_csr`: 24 / 24 assertions exercising the CSR
    window pipeline (AXI-Lite-style writes → shadow → commit →
    typed classifier table → data plane).
  - `make -C sim sim_flow`: 16 / 16 assertions for the flow-table
    window (per-port flow-gen inputs decoded from
    `pwfpga_flow_config` rows, lowest-indexed enabled row wins
    per egress port, atomic commit, disable via re-commit).
  - `make -C sim sim_stats`: 16 / 16 assertions for the stats
    snapshot window (per-port + per-flow counters latched on
    trigger, wire-format byte offsets match `pw_port_stats` /
    `pw_flow_stats`, re-trigger replaces the shadow).
  - `make -C sim sim_lat`: 16 / 16 assertions for the BRAM-backed
    per-flow latency histogram (`pw_lat_histogram`): accumulate via
    per-port checker events, live addressed read through
    `PWFPGA_WIN_HISTOGRAM` (NUM_BUCKETS u64s per flow at
    `lfid * PWFPGA_FLOW_HIST_STRIDE`), and clear.
  - `make -C sim sim_full`: 12 / 12 assertions exercising the
    full `pw_csr_full` AXI4-Lite slave end-to-end: identity
    reads, classifier write+commit through `axi_write`, stats
    snapshot trigger latches counters readable via the
    snapshot window, histogram trigger latches readable buckets.
  - `make -C sim sim_top`: 4 / 4 assertions exercising the
    `pwfpga_top_phase3` end-to-end loop: AXI-Lite host writes
    program both windows, the data plane emits frames via the
    AXIS serializer, the TB loops port-0 TX into port-1 RX
    through the deserializer, classifier hits TEST_RX, and the
    snapshot RPC reports rx_frames > 0. ARP on RX[0] raises
    the punt AXIS path.
  - `make -C sim sim_vec`: 25 / 25 assertions for the C ↔ SV
    wire-format byte-vector regression. A C-side generator
    (`sw/build/gen_bar_vectors`) drives the real
    `pw_bar_backend` ops against a tmpfs BAR, dumps the post-
    write image as a `$readmemh` hex file, and the RTL TB
    replays those dwords through `pw_csr_full` and verifies the
    decoded `pw_classifier_table_t` and per-port flow_gen
    inputs match what the host wrote. Drift in either side
    (csr.h struct layout, classifier_window byte offsets,
    flow_window byte offsets) fails this test before silicon
    ever boots.
- **CSR window RTL (Phase 3 ↔ BAR backend hookup)**
  - `rtl/shared/pw_csr_window.sv` &mdash; generic windowed-row CSR
    table with shadow + write-1-to-commit semantics. Parameters:
    `DEPTH`, `ROW_BYTES`, `WIN_BASE`, `COMMIT_OFFSET`. Live rows
    are exposed as packed byte arrays with byte 0 in the low bits,
    matching the AXI-Lite little-endian wire format.
  - `rtl/phase3/pw_classifier_window.sv` &mdash; adapts the wire-
    format `pwfpga_classifier_entry` rows into the typed
    `pw_classifier_table_t` that `pw_data_plane` consumes.
  - `rtl/phase3/pw_flow_window.sv` &mdash; adapts the wire-format
    `pwfpga_flow_config` rows into per-egress-port flow-generator
    inputs (token bucket Q16.16 tokens/cycle, burst bytes, MAC /
    IP / UDP / VLAN). The lowest-indexed enabled row binds to each
    `egress_local_port`.
  - Wire additions to `pwfpga_flow_config`:
    `tokens_per_tick_fp` (Q16.16 bytes/cycle, host-precomputed
    from `rate_bps` and `PWFPGA_DATA_PLANE_CLOCK_HZ`) and
    `burst_bytes`. The host flow compiler now populates both.
  - `rtl/phase3/pw_stats_snapshot.sv` &mdash; on
    `PWFPGA_REG_STATS_SNAPSHOT_TRIGGER` write, latches the live
    per-flow counters from `pw_test_rx_checker` and the per-port
    drop counters from the data plane into a shadow byte region
    whose layout matches `struct pw_port_stats` /
    `struct pw_flow_stats`. Reads served via `rd_addr/rd_data`.
  - Wire fix: `PWFPGA_FLOW_STATS_BASE` moved from `0x80` to
    `0x100` to keep the per-port stats area (2 × 128 B) from
    overlapping per-flow stats inside the snapshot window.
  - `rtl/phase3/pw_histogram_snapshot.sv` &mdash; same trigger
    semantics, separate window. Stores `NUM_BUCKETS` u64s per
    flow starting at `lfid * PWFPGA_FLOW_HIST_STRIDE`. Reads
    served via `rd_addr/rd_data`.
  - `rtl/phase3/pw_csr_full.sv` &mdash; AXI4-Lite slave (16-bit
    address) that wraps the identity registers and the four
    windows under one decode. Single write-strobe drives all
    four windows; a write to `PWFPGA_REG_STATS_SNAPSHOT_TRIGGER`
    latches the stats and histogram shadows in lockstep.
  - `rtl/phase3/pwfpga_top_phase3.sv` &mdash; board-agnostic
    integration top wiring `pw_csr_full` + `pw_data_plane`
    + per-port AXIS serializer / deserializer pair + a punt
    AXIS master. Per-board tops (e.g. AS02MC04) bring their
    PCIe → AXI-Lite bridge and 10G MAC IP around this core.
  - Wire change: `PWFPGA_CLS_FLAG_ENABLE` (bit 0 of
    `pwfpga_classifier_entry.flags`); the RTL ignores any row
    whose ENABLE bit is clear, and the host flow compiler sets
    it for every TEST_RX and PUNT_TO_HOST row.
- **Kernel driver (Phase 11 starting point)**
  - `kernel/packetwyrm.c` &mdash; out-of-tree PCI skeleton:
    `pci_driver` match on `10ee:a502`, BAR0 ioremap, identity-
    register read, dev_info dump.
  - `kernel/Kbuild` + `kernel/Makefile` for building against
    `linux-headers-$(uname -r)`.
  - `docs/design/kernel-driver.md` scoping doc: when the kernel
    driver becomes desirable vs. sticking with the userspace TAP
    plane, target architecture (NAPI / DMA / ethtool / devlink),
    coexistence rules, risks.

- **Tests**
  - `sw/libpacketwyrm/schema/packetwyrm.schema.json` &mdash;
    JSON Schema (Draft 2020-12) mirror of
    `docs/design/yaml-schema.md`. Informative only (the C
    validator is authoritative); useful for editor plugins
    (vscode-yaml, etc.) and a forcing function to keep the
    schema and the docs in sync.
  - `scripts/check-schema.sh` &mdash; optional dev tool that
    validates the example configs against the schema when
    `python3 + jsonschema + PyYAML` are installed (skips
    cleanly otherwise).
  - `make -C sw test`: 164 / 164 unit-test assertions across
    YAML / validator / flow compiler / backend (fake + BAR
    window writes / stats reads) / PCI discovery / host_plane /
    TAP / IPC
  - `make -C sw e2e`: shell-based daemon ↔ CLI smoke - launches
    packetwyrmd against an example config and walks the full
    JSON-RPC surface from pktwyrm, including `config.load`
    (same-topology accepted, different-topology rejected).
    18 / 18 checks.
  - `make -C sim/cocotb all`: Scapy + cocotb unit suite for the
    Phase 3 sub-modules. 17 / 17 Python assertions across
    `pw_parser`, `pw_classifier`, and `pw_flow_gen` behavioural
    mirrors. Runs under Icarus Verilog (the system Verilator
    5.020 predates cocotb 2.x's 5.036 minimum); the small
    behavioural RTL under `sim/cocotb/rtl/` mirrors the spec
    of the production modules on Icarus-friendly flat ports.
    The Verilator SV suite remains the integration gate against
    the production RTL.

### Changed
  - **Web GUI YAML is now emitted with js-yaml** (`window.jsyaml.dump`) instead
    of hand-written string concatenation. The Flows/Forwards editors build a
    plain object and let the library serialise it, so quoting/escaping is
    correct by construction (MAC/IPv6 colons, names with YAML-special chars) and
    the emit side uses the same library as the parse-side syntax check. Verified
    the daemon accepts the js-yaml output for flow.preview + config.load,
    including a hostile flow name and block-form modifiers.
  - **`pktwyrm load` now DEPLOYS to the running daemon by default.** Previously
    `pktwyrm load FILE` (without `--socket`) only validated/compiled the file
    offline and silently did nothing to the daemon, while still printing a
    "Configuration OK / card0 program…" summary that looked like it had applied.
    It now sends `config.load` to the default control socket (or `--host`), and
    reports an actionable error if the daemon is unreachable. Offline validation
    moved to `--check` (alias `-n`). `--socket` still overrides the target.
  - **proxyd options are configurable via a file** (`--config`, default
    `/etc/packetwyrm/proxyd.yaml` in the package): `listen`, `socket`,
    `tls_cert`, `tls_key`, `no_tls`, `insecure_no_auth`, `allowed_hosts`. CLI
    flags override the file; the systemd unit runs `--config`, so operators edit
    the file + `systemctl restart` instead of a unit drop-in.
  - **build-deb**: version derivation no longer misclassifies a commit SHA that
    starts with a digit as a version tag (the `.deb` version format was
    flipping between builds); untagged builds are consistently `0.1.0+g<sha>`.

  - **Web GUI: multi-file asset serving + ES-module refactor (foundation for UX
    work).** `packetwyrm-proxyd` now serves a whole `assets/` tree (index.html +
    `css/app.css` + `js/*.mjs` ES modules + future `vendor/` libs) instead of a
    single `xxd`-embedded `index.html`: a build-time `gen_assets.py` embeds the
    tree as a C blob table and `GET /<path>` is an exact table lookup ( `/`→
    index, query stripped, unknown→404; exact match against the in-binary table
    means no filesystem access and no path traversal). Responses now carry a
    same-origin `Content-Security-Policy` (`script-src 'self'`, so no inline
    script) + `X-Content-Type-Options: nosniff`; the response-header buffer is
    enlarged and overflow-checked so adding headers can't truncate. The 986-line
    inline GUI
    was split (behaviour-preserving) into ES modules (dom/rpc/format/state/yaml/
    ui/flows/forwards/control/dashboard/env/main) with the CSS extracted — no
    functional change, just structure for the UX phases to build on. e2e extended
    to cover multi-file serving + content-types + traversal (49/49).

  - **dp_clk timing + LUT optimization (WNS -0.001 → +0.132 ns; LUT 89.2% →
    87.9%).** Two targeted changes recovered the razor-thin timing the
    variable-frame-length work left:
    * `pw_hash_classifier` pipelined 2→3 cycles — a masked-key register splits
      the dp_clk-critical `parser-key → assemble → mask → XOR-fold → multiply →
      BRAM-address` path (the actual WNS path). The data plane delays the field
      classifier + flow-id map results and the decision/`rx_kv_d` chain by one
      cycle so all three classification paths stay aligned at the precedence mux.
    * `pw_spi_flash` TX/RX buffers moved from two 512-byte register arrays
      (~10K LUT of byte-indexed muxes) to 32-bit-word block RAM; MOSI is a direct
      bit-select of the current word (the 1-cycle BRAM latency is absorbed by the
      SCK divider) and RX accumulates words. The CSR read is now a 1-cycle
      pending read (`spi_pend`, like the histogram/punt windows).
    HW-validated on the xcku3p loopback: map + hash-hit (24-flow header-classify)
    loopbacks loss=0, SPI JEDEC-ID read + 512 B live write/verify OK, link stable
    (blk_lock_loss=0). All Verilator tbs green.

### Fixed
  - **Full-codebase review sweep (2026-07-07): generator seq integrity, CSR
    correctness, parser robustness, SW hardening.** One coordinated fix pass
    over the whole tree; RTL items are sim-validated (all 30 suites green,
    each fix mutation-checked against its new regression test) and
    HW-VALIDATED on build_id 0x6a4d2892 (post-route WNS +0.076): arran
    07:00.0 — 10 generator-restart cycles at line rate (~37M frames each,
    12.3 Mpps 74B), lost=0 dup=0 ooo=0 every cycle (the old RTL emitted
    duplicate=1 per restart); 80..112 sweep at line rate clean, mean 96.000;
    32-flow scale clean; 33-flow config rejected with out-of-resources and
    rolled back; 7-min histogram soak read-coherent across the 2^32 carry
    (210+ reads, 0 anomalies); CLI bucket 0 prints "< 12 ns" on HW.
    pwhost1 both cards — bidirectional 32-flow cross-card: lost=0 dup=0,
    gpio-corrected latency 27..37 ticks, no 0/0xFFFFFFFF wrap, 5 restart
    cycles clean; live pw_flash of the 12.3 MB image exercised the new
    partial-tail-sector RMW path (VERIFY OK on all three cards).
    - *Generator (HIGH)*: `pw_flow_gen_multi` committed a slot's sequence
      number and sweep length at the frame's LAST beat, but the precompute
      pipeline samples them 3 cycles before a launch — a pipeline-primed
      back-to-back launch (2-3 cycles after last beat) reused the previous
      seq. Every idle→line-rate transition put one duplicate seq on the wire
      and skipped one number after the run (phantom `duplicate`/`lost` in the
      RX checker, wrong health-LED blips); the frame-length sweep likewise
      emitted each size twice at line rate. seq/cur_len now commit AT LAUNCH
      (≥8 beats ahead of the 3-cycle sample window). tb now checks seq from
      the very first frame after reset (the old steady-state monitor could
      never see the transition dup) + a back-to-back sweep scenario.
    - *CSR*: `ERROR_STATUS` W1C was dead in both `pw_csr_full` and
      `pw_csr_min` (the clear NBA was overwritten by the textually later
      unconditional set-merge in the same always block) — restructured to a
      single assignment point. Live histogram 64-bit buckets are no longer
      torn across a 2^32 carry: the lo-dword read latches a hi shadow
      (LOW-then-HIGH protocol, same as REG_TIMESTAMP); the SW window reader
      already reads ascending words, so no SW change. `gpio_sync_ts_high`
      shadow added to the read-FSM reset list.
    - *Egress stamper*: `pw_ts_insert` re-stamped FORWARDED v4 TEST frames
      (magic alone, no `is_gen` gate) — end-to-end latency silently became
      last-hop latency in bump-in-the-wire topologies, and a forwarded v4 TCP
      frame got its ts bytes rewritten with NO checksum fixup (corrupt L4
      csum on the wire). v4 stamping now requires the generator marker too.
    - *Parser*: tunnel-descent reads (GRE proto, EtherIP ethertype) had no
      frame-length guard and the capture buffer is not cleared between
      frames, so a truncated encap frame classified on a PREVIOUS frame's
      residual bytes (history-dependent `is_ipv4/is_ipv6`). Descent is now
      length-guarded (deterministic outer-only key when short). Flagged GRE
      (C/K/S/version≠0, header >4 B) no longer descends at a wrong offset —
      treated as non-encap.
    - *Flow programming (SW)*: a config with more measured flows than the
      bitstream's `num_local_flows` (32) programmed "successfully" with the
      excess flows silently dead (rows past DEPTH are write-ignored in RTL;
      the SW check used the 64-row BAR-window ceiling). `pw_program_card_tables`
      now rejects it with `PW_E_NO_RESOURCES`.
    - *DMA slow path (SW)*: C2H overrun recovery skipped to `done - RING`,
      which is exactly the buffer the engine's in-flight descriptor is
      writing (and the `== RING` backlog case slipped the `>` compare) — a
      punt storm could hand a torn frame to the TAP. Safe backlog is RING-1.
    - *Library hardening*: control-socket bind now runs under `umask(0077)`
      (no window where the socket file is world-connectable when file mode IS
      the ACL); `rate_pps` realization computed in 128-bit (a huge pps value
      wrapped 64-bit into a tiny token rate); `pw_parse_u64` no longer parses
      leading-zero decimals as octal (`vlan: 010` was 8); `pw_flash_program`
      preserves non-target bytes of partially covered head/tail 64 KB sectors
      (read-merge-erase-program + verify); BAR attach / file-backed BAR open
      validate mapping size before dereferencing (truncated image file was a
      SIGBUS); legacy punt-window read bounds the full window, not just the
      base offset.
    - *Daemon*: `flash.write` checks `malloc`; `build_flow_hist` gained the
      `stats_snapshot` ops NULL guard its siblings had.
    - *CLI*: latency-histogram bucket 0 label — bucket 0 holds `[0, 2)` ticks,
      so it now prints `< 12 ns` instead of `>= 6 ns` (completes the GUI fix
      d7425fc on the CLI side).
    - *Tools*: `pw_gpio_sync` master default `period_log2` was 16, which
      wraps to 0 in the 4-bit HW field (pulses every 32 cycles while the tool
      printed 65536) — default 15, range-checked 0..15, prints the effective
      (RTL-clamped) period.
    - *Sim-only RTL*: `pw_flow_gen_axis` 33-bit token compare (32-bit wrap
      zeroed a near-cap bucket); `pw_flow_gen` untagged flows no longer pay
      the 4-byte VLAN cost; `pw_axis_serial`/deserializer converted to the
      standard AXIS lane convention (tkeep qualified the EMPTY lanes on a
      partial beat).
    - *Stats naming*: `pw_flow_stats.expected_sequence` → `last_sequence`
      and JSON `expected_seq` → `last_seq` — the HW snapshot exports the
      LAST RECEIVED sequence, not the expected one; consumers trusting the
      old name were off by one (API rename, no RTL change).
    - *Tests/CI*: e2e_smoke now really asserts clean SIGINT shutdown (exit
      status was unconditionally swallowed), re-checks flow state after the
      double-fault rollback, and drops the `echo | grep` SIGPIPE flake; fixed
      the `flow stats` table regex that was failing on main since the
      `path (tx->rx)` column landed (CI e2e was red); `check-schema.sh`
      enumerates configs recursively (the two lab example configs were never
      validated) and fails on zero matches; `sw/Makefile` direct-compile
      tools got `-MMD` dep tracking (editing `pw_tool_fc.h` left stale
      binaries); `test_host_plane_socketpair` now tests the real
      duplicate-bind contract; e2e_proxyd picks free ports (was colliding
      with a long-running lab proxyd on 18443).
    - *pktwyrm-tinet*: router `addr`/`addr6` validated (a bogus address used
      to bring the lab up "successfully" with an unconfigured router); IPv6
      `networks` now emitted under `address-family ipv6 unicast` with v6
      neighbor activation (were emitted under ipv4 unicast and silently never
      advertised); numeric fields raise proper schema errors instead of raw
      tracebacks; duplicate `addr`/`addr6` across routers rejected.
  - **proxyd: `/api/rpc` CSRF/DNS-rebinding defence + availability hardening.**
    POST `/api/rpc` now requires the custom header `X-PW-Request: 1` (forces a
    CORS preflight that cross-origin pages fail; proxyd never answers OPTIONS)
    AND an allow-listed `Host` header (loopback names, the bind address, or
    `--allowed-host NAME[,...]`) — without these, ANY web page in a local
    browser could drive a secretless-loopback deployment (config.save writes
    /etc as root), and DNS rebinding defeated a header-only defence. GUI and
    `pktwyrm --host` send the header. Also: a 30 s whole-request deadline
    (Slowloris could pin all 32 workers with 1 byte/14 s trickles → 408), and
    non-loopback binds lazily re-confirm (≤60 s) that the daemon still
    requires a secret (startup-only probe was TOCTOU across a daemon restart;
    fail-closed 403).
  - **Cross-card latency smeared to min=0 / huge tails whenever the Web GUI was
    open (servo starvation — the true root cause).** The dashboard polls
    `sfp.info` at ~1 Hz, and that RPC did I2C bit-bang per SFP module
    (~0.3 s/module, ~0.58 s total) INLINE on the daemon's single-threaded main
    poll loop — the same loop that ran the cross-card `lat_correction` servo.
    Each poll blocked the loop ~0.58 s, so the servo went stale and the
    ~1.6 ppm inter-card skew drifted the correction ~140 ticks over the stall;
    the corrected latency then scattered — one direction's low tail clamped to
    min=0, the other's high tail to ~200 ticks. The apparent "~20-tick direction
    asymmetry" was the same artifact. Fix: the cross-card servo and the SFP I2C
    now each run in their OWN thread. `sfp.info` is served from a
    background-refreshed cache (the RPC never blocks); the servo keeps its ~1 ms
    cadence regardless of control-RPC load (`g_servo_lock` serialises its
    cfg/prog use against a `config.load` swap). HW-validated on pwhost1 under a
    1 Hz sfp.info poll: servo max-gap 565 ms → 2 ms, all 32 cross-card flows
    min>0 (was min=0), latency tight (c0→c1 29–31, c1→c0 34–37 ticks; the TRUE
    direction asymmetry is only ~3 ticks = the J5 sync-path capture delay),
    loss=0. This was a SW concurrency bug, not the timestamp/GPIO datapath —
    no RTL change, and no per-session calibration is needed.
  - **Cross-card latency showed garbage (0xFFFFFFFF) in one direction (Phase 1
    clamp).** On two cards whose free-running timestamp counters differ, the
    corrected one-way latency `(rx_now + lat_correction) − tx_stamp` can go
    slightly negative when the inter-card sync residual over-corrects; the BRAM
    checker truncated it as UNSIGNED (`lat32 = s1_lat[31:0]`), so a negative
    sample read as ~0xFFFF_FFxx and pinned max/jitter to 0xFFFFFFFF (and the
    histogram top bucket). `pw_test_rx_checker_bram` now treats the result as
    signed and clamps to `[0, 0xFFFFFFFF]` before it feeds min/max/sum/jitter/
    histogram; in-range latencies (incl. same-card, correction=0) are
    bit-identical. HW-validated on pwhost1 (build_id 0x6a4bc32d): the 16
    card0→card1 flows went from all-0xFFFFFFFF to min=0/avg=19/max=31, loss=0.
    The residual ~2× direction asymmetry (true one-way ≈63 vs ≈19 ticks) is a
    calibration issue tracked as Phase 2 (since resolved — see the
    cross-card latency section of `docs/design/daemon.md`).
  - **Two FPGAs in one IOMMU group: second card failed to open.** Behind
    non-ACS CPU root ports both cards share one VFIO group, and VFIO forbids
    opening a group fd twice. `pw_vfio_open_bar` now shares one group+container
    fd across same-group cards via a process-wide registry (refcounted; DMA IOVA
    bump-allocated per container). Done ABI-preserving: the now-dead per-handle
    `iova_next` field is repurposed in place as `grp_slot` (same offset/size),
    so `struct pw_vfio_handle`'s layout is unchanged. HW-validated on pwhost1:
    cards_open = 2/2, loss=0.

  - **Invalid inject egress id can no longer wedge the DMA slow path.**
    `pw_dma_slowpath` latched the H2C inject header's egress id unvalidated; an
    id `>= PORT_COUNT` matches no TX arbiter, so `m_inj_tvalid` stayed high
    forever, the inject FIFO backed up and the whole XDMA H2C channel wedged
    with no recovery. The header-strip FSM now validates the FULL egress byte
    (0x11 must not alias to port 1) and swallows out-of-range frames (consumed
    to `tlast`, never presented). New `PORT_COUNT` parameter wired from
    `NUM_PORTS` at the top level; `sim_dma` gained bad-egress (plain + aliasing)
    + follow-up-valid-frame scenarios.
  - **`pw_dma_slowpath` now resets with the data-plane soft reset.** Its dp-side
    reset was `~rst_n` only, while the arbiters/SAFs it feeds also reset on the
    CSR `DP_RESET`; a soft reset could leave a stale half-frame in the bridge,
    desynced against the freshly reset plane. Now `~rst_n | dp_soft_rst`. Safe
    one-sided: the taxi async FIFO synchronizes each side's reset into the other
    domain (`taxi_sync_reset`) and drops partial frames, so both FIFO halves
    flush coherently (pointer corruption impossible by design). `sim_dma` gained
    a dp-reset-mid-frame recovery scenario.
  - **`pw_flow_gen_axis` token deduct wrapped at 32 bits** near bucket cap
    (`tokens_q + tokens_per_tick_fp_i` overflowed and zeroed the bucket). Now
    the 33-bit compare/deduct, same pattern as `pw_flow_gen`/`pw_flow_gen_multi`.
    (Sim-only module today — not in the production plane.)
  - **`pw_flow_gen` (sim-only skeleton) charged untagged flows 4 VLAN bytes**
    in the token-bucket cost; the cost now includes the tag only when
    `vlan_enable_i`, matching what `build_frame` emits.
  - **`pw_axis_serial` (sim-only) tkeep qualified the wrong lanes.** The
    serializer packed wire byte k big-endian into `tdata[(7-k)*8 +: 8]` while
    `tkeep[n-1:0]` qualified the LOW lanes — per AXI-Stream, the empty ones on a
    partial beat — and the reverse of the production convention. Serializer +
    deserializer now use the standard convention (byte k at `tdata[k*8 +: 8]`,
    `tkeep[k]`); the tb now checks the wire lane convention directly, not just
    the round-trip.
  - **Deep-encap UDF classifier matching.** A UDF slice comparator reads inner
    byte `base_i(eff) + offset` out of the captured window, but the window was
    truncated to the low `SLICE_WIN`(48) bytes, so for `eff + offset ≥ 48` (deep
    encap, e.g. v6-in-v6) it read 0 and could never match the inner frame (only
    shallow UDFs like the IS-IS punt worked). The classifier now gets the full
    `HDR_BYTES`(176) window, so a UDF reaches the inner frame at any single-encap
    depth. Widens only the two `pw_slice_match` byte-muxes (classifier latency-2
    path); the dp_clk-critical parser is untouched. (No config emits a deep-encap
    UDF today, so this was a latent limitation, but it restores the documented
    "offset relative to the inner frame, encap-agnostic" UDF contract.)

  - **`DP_RESET` now also resets the MAC-TX CDC, to recover a presumed TX-FIFO
    wedge in-system.** The data-plane soft reset only quiesced dp_clk-domain
    state (gen / SAF / arbiters); the per-port MAC-TX CDC FIFO + `pw_ts_insert`
    live in the MAC tx_clk domain and were outside it. An observed egress hang
    (every flow `tx=0`, inject `INJECT_STATUS_BUSY` stuck, link still up) cleared
    only on an ICAP reboot / power cycle — consistent with a stuck TX-FIFO state.
    The `DP_RESET` pulse is now stretched in dp_clk and CDC'd into each MAC
    tx_clk to flush the TX FIFO (both sides) and reset `pw_ts_insert`. This
    re-initialises the TX-CDC state while the TX clock is running; it does not
    cover the MAC/PCS/GT, the RX CDC, or a stopped TX clock (still a reboot).
  - **Sub-minimum frame lengths no longer stall a flow.** The generator clamps a
    too-short frame up to the minimum legal size (incl. VLAN/encap/IP family);
    the SW now computes that same minimum and applies it to the token-bucket cap
    **and** the rate_pps byte basis, so a flow configured below the minimum (e.g.
    64 B) transmits at the right rate instead of starving (cap < cost).
  - **Reloads no longer leave stale classifier / flow / hash / map entries.**
    `pw_program_card_tables` now writes every table to its full capacity on each
    load: configured entries enabled, all remaining slots invalidated (flow rows
    zeroed, rules `enable=0`, hash buckets + flow-id-map entries `valid=0`).
    Previously a reload that *shrank* the config left the deleted flows / punt /
    forward / TEST_RX entries live, since the RTL commit only copies
    shadow→live without touching un-written slots. HW-validated on the loopback
    (4-flow multiflow, lost_est=0, correct per-slot classification).
  - **Slow-path inject window bounds-checks its inputs** (`pw_inject_tx_window`):
    `byte_len` is clamped to the 512 B buffer and out-of-range DATA word writes
    are dropped, so a malformed host inject can't alias onto a valid beat or emit
    a frame longer than the buffer. (RTL; ships in the next bitstream.)
  - **TX-arbiter source-select width** (`pw_data_plane_axis` `SELW`) widened to
    `$clog2(PW_PORTS + 2)` to cover the host-inject source index (`PW_PORTS+1`);
    the old `+1` was correct only by luck at `PW_PORTS=2`. (RTL; future-proofs
    `PW_PORTS≥3`.)
  - **config.load now rolls back on a staging failure** instead of swapping the
    daemon's view to a config the FPGA may not actually hold. If programming a
    card hard-fails (BAR error / card drop), the daemon re-programs the previous
    config, keeps it running, and rejects the load with an error — matching the
    documented behavior (`docs/design/daemon.md`). A half-applied config (daemon
    view != FPGA) was the worst failure mode for a tester.

  - **Punt rules narrowed; fake backend no longer a silent default.** BGP punt
    now matches **TCP port 179 only** (one rule per direction — listener dst:179,
    initiator src:179) instead of all TCP, so generated TCP test traffic (e.g. a
    SYN flood on other ports) is not swallowed by the slow path. IS-IS punt now
    matches the 802.3/LLC DSAP/SSAP (0xFEFE) via a UDF instead of a catch-all
    that punted **every** frame on the ingress (fails safe: under-matches rather
    than over-matches if the parser's L3 base differs for length-encoded frames).
    Pure compiler change (existing bitstream's L4-port comparators + UDFs);
    HW-confirmed it programs cleanly with the data plane at loss=0. The daemon
    no longer falls back to the no-op **fake backend by default** — a BAR-open
    failure is now an error unless `--allow-fake`/`-F` is passed (dev/CI), so a
    real deployment can't look healthy while silently dropping all CSR writes.
  - **Code-review hardening (config/validation/daemon).** `rate_pps` is now
    realized (compiler computes pps × frame bytes → token rate; a pps-only flow
    transmitted 0 frames before — HW-validated tx>0, loss=0). The config parser
    now validates traffic: exactly one of `rate_bps`/`rate_pps`, frame-length
    range [64,1518], `frame_len_min ≤ frame_len_max`, `frame_len_step ≥ 1`, and
    `frame_len` vs the `frame_len_min/max/step` triple are mutually exclusive
    (schema gained the matching `oneOf`; max tightened 9216→1518 to the FIFO/RTL
    limit). `program_backends` returns the worst hard status (card drop / BAR
    error), and `config.load` reports it (`ok=false` + `program_error`) instead
    of always succeeding. RPC `config.load` response key fixed
    `n_classifier_rules`→`n_classifier_rows` (matches the CLI + docs; the CLI
    printed 0 rows). `pw_rfc2544` now aborts on any CSR op failure (naming the
    failing access) and validates `trial_ms`.

### Documentation
- Initial design docs under `docs/design/` and phase plan under
  `docs/phases/`
- README updated to reflect the current implementation status
- Per-board bring-up notes in `fpga/as02mc04/docs/`
- This CHANGELOG
- RPC reference: `docs/design/rpc-protocol.md`
- Getting-started: `docs/guides/getting-started.md`
