/* Generated-frame preview -- see packetwyrm/frame_preview.h.
 *
 * There is no frame layout code here: the preview runs the SAME host template
 * builder that programs the card (pwfpga_flow_row_build) and the software model
 * of the FPGA patch engine (pwfpga_flow_row_emit), so what it shows is, by
 * construction, the frame the generator emits for that sequence number. */
#include "packetwyrm/frame_preview.h"
#include "packetwyrm/flow_compiler.h"
#include "packetwyrm/flow_template.h"
#include "packetwyrm/types.h"
#include <string.h>

static uint16_t rbe16(const uint8_t *b) { return (uint16_t)((b[0] << 8) | b[1]); }
static void wbe16(uint8_t *b, uint16_t v) { b[0] = (uint8_t)(v >> 8); b[1] = (uint8_t)v; }

/* Returns total L2 length (pre-FCS), or -1 on unsupported/overflow.
 * *built receives the number of header+test-header bytes (rest is zero pad). */
int pw_flow_build_preview(const struct pw_flow *f, uint32_t seq,
                          uint8_t *buf, size_t cap, size_t *built) {
    memset(buf, 0, cap);
    size_t frame_len = f->traffic.frame_len_fixed_set
                       ? f->traffic.frame_len_fixed : f->traffic.frame_len_min;
    if (frame_len < 14 || frame_len > 9100 || frame_len > cap) return -1;

    struct pwfpga_flow_config spec;
    struct pwfpga_flow_row row;
    memset(&spec, 0, sizeof spec);
    pw_flow_fill_frame_spec(f, &spec);
    spec.enable = spec.tx_enable = 1;
    if (pwfpga_flow_row_build(&spec, &row) != PW_OK) return -1;

    /* The generator clamps a too-short length UP to the template's floor; the
     * model does the same. Timestamp 0: hardware stamps the departure time at
     * egress (pw_ts_insert) and folds it into the L4 checksum there, so for
     * ts = 0 the partial TCP / UDP-over-IPv6 checksum the generator emits is
     * already the complete one. */
    size_t hdr = 0;
    int len = pwfpga_flow_row_emit(&row, seq, 0, (uint16_t)frame_len, buf, cap, &hdr);
    if (len < 0) return -1;
    if (built) *built = hdr;

    /* The one deliberate difference from the wire: the generator sends UDP over
     * IPv4 with checksum 0 ("not computed"); the preview fills in the real
     * value so decoders show a verifiable datagram. */
    unsigned tmpl = spec.frame_template & 3u;
    if ((tmpl == PWFPGA_FRAME_TEMPLATE_TEST || tmpl == PWFPGA_FRAME_TEMPLATE_L4RAW) &&
        spec.ip_version != 6 && spec.l4_proto != 6) {
        size_t l4 = pwfpga_flow_row_ovh(&row) - 8u;      /* UDP header offset */
        const uint8_t *ip = buf + l4 - 20;                /* inner IPv4 header */
        uint32_t sum = 17u + rbe16(buf + l4 + 4);
        sum += rbe16(ip + 12) + rbe16(ip + 14) + rbe16(ip + 16) + rbe16(ip + 18);
        for (size_t i = l4; i + 1 < (size_t)len; i += 2) sum += rbe16(buf + i);
        if (((size_t)len - l4) & 1u) sum += (uint32_t)buf[len - 1] << 8;
        while (sum >> 16) sum = (sum & 0xFFFFu) + (sum >> 16);
        wbe16(buf + l4 + 6, sum == 0xFFFFu ? 0xFFFFu : (uint16_t)~sum);  /* 0 means "none" */
    }
    return len;
}
