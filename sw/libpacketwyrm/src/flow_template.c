/* Flow template builder + software model of the FPGA patch engine.
 * See packetwyrm/flow_template.h and the wire-row description in csr.h.
 *
 * The byte layout produced here is, field for field, what the pre-template
 * generator laid out in RTL (kept as sim/ref/pw_flow_gen_multi_ref.sv): the
 * sim/flow_gen_equiv_tb testbench proves old-RTL == new-RTL(row from here)
 * byte for byte. When adding a header format, only this file changes. */

#include "packetwyrm/flow_template.h"

#include <string.h>

#define PW_TEST_HDR_MAGIC 0xA5027E57u

/* IPv6 modifier salts (formerly RTL localparams; now pure host convention --
 * the FPGA just XORs whatever constant sits under the patch mask). */
static const uint32_t LANE_SALT[4] = { 0x00000000u, 0x9E3779B1u, 0x85EBCA77u, 0xC2B2AE3Du };
#define SALT_SIP 0x00000000u
#define SALT_DIP 0x5A5A5A5Au

static uint32_t scramble(uint32_t x) {          /* xorshift32 */
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    return x;
}
static uint16_t fold16(uint32_t s) {
    while (s >> 16) s = (s & 0xFFFFu) + (s >> 16);
    return (uint16_t)s;
}

/* ---- template under construction ---------------------------------------- */
struct lane { uint32_t mask, k; uint8_t rand, off; };

struct tb {
    uint8_t t[PWFPGA_FLOW_TMPL_BYTES];        /* template bytes */
    uint8_t m[PWFPGA_FLOW_TMPL_BYTES];        /* patch mask */
    uint8_t sel[PWFPGA_FLOW_TMPL_BYTES / 2];  /* per-16-bit-lane source */
    size_t  o;                                /* write cursor */
    int     err;
    struct lane lane[PWFPGA_FLOW_ADDR_LANES];
    uint16_t pmask[PWFPGA_FLOW_PORT_LANES];
    uint8_t  prand[PWFPGA_FLOW_PORT_LANES];
};

static void put8(struct tb *b, unsigned v) {
    if (b->o >= sizeof b->t) { b->err = 1; return; }
    b->t[b->o++] = (uint8_t)v;
}
static void put16(struct tb *b, unsigned v) { put8(b, v >> 8); put8(b, v); }
static void put32(struct tb *b, uint32_t v) { put16(b, v >> 16); put16(b, v & 0xFFFFu); }
static void putn(struct tb *b, const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n; i++) put8(b, p[i]);
}

/* Make the masked bits of the (already written) 16-bit field at `off` dynamic:
 * per frame they become source `sel` XOR `k`. Unmasked bits keep their value. */
static void patch16(struct tb *b, size_t off, unsigned sel, uint16_t mask, uint16_t k) {
    if (!mask) return;
    if ((off & 1u) || off + 2 > sizeof b->t) { b->err = 1; return; }
    uint8_t mh = (uint8_t)(mask >> 8), ml = (uint8_t)mask;
    b->m[off]     = mh;
    b->m[off + 1] = ml;
    b->t[off]     = (uint8_t)((b->t[off]     & ~mh) | ((k >> 8) & mh));
    b->t[off + 1] = (uint8_t)((b->t[off + 1] & ~ml) | (k & ml));
    b->sel[off / 2] = (uint8_t)sel;
}
/* A field that is entirely generated (length / checksum / seq / timestamp). */
static void dyn16(struct tb *b, unsigned sel) {
    size_t off = b->o;
    put16(b, 0);
    patch16(b, off, sel, 0xFFFFu, 0);
}

/* 32-bit modifier group at `off` (address word): mode 0 static, 2 random
 * (xorshift32(seq) ^ k), else increment (seq + inc_off << 28). Records the
 * matching checksum lane when `ln` is given. */
