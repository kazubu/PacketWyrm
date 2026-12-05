/* Simulation DPI bridge: lets the RTL testbenches build generator rows with the
 * REAL host template builder (sw/libpacketwyrm/src/flow_template.c) instead of
 * a third hand-written copy of the header layout.
 *
 * Input is the legacy structured row exactly as the pre-template RTL decoded it
 * (pw_decode_flow_row: 256 bytes, byte k in bits [8k +: 8]) -- which is, byte
 * for byte, struct pwfpga_flow_config. Output is the 160-word wire row.
 *
 * svBitVecVal is uint32_t; plain C types are used so this file needs no
 * simulator headers. */
#include <stdint.h>
#include <string.h>

#include "packetwyrm/flow_template.h"

int pw_dpi_flow_row_build(const uint32_t *cfg, uint32_t *row);

int pw_dpi_flow_row_build(const uint32_t *cfg, uint32_t *row) {
    struct pwfpga_flow_config c;
    struct pwfpga_flow_row    r;
    memcpy(&c, cfg, sizeof c);                 /* little-endian host: bytes in order */
    pw_status st = pwfpga_flow_row_build(&c, &r);
    if (st != PW_OK) {
        memset(row, 0, sizeof r.w);
        return (int)st;
    }
    memcpy(row, r.w, sizeof r.w);
    return 0;
}

/* One frame of `row` (160 words) as the host's model of the generator emits it.
 * Returns the frame length, or -1. `buf` receives up to `cap` bytes. */
int pw_dpi_flow_row_emit(const uint32_t *row, uint64_t seq, uint64_t ts, int eff_len,
                         uint8_t *buf, int cap);

int pw_dpi_flow_row_emit(const uint32_t *row, uint64_t seq, uint64_t ts, int eff_len,
                         uint8_t *buf, int cap) {
    struct pwfpga_flow_row r;
    memcpy(r.w, row, sizeof r.w);
    return pwfpga_flow_row_emit(&r, seq, ts, (uint16_t)eff_len, buf, (size_t)cap, NULL);
}
