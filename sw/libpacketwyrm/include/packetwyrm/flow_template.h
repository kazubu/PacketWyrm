/* Flow template builder + software model of the FPGA patch engine.
 *
 * The generator (rtl/phase3/pw_flow_gen_multi.sv) is protocol-agnostic: it
 * streams a host-built header template out of block RAM and overlays a few
 * per-frame values on it (struct pwfpga_flow_row, csr.h). ALL knowledge of
 * Ethernet / VLAN / IP / tunnels / UDP / TCP / the PacketWyrm test header
 * lives here, in pwfpga_flow_row_build().
 *
 * pwfpga_flow_row_emit() is a bit-exact C model of what the FPGA does with a
 * row. `flow preview` is built on it (so the preview is, by construction, the
 * frame the hardware generates from the very row that gets programmed), and
 * the unit tests use it to pin the builder against an independent model of
 * the pre-template generator. */
#ifndef PACKETWYRM_FLOW_TEMPLATE_H
#define PACKETWYRM_FLOW_TEMPLATE_H

#include <stddef.h>
#include <stdint.h>
#include "packetwyrm/csr.h"
#include "packetwyrm/types.h"

/* Compile one structured flow description into its flow-table wire row.
 * Returns PW_E_INVAL for a combination the generator cannot express (a raw
 * L2/L3 template with encapsulation, or a header that does not fit the
 * template). A disabled flow (enable && tx_enable == 0) still yields a
 * well-formed row with valid = 0. */
pw_status pwfpga_flow_row_build(const struct pwfpga_flow_config *cfg,
                                struct pwfpga_flow_row *row);

/* Software model of the generator for ONE frame of `row`.
 *   seq      the flow's 64-bit sequence number for this frame
 *   ts       the generator's launch timestamp (the test header's tx_ts as it
 *            leaves the generator; pw_ts_insert re-stamps it at egress)
 *   eff_len  the swept total L2 length for this frame (frame_len_min ..
 *            frame_len_max); clamped up to the template's minimum like the RTL
 * Writes the frame into buf and returns its length, or -1 if it does not fit
 * `cap`. *hdr_len (optional) receives the template's header byte count (ovh,
 * plus the 32-byte test header for the TEST template); bytes beyond are zero. */
int pwfpga_flow_row_emit(const struct pwfpga_flow_row *row, uint64_t seq,
                         uint64_t ts, uint16_t eff_len,
                         uint8_t *buf, size_t cap, size_t *hdr_len);

/* Row field accessors shared by the builder, the model and the tests. */
static inline unsigned pwfpga_flow_row_valid(const struct pwfpga_flow_row *r) {
    return r->w[PWFPGA_FLOW_W_CTRL] & 1u;
}
static inline unsigned pwfpga_flow_row_template(const struct pwfpga_flow_row *r) {
    return (r->w[PWFPGA_FLOW_W_CTRL] >> 8) & 3u;
}
static inline unsigned pwfpga_flow_row_ovh(const struct pwfpga_flow_row *r) {
    return (r->w[PWFPGA_FLOW_W_CTRL] >> 16) & 0xFFFu;
}
static inline unsigned pwfpga_flow_row_cost(const struct pwfpga_flow_row *r) {
    return (r->w[PWFPGA_FLOW_W_BUCKET] >> 16) & 0xFFFFu;
}

#endif