static void mod32(struct tb *b, size_t off, unsigned mode, uint32_t mask,
                  uint32_t k, unsigned inc_off, struct lane *ln) {
    mode &= 3u;
    if (mode == 0 || mask == 0) return;
    int rnd = (mode == 2);
    unsigned hi = rnd ? PWFPGA_PSRC_SCR1
                      : (inc_off ? PWFPGA_PSRC_SEQ1P1 + (inc_off - 1) : PWFPGA_PSRC_SEQ1);
    unsigned lo = rnd ? PWFPGA_PSRC_SCR0 : PWFPGA_PSRC_SEQ0;
    if (!rnd) k = 0;
    patch16(b, off,     hi, (uint16_t)(mask >> 16), (uint16_t)(k >> 16));
    patch16(b, off + 2, lo, (uint16_t)mask,         (uint16_t)k);
    if (ln) {
        ln->mask = mask; ln->k = k;
        ln->rand = (uint8_t)rnd; ln->off = (uint8_t)(rnd ? 0 : inc_off);
    }
}
/* 16-bit modifier (VLAN id / L4 port): random = xorshift32(seq)[18:3]. */
static void mod16(struct tb *b, size_t off, unsigned mode, uint16_t mask, int port_lane) {
    mode &= 3u;
    if (mode == 0 || mask == 0) return;
    int rnd = (mode == 2);
    patch16(b, off, rnd ? PWFPGA_PSRC_SCRP : PWFPGA_PSRC_SEQ0, mask, 0);
    if (port_lane >= 0) {
        b->pmask[port_lane] = mask;
        b->prand[port_lane] = (uint8_t)rnd;
    }
}
/* 48-bit modifier (MAC): increment = seq[47:0]; random = {xorshift32(seq[63:32]),
 * xorshift32(seq[31:0])}[47:0]. mask is 6 bytes, MSB first. */
static void mod48(struct tb *b, size_t off, unsigned mode, const uint8_t mask[6]) {
    static const uint8_t inc[3] = { PWFPGA_PSRC_SEQ2,  PWFPGA_PSRC_SEQ1, PWFPGA_PSRC_SEQ0 };
    static const uint8_t rnd[3] = { PWFPGA_PSRC_SCRH0, PWFPGA_PSRC_SCR1, PWFPGA_PSRC_SCR0 };
    mode &= 3u;
    if (mode == 0) return;
    for (int i = 0; i < 3; i++)
        patch16(b, off + 2u * (unsigned)i, (mode == 2) ? rnd[i] : inc[i],
                (uint16_t)((mask[2 * i] << 8) | mask[2 * i + 1]), 0);
}

/* Sum of the STATIC 16-bit words (patched bits read as 0) over [off, off+n). */
static uint32_t static_sum(const struct tb *b, size_t off, size_t n) {
    uint32_t s = 0;
    for (size_t i = off; i + 1 < off + n; i += 2)
        s += (uint32_t)((b->t[i] & ~b->m[i]) << 8) | (uint32_t)(b->t[i + 1] & ~b->m[i + 1]);
    return s;
}

/* IPv4 header (20 B). The total length and checksum are per-frame; src/dst
 * may carry a modifier (inner header only). Returns the header offset. */
static size_t put_ipv4(struct tb *b, uint8_t tos, uint8_t ttl, uint8_t proto,
                       uint32_t src, uint32_t dst, unsigned len_sel, unsigned csum_sel) {
    size_t h = b->o;
    put8(b, 0x45); put8(b, tos);
    dyn16(b, len_sel);                     /* total length */
    put16(b, 0x0000); put16(b, 0x4000);    /* id 0, DF */
    put8(b, ttl); put8(b, proto);
    dyn16(b, csum_sel);                    /* header checksum */
    put32(b, src); put32(b, dst);
    return h;
}
/* IPv6 header (40 B): traffic class = tos, flow label 0. */
static size_t put_ipv6(struct tb *b, uint8_t tos, uint8_t hop, uint8_t next,
                       const uint8_t src[16], const uint8_t dst[16], unsigned len_sel) {
    size_t h = b->o;
    put8(b, 0x60 | (tos >> 4)); put8(b, (tos & 0x0Fu) << 4); put16(b, 0);
    dyn16(b, len_sel);                     /* payload length */
    put8(b, next); put8(b, hop);
    putn(b, src, 16); putn(b, dst, 16);
    return h;
}

/* v6 address modifier: four independent 32-bit lanes, lane 0 = address bits
 * [31:0] (the last four bytes). lo32 is the low-32 mask, hi[] the upper 96 bits
 * little-endian by byte (hi[0] = address bits [39:32]). */
static void mod_ipv6(struct tb *b, size_t addr_off, unsigned mode, uint32_t lo32,
                     const uint8_t hi[12], uint32_t field_salt, struct lane *lanes) {
    for (unsigned l = 0; l < 4; l++) {
        uint32_t m = (l == 0) ? lo32
                   : ((uint32_t)hi[4 * (l - 1)]            | ((uint32_t)hi[4 * (l - 1) + 1] << 8) |
                      ((uint32_t)hi[4 * (l - 1) + 2] << 16) | ((uint32_t)hi[4 * (l - 1) + 3] << 24));
        mod32(b, addr_off + (3 - l) * 4, mode, m,
              scramble(field_salt ^ LANE_SALT[l]), l, &lanes[l]);
    }
}

pw_status pwfpga_flow_row_build(const struct pwfpga_flow_config *c,
                                struct pwfpga_flow_row *row) {
    if (!c || !row) return PW_E_INVAL;
    struct tb b;
    memset(&b, 0, sizeof b);
    memset(row, 0, sizeof *row);

    unsigned tmpl    = c->frame_template & 3u;
    unsigned encap   = c->encap_type & 3u;
    int      is_v6   = (c->ip_version == 6);
    int      outer_v6 = (c->outer_ip_version == 6);
    int      is_tcp  = (c->l4_proto == 6);
    unsigned l4hl    = is_tcp ? 20u : 8u;
    uint8_t  l4proto = is_tcp ? 6 : 17;
    uint8_t  tos     = (uint8_t)(c->dscp << 2);          /* DSCP<<2, ECN 0 */
    uint16_t inner_et = is_v6 ? 0x86DD : 0x0800;
    int      has_l4  = (tmpl == PWFPGA_FRAME_TEMPLATE_TEST || tmpl == PWFPGA_FRAME_TEMPLATE_L4RAW);
    unsigned inner_iphl = is_v6 ? 40u : 20u;

    /* Raw L2/L3 templates never carry encapsulation (the validator rejects it
     * for YAML configs; refuse it here too rather than emit a malformed frame). */
    if (encap != 0 && !has_l4) return PW_E_INVAL;

    uint16_t len_base[PWFPGA_FLOW_LEN_SLOTS] = {0};
    uint16_t csum_base[2] = {0};
    uint16_t l4_base = 0;
    unsigned l4_len_mul = 0, add_seq64 = 0, add_seq32 = 0;

    /* ---- Ethernet [+ 802.1Q] ------------------------------------------- */
    putn(&b, c->dst_mac, 6);
    putn(&b, c->src_mac, 6);
    mod48(&b, 0, c->dst_mac_mod, c->dst_mac_mask);
    mod48(&b, 6, c->src_mac_mod, c->src_mac_mask);
    if (c->vlan_enable & 1u) {
        put16(&b, 0x8100);
        size_t tci = b.o;
        put16(&b, c->vlan_id & 0x0FFFu);                 /* PCP/DEI 0 */
        mod16(&b, tci, c->vlan_mod, c->vlan_mask & 0x0FFFu, -1);
    }

    /* ---- encapsulation prefix: outer IP + tunnel header ---------------- */
    if (encap != 0) {
        unsigned enc_hdr = (encap == PWFPGA_ENCAP_GRE) ? 4u
                         : (encap == PWFPGA_ENCAP_ETHERIP) ? 16u : 0u;
        uint8_t  o_proto = (encap == PWFPGA_ENCAP_IPIP) ? (is_v6 ? 41 : 4)
                         : (encap == PWFPGA_ENCAP_GRE)  ? 47 : 97;
        uint8_t  o_tos   = (uint8_t)(c->outer_dscp << 2);
        /* outer payload = tunnel header + inner IP packet (+ paylen per frame) */
        unsigned o_pl = enc_hdr + inner_iphl + l4hl;
        if (outer_v6) {
            put16(&b, 0x86DD);
            put_ipv6(&b, o_tos, c->outer_ttl, o_proto,
                     c->outer_ipv6_src, c->outer_ipv6_dst, PWFPGA_PSRC_LEN0);
            len_base[0] = (uint16_t)o_pl;
        } else {
            put16(&b, 0x0800);
            size_t h = put_ipv4(&b, o_tos, c->outer_ttl, o_proto,
                                c->outer_src_ipv4, c->outer_dst_ipv4,
                                PWFPGA_PSRC_LEN0, PWFPGA_PSRC_CSUM0);
            len_base[0]  = (uint16_t)(20u + o_pl);
            csum_base[0] = fold16(static_sum(&b, h, 20) + len_base[0]);
        }
        if (encap == PWFPGA_ENCAP_GRE) {
            put16(&b, 0x0000); put16(&b, inner_et);       /* flags/ver 0, protocol */
        } else if (encap == PWFPGA_ENCAP_ETHERIP) {
            put16(&b, 0x3000);                            /* EtherIP version 3 */
            putn(&b, c->inner_dst_mac, 6);
            putn(&b, c->inner_src_mac, 6);
            put16(&b, inner_et);
        }
        /* IPIP: the inner IP follows directly. */
    } else {
        put16(&b, (tmpl == PWFPGA_FRAME_TEMPLATE_L2RAW && c->l2_ethertype)
                  ? c->l2_ethertype : inner_et);
    }

    /* ---- inner IP ------------------------------------------------------ */
    size_t ip_off = b.o;
    if (tmpl != PWFPGA_FRAME_TEMPLATE_L2RAW) {
        /* IP-carried length = [L4 header +] payload; L3RAW has no L4. */
        unsigned ip_pl = has_l4 ? l4hl : 0u;
        if (is_v6) {
            put_ipv6(&b, tos, c->ttl, l4proto, c->ipv6_src, c->ipv6_dst, PWFPGA_PSRC_LEN1);
            len_base[1] = (uint16_t)ip_pl;
            mod_ipv6(&b, ip_off + 8,  c->src_ipv4_mod, c->src_ipv4_mask,
                     c->src_ipv6_mask_hi, SALT_SIP, &b.lane[0]);
            mod_ipv6(&b, ip_off + 24, c->dst_ipv4_mod, c->dst_ipv4_mask,
                     c->dst_ipv6_mask_hi, SALT_DIP, &b.lane[4]);
        } else {
            put_ipv4(&b, tos, c->ttl, l4proto, c->src_ipv4, c->dst_ipv4,
                     PWFPGA_PSRC_LEN1, PWFPGA_PSRC_CSUM1);
            mod32(&b, ip_off + 12, c->src_ipv4_mod, c->src_ipv4_mask, 0, 0, &b.lane[0]);
            mod32(&b, ip_off + 16, c->dst_ipv4_mod, c->dst_ipv4_mask, 0, 0, &b.lane[4]);
            len_base[1]  = (uint16_t)(20u + ip_pl);
            csum_base[1] = fold16(static_sum(&b, ip_off, 20) + len_base[1]);
        }
    }

    /* ---- L4 + test header ---------------------------------------------- */
    size_t l4_off = b.o;
    if (has_l4) {
        put16(&b, c->udp_src_port);
        put16(&b, c->udp_dst_port);
        mod16(&b, l4_off,     c->udp_src_mod, c->udp_src_mask, 0);
        mod16(&b, l4_off + 2, c->udp_dst_mod, c->udp_dst_mask, 1);
        if (is_tcp) {
            dyn16(&b, PWFPGA_PSRC_SEQ1);                  /* TCP seq = test seq[31:0] */
            dyn16(&b, PWFPGA_PSRC_SEQ0);
            put32(&b, 0);                                 /* ack */
            put8(&b, 0x50); put8(&b, c->tcp_flags);       /* data offset 5 | flags */
            put16(&b, 0xFFFF);                            /* window */
            dyn16(&b, PWFPGA_PSRC_L4CSUM);                /* partial checksum */
            put16(&b, 0);                                 /* urgent */
            l4_len_mul = 1; add_seq32 = 1;
        } else {
            dyn16(&b, PWFPGA_PSRC_LEN2);                  /* UDP length */
            len_base[2] = 8;
            if (is_v6) {                                  /* v6: partial checksum */
                dyn16(&b, PWFPGA_PSRC_L4CSUM);
                l4_len_mul = 2;              /* pseudo-hdr + UDP length */
            } else {
                put16(&b, 0);                             /* v4 UDP: checksum 0 */
            }
        }
    }
    size_t ovh = b.o;                 /* header bytes of a zero-payload frame */
    if (tmpl == PWFPGA_FRAME_TEMPLATE_TEST) {
        put32(&b, PW_TEST_HDR_MAGIC);
        put16(&b, 0x0001); put16(&b, 0x0000);             /* version 1, reserved */
        put32(&b, c->global_flow_id);
        dyn16(&b, PWFPGA_PSRC_SEQ3); dyn16(&b, PWFPGA_PSRC_SEQ2);
        dyn16(&b, PWFPGA_PSRC_SEQ1); dyn16(&b, PWFPGA_PSRC_SEQ0);
        dyn16(&b, PWFPGA_PSRC_TS3);  dyn16(&b, PWFPGA_PSRC_TS2);
        dyn16(&b, PWFPGA_PSRC_TS1);  dyn16(&b, PWFPGA_PSRC_TS0);
        put32(&b, 0);                                     /* pad to 32 bytes */
        add_seq64 = 1;
    }
    if (b.err) return PW_E_INVAL;     /* header does not fit the template */

    /* L4 partial-checksum base: pseudo-header (static address bits, protocol,
     * the constant part of the L4 length) + everything static from the L4
     * header to the end of the template. Patched fields read as 0 here and are
     * added per frame by the FPGA; the tx timestamp is excluded by design
     * (pw_ts_insert folds the departure stamp in at egress). */
    if (has_l4) {
        uint32_t s = l4proto + l4_len_mul * l4hl + static_sum(&b, l4_off, b.o - l4_off);
        s += is_v6 ? static_sum(&b, ip_off + 8, 32) : static_sum(&b, ip_off + 12, 8);
        l4_base = fold16(s);
    }

    /* Token cost meters the smallest legal frame of this flow (or the
     * configured minimum if larger); the cap is the configured burst bytes. */
    unsigned min_legal = (unsigned)ovh + (tmpl == PWFPGA_FRAME_TEMPLATE_TEST ? 32u : 0u);
    unsigned cost = (c->frame_len_min > min_legal) ? c->frame_len_min : min_legal;

    uint32_t *w = row->w;
    w[PWFPGA_FLOW_W_CTRL]    = ((uint32_t)(c->enable & c->tx_enable) & 1u)
                             | ((uint32_t)(c->egress_local_port & 0xFu) << 4)
                             | ((uint32_t)tmpl << 8)
                             | ((uint32_t)(ovh & 0xFFFu) << 16);
    w[PWFPGA_FLOW_W_TOKENS]  = c->tokens_per_tick_fp;
    w[PWFPGA_FLOW_W_BUCKET]  = (uint32_t)c->burst_bytes | ((uint32_t)(cost & 0xFFFFu) << 16);
    w[PWFPGA_FLOW_W_LEN]     = (uint32_t)c->frame_len_min | ((uint32_t)c->frame_len_max << 16);
    w[PWFPGA_FLOW_W_STEP_L4] = (uint32_t)c->frame_len_step | ((uint32_t)l4_base << 16);
    w[PWFPGA_FLOW_W_LENB01]  = (uint32_t)len_base[0] | ((uint32_t)len_base[1] << 16);
    w[PWFPGA_FLOW_W_LENB2]   = (uint32_t)len_base[2];
    w[PWFPGA_FLOW_W_CSUMB]   = (uint32_t)csum_base[0] | ((uint32_t)csum_base[1] << 16);
    w[PWFPGA_FLOW_W_PMASK]   = (uint32_t)b.pmask[0] | ((uint32_t)b.pmask[1] << 16);
    uint32_t flags = 0;
    for (unsigned i = 0; i < PWFPGA_FLOW_ADDR_LANES; i++) {
        flags |= (uint32_t)(b.lane[i].rand & 1u) << i;
        flags |= (uint32_t)(b.lane[i].off & 3u) << (8 + 2 * i);
        w[PWFPGA_FLOW_W_LANE_MASK + i] = b.lane[i].mask;
        w[PWFPGA_FLOW_W_LANE_K + i]    = b.lane[i].k;
    }
    flags |= (uint32_t)(b.prand[0] & 1u) << 24;
    flags |= (uint32_t)(b.prand[1] & 1u) << 25;
    flags |= (uint32_t)(l4_len_mul & 3u) << 26;
    flags |= (uint32_t)add_seq64 << 28;
    flags |= (uint32_t)add_seq32 << 29;
    w[PWFPGA_FLOW_W_FLAGS]   = flags;
    w[PWFPGA_FLOW_W_MAGIC]   = PWFPGA_FLOW_ROW_MAGIC;

    for (unsigned beat = 0; beat < PWFPGA_FLOW_TMPL_BEATS; beat++) {
        uint32_t *e = &w[PWFPGA_FLOW_W_TMPL + beat * PWFPGA_FLOW_BEAT_WORDS];
        for (unsigned k = 0; k < 8; k++) {
            e[k / 4]     |= (uint32_t)b.t[beat * 8 + k] << (8 * (k % 4));
            e[2 + k / 4] |= (uint32_t)b.m[beat * 8 + k] << (8 * (k % 4));
        }
        for (unsigned l = 0; l < 4; l++)
            e[4] |= (uint32_t)(b.sel[beat * 4 + l] & 0x1Fu) << (5 * l);
    }
    return PW_OK;
}

/* ---- software model of the generator ------------------------------------ */
int pwfpga_flow_row_emit(const struct pwfpga_flow_row *row, uint64_t seq,
                         uint64_t ts, uint16_t eff_len,
                         uint8_t *buf, size_t cap, size_t *hdr_len) {
    const uint32_t *w = row->w;
    unsigned tmpl  = pwfpga_flow_row_template(row);
    unsigned ovh   = pwfpga_flow_row_ovh(row);
    unsigned floor = (tmpl == PWFPGA_FRAME_TEMPLATE_TEST) ? 32u : 0u;
    /* Stage-A length math of pw_flow_gen_multi (12-bit payload / frame length). */
    uint32_t paylen = ((uint32_t)eff_len > ovh + floor)
                    ? (((uint32_t)eff_len - ovh) & 0xFFFu) : floor;
    uint32_t flen   = (ovh + paylen) & 0xFFFu;
    if (flen > cap) return -1;

    uint32_t s32  = (uint32_t)seq;
    uint32_t scrl = scramble(s32);
    uint32_t scrh = scramble((uint32_t)(seq >> 32));
    uint16_t seqw[4] = { (uint16_t)seq, (uint16_t)(seq >> 16),
                         (uint16_t)(seq >> 32), (uint16_t)(seq >> 48) };
    uint16_t scrp = (uint16_t)(scrl >> 3);
    uint32_t flags = w[PWFPGA_FLOW_W_FLAGS];

    /* checksum operands that vary per frame */
    uint32_t a = 0, a4 = 0;
    for (unsigned i = 0; i < PWFPGA_FLOW_ADDR_LANES; i++) {
        uint32_t rot = ((flags >> i) & 1u)
                     ? (scrl ^ w[PWFPGA_FLOW_W_LANE_K + i])
                     : (s32 + (((flags >> (8 + 2 * i)) & 3u) << 28));
        uint32_t v = rot & w[PWFPGA_FLOW_W_LANE_MASK + i];
        uint32_t h = (v >> 16) + (v & 0xFFFFu);
        a += h;
        if (i == 0 || i == 4) a4 += h;
    }
    uint32_t pm = w[PWFPGA_FLOW_W_PMASK];
    uint32_t p  = ((pm & 0xFFFFu) & (((flags >> 24) & 1u) ? scrp : seqw[0]))
                + ((pm >> 16)     & (((flags >> 25) & 1u) ? scrp : seqw[0]));

    uint16_t src[32] = {0};
    src[PWFPGA_PSRC_SEQ0] = seqw[0]; src[PWFPGA_PSRC_SEQ1] = seqw[1];
    src[PWFPGA_PSRC_SEQ2] = seqw[2]; src[PWFPGA_PSRC_SEQ3] = seqw[3];
    src[PWFPGA_PSRC_SEQ1P1] = (uint16_t)(seqw[1] + 0x1000u);
    src[PWFPGA_PSRC_SEQ1P2] = (uint16_t)(seqw[1] + 0x2000u);
    src[PWFPGA_PSRC_SEQ1P3] = (uint16_t)(seqw[1] + 0x3000u);
    src[PWFPGA_PSRC_SCR0]  = (uint16_t)scrl; src[PWFPGA_PSRC_SCR1] = (uint16_t)(scrl >> 16);
    src[PWFPGA_PSRC_SCRH0] = (uint16_t)scrh; src[PWFPGA_PSRC_SCRP] = scrp;
    src[PWFPGA_PSRC_TS0] = (uint16_t)ts;         src[PWFPGA_PSRC_TS1] = (uint16_t)(ts >> 16);
    src[PWFPGA_PSRC_TS2] = (uint16_t)(ts >> 32); src[PWFPGA_PSRC_TS3] = (uint16_t)(ts >> 48);
    src[PWFPGA_PSRC_LEN0] = (uint16_t)((w[PWFPGA_FLOW_W_LENB01] & 0xFFFFu) + paylen);
    src[PWFPGA_PSRC_LEN1] = (uint16_t)((w[PWFPGA_FLOW_W_LENB01] >> 16) + paylen);
    src[PWFPGA_PSRC_LEN2] = (uint16_t)((w[PWFPGA_FLOW_W_LENB2] & 0xFFFFu) + paylen);
    src[PWFPGA_PSRC_CSUM0] = (uint16_t)~fold16((w[PWFPGA_FLOW_W_CSUMB] & 0xFFFFu) + paylen);
    src[PWFPGA_PSRC_CSUM1] = (uint16_t)~fold16((w[PWFPGA_FLOW_W_CSUMB] >> 16) + paylen + a4);
    {
        uint32_t s = (w[PWFPGA_FLOW_W_STEP_L4] >> 16) + ((flags >> 26) & 3u) * paylen + a + p;
        if ((flags >> 28) & 1u) s += (uint32_t)seqw[3] + seqw[2] + seqw[1] + seqw[0];
        if ((flags >> 29) & 1u) s += (uint32_t)seqw[1] + seqw[0];
        src[PWFPGA_PSRC_L4CSUM] = (uint16_t)~fold16(s);
    }

    for (uint32_t off = 0; off < flen; off++) {
        uint8_t out = 0;
        if (off < PWFPGA_FLOW_TMPL_BYTES) {
            const uint32_t *e = &w[PWFPGA_FLOW_W_TMPL + (off / 8) * PWFPGA_FLOW_BEAT_WORDS];
            unsigned k = off % 8;
            uint8_t  t = (uint8_t)(e[k / 4] >> (8 * (k % 4)));
            uint8_t  m = (uint8_t)(e[2 + k / 4] >> (8 * (k % 4)));
            uint16_t d = src[(e[4] >> (5 * (k / 2))) & 0x1Fu];
            out = (uint8_t)(t ^ (m & ((k & 1u) ? (uint8_t)d : (uint8_t)(d >> 8))));
        }
        buf[off] = out;
    }
    if (hdr_len) *hdr_len = ovh + floor;
    return (int)flen;
}
