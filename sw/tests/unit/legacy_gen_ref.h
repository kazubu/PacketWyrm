/* Independent C port of the PRE-TEMPLATE generator (the structured-row
 * pw_flow_gen_multi, now sim/ref/pw_flow_gen_multi_ref.sv + pw_decode_flow_row).
 *
 * Deliberately transcribed from that RTL -- its row decode, field modifiers,
 * checksum functions and build() byte layout -- and sharing NO code with
 * flow_template.c, so the unit test can assert
 *
 *     pwfpga_flow_row_emit(pwfpga_flow_row_build(cfg)) == legacy_gen_frame(cfg)
 *
 * for arbitrary flows. (The authoritative proof is the RTL-vs-RTL testbench
 * sim/flow_gen_equiv_tb; this is the fast host-side guard.) */
#ifndef PW_LEGACY_GEN_REF_H
#define PW_LEGACY_GEN_REF_H

#include <stdint.h>
#include <string.h>
#include "packetwyrm/csr.h"

static uint32_t lg_scramble(uint32_t x) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; return x; }
static uint32_t lg_mod32(unsigned mode, uint32_t base, uint32_t mask, uint64_t seq) {
    uint32_t rot = (mode == 2) ? lg_scramble((uint32_t)seq) : (uint32_t)seq;
    return (mode == 0) ? base : ((base & ~mask) | (rot & mask));
}
static uint16_t lg_mod16(unsigned mode, uint16_t base, uint16_t mask, uint64_t seq) {
    uint16_t rot = (mode == 2) ? (uint16_t)(lg_scramble((uint32_t)seq) >> 3) : (uint16_t)seq;
    return (mode == 0) ? base : (uint16_t)((base & ~mask) | (rot & mask));
}
static uint64_t lg_mod48(unsigned mode, uint64_t base, uint64_t mask, uint64_t seq) {
    uint64_t rnd = ((uint64_t)lg_scramble((uint32_t)(seq >> 32)) << 32) | lg_scramble((uint32_t)seq);
    uint64_t rot = ((mode == 2) ? rnd : seq) & 0xFFFFFFFFFFFFull;
    return (mode == 0) ? base : ((base & ~mask) | (rot & mask));
}
/* lanes[l] = address bits [32l+31 : 32l] */
static void lg_mod128(unsigned mode, const uint32_t base[4], const uint32_t mask[4],
                      uint64_t seq, uint32_t field_salt, uint32_t out[4]) {
    static const uint32_t lsalt[4] = { 0, 0x9E3779B1u, 0x85EBCA77u, 0xC2B2AE3Du };
    static const uint32_t loff[4]  = { 0, 0x10000000u, 0x20000000u, 0x30000000u };
    for (int l = 0; l < 4; l++) {
        uint32_t rot = (mode == 2) ? lg_scramble((uint32_t)seq ^ field_salt ^ lsalt[l])
                                   : ((uint32_t)seq + loff[l]);
        out[l] = (mode == 0) ? base[l] : ((base[l] & ~mask[l]) | (rot & mask[l]));
    }
}
static uint16_t lg_ip_csum16(uint16_t tot, uint32_t sip, uint32_t dip,
                             uint8_t dscp, uint8_t ttl, uint8_t proto) {
    uint32_t s = (0x4500u | (uint8_t)((dscp & 0x3F) << 2)) + tot + 0x4000u
               + (((uint32_t)ttl << 8) | proto)
               + (sip >> 16) + (sip & 0xFFFF) + (dip >> 16) + (dip & 0xFFFF);
    s = (s >> 16) + (s & 0xFFFF);
    s = (s >> 16) + (s & 0xFFFF);
    return (uint16_t)~s;
}
static void lg_addr_lanes(const uint8_t a[16], uint32_t l[4]) {
    for (int i = 0; i < 4; i++) {
        const uint8_t *p = &a[(3 - i) * 4];
        l[i] = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
    }
}
static uint64_t lg_mac(const uint8_t m[6]) {
    uint64_t v = 0;
    for (int i = 0; i < 6; i++) v = (v << 8) | m[i];
    return v;
}
static int lg_frame_bytes(const struct pwfpga_flow_config *c, int payload) {
    int tmpl = c->frame_template & 3, et = c->encap_type & 3;
    int is_v6 = (c->ip_version == 6), is_tcp = (c->l4_proto == 6);
    int l2 = 14 + ((c->vlan_enable & 1) ? 4 : 0);
    if (tmpl == 3) return l2 + payload;
    if (tmpl == 2) return l2 + (is_v6 ? 40 : 20) + payload;
    int inner = (is_v6 ? 40 : 20) + (is_tcp ? 20 : 8) + payload;
    int enc = (et == 2) ? 4 : (et == 3) ? 16 : 0;
    if (et == 0) return l2 + inner;
    return l2 + ((c->outer_ip_version == 6) ? 40 : 20) + enc + inner;
}

/* Emit the frame the legacy generator produced for (row c, seq, launch ts,
 * swept length eff_len). buf must hold 4096 bytes. Returns the frame length. */
static int legacy_gen_frame(const struct pwfpga_flow_config *c, uint64_t seq,
                            uint64_t ts, uint16_t eff_len, uint8_t *buf) {
    uint8_t fb[256];
    memset(fb, 0, sizeof fb);
    int tmpl = c->frame_template & 3, et = c->encap_type & 3;
    int is_v6 = (c->ip_version == 6), outer_v6 = (c->outer_ip_version == 6);
    int is_tcp = (c->l4_proto == 6);
    int l4hl = is_tcp ? 20 : 8;
    uint8_t l4proto = is_tcp ? 6 : 17;
    int vlan_en = c->vlan_enable & 1;

    /* stage A: swept length -> L4 payload (12-bit) */
    unsigned ovh   = (unsigned)lg_frame_bytes(c, 0) & 0xFFF;
    unsigned floor = (tmpl == 0) ? 32u : 0u;
    unsigned pay   = ((unsigned)eff_len > ovh + floor) ? (((unsigned)eff_len - ovh) & 0xFFF) : floor;

    /* stage B: modifiers + checksums */
    unsigned smode = c->src_ipv4_mod & 3, dmode = c->dst_ipv4_mod & 3;
    uint32_t sip = lg_mod32(smode, c->src_ipv4, c->src_ipv4_mask, seq);
    uint32_t dip = lg_mod32(dmode, c->dst_ipv4, c->dst_ipv4_mask, seq);
    uint64_t smac = lg_mod48(c->src_mac_mod & 3, lg_mac(c->src_mac), lg_mac(c->src_mac_mask), seq);
    uint64_t dmac = lg_mod48(c->dst_mac_mod & 3, lg_mac(c->dst_mac), lg_mac(c->dst_mac_mask), seq);
    uint16_t vlan = lg_mod16(c->vlan_mod & 3, c->vlan_id & 0x0FFF, c->vlan_mask, seq) & 0x0FFF;
    uint32_t sb[4], db[4], sm[4], dm[4], v6s[4], v6d[4];
    lg_addr_lanes(c->ipv6_src, sb); lg_addr_lanes(c->ipv6_dst, db);
    sm[0] = c->src_ipv4_mask; dm[0] = c->dst_ipv4_mask;
    for (int l = 1; l < 4; l++) {
        const uint8_t *s = &c->src_ipv6_mask_hi[(l - 1) * 4], *d = &c->dst_ipv6_mask_hi[(l - 1) * 4];
        sm[l] = s[0] | ((uint32_t)s[1] << 8) | ((uint32_t)s[2] << 16) | ((uint32_t)s[3] << 24);
        dm[l] = d[0] | ((uint32_t)d[1] << 8) | ((uint32_t)d[2] << 16) | ((uint32_t)d[3] << 24);
    }
    lg_mod128(smode, sb, sm, seq, 0x00000000u, v6s);
    lg_mod128(dmode, db, dm, seq, 0x5A5A5A5Au, v6d);
    uint16_t sp = lg_mod16(c->udp_src_mod & 3, c->udp_src_port, c->udp_src_mask, seq);
    uint16_t dp = lg_mod16(c->udp_dst_mod & 3, c->udp_dst_port, c->udp_dst_mask, seq);

    uint16_t ip_tot = (uint16_t)((tmpl == 2) ? (20 + pay) : (20 + l4hl + pay));
    uint16_t csum = lg_ip_csum16(ip_tot, sip, dip, c->dscp, c->ttl, l4proto);
    uint32_t psa = 0;
    if (is_v6) {
        for (int l = 0; l < 4; l++) psa += (v6s[l] >> 16) + (v6s[l] & 0xFFFF)
                                         + (v6d[l] >> 16) + (v6d[l] & 0xFFFF);
    } else {
        psa = (sip >> 16) + (sip & 0xFFFF) + (dip >> 16) + (dip & 0xFFFF);
    }
    uint16_t l4_len = (uint16_t)(l4hl + pay);
    uint16_t s16[4] = { (uint16_t)seq, (uint16_t)(seq >> 16), (uint16_t)(seq >> 32), (uint16_t)(seq >> 48) };
    uint32_t psb = l4_len + (is_tcp ? 6u : 17u) + sp + dp;
    if (is_tcp) psb += s16[1] + s16[0] + (0x5000u | c->tcp_flags) + 0xFFFFu;
    else        psb += l4_len;
    if (tmpl == 0)
        psb += 0xA502u + 0x7E57u + 1u + (c->global_flow_id >> 16) + (c->global_flow_id & 0xFFFF)
             + s16[3] + s16[2] + s16[1] + s16[0];
    uint32_t us = psa + psb;
    us = (us & 0xFFFF) + (us >> 16);
    us = (us & 0xFFFF) + (us >> 16);
    uint16_t ucsum = (uint16_t)~us;
    int enc_hdr = (et == 2) ? 4 : (et == 3) ? 16 : 0;
    uint8_t o_proto = (et == 1) ? (is_v6 ? 41 : 4) : (et == 2) ? 47 : (et == 3) ? 97 : 17;
    uint16_t outer_tot = (uint16_t)(20 + enc_hdr + (is_v6 ? 40 : 20) + l4hl + pay);
    uint16_t ocsum = lg_ip_csum16(outer_tot, c->outer_src_ipv4, c->outer_dst_ipv4,
                                  c->outer_dscp, c->outer_ttl, o_proto);

    /* build() */
    uint8_t tos = (uint8_t)((c->dscp & 0x3F) << 2);
    uint16_t inner_et = is_v6 ? 0x86DD : 0x0800;
    uint16_t et2 = c->l2_ethertype ? c->l2_ethertype : inner_et;
    int off = 0, built;
    #define B(v) (fb[off++] = (uint8_t)(v))
    for (int i = 5; i >= 0; i--) B(dmac >> (8 * i));
    for (int i = 5; i >= 0; i--) B(smac >> (8 * i));
    if (vlan_en) { B(0x81); B(0x00); B(vlan >> 8); B(vlan); }
    int tl = l4hl + (int)pay;
    int ip_pl = (tmpl == 2) ? (int)pay : tl;
    if (et != 0) {
        uint8_t o_tos = (uint8_t)((c->outer_dscp & 0x3F) << 2);
        int o_pl = enc_hdr + (is_v6 ? 40 : 20) + l4hl + (int)pay;
        if (outer_v6) {
            B(0x86); B(0xDD);
            B(0x60 | (o_tos >> 4)); B((o_tos & 0xF) << 4); B(0); B(0);
            B(o_pl >> 8); B(o_pl); B(o_proto); B(c->outer_ttl);
            for (int i = 0; i < 16; i++) B(c->outer_ipv6_src[i]);
            for (int i = 0; i < 16; i++) B(c->outer_ipv6_dst[i]);
        } else {
            int o_tot = 20 + o_pl;
            B(0x08); B(0x00);
            B(0x45); B(o_tos); B(o_tot >> 8); B(o_tot); B(0); B(0); B(0x40); B(0);
            B(c->outer_ttl); B(o_proto); B(ocsum >> 8); B(ocsum);
            B(c->outer_src_ipv4 >> 24); B(c->outer_src_ipv4 >> 16); B(c->outer_src_ipv4 >> 8); B(c->outer_src_ipv4);
            B(c->outer_dst_ipv4 >> 24); B(c->outer_dst_ipv4 >> 16); B(c->outer_dst_ipv4 >> 8); B(c->outer_dst_ipv4);
        }
        if (et == 2) { B(0); B(0); B(inner_et >> 8); B(inner_et); }
        else if (et == 3) {
            B(0x30); B(0x00);
            for (int i = 0; i < 6; i++) B(c->inner_dst_mac[i]);
            for (int i = 0; i < 6; i++) B(c->inner_src_mac[i]);
            B(inner_et >> 8); B(inner_et);
        }
    } else {
        uint16_t e = (tmpl == 3) ? et2 : inner_et;
        B(e >> 8); B(e);
    }
    if (tmpl == 3) { built = off; goto emit; }
    if (is_v6) {
        B(0x60 | (tos >> 4)); B((tos & 0xF) << 4); B(0); B(0);
        B(ip_pl >> 8); B(ip_pl); B(l4proto); B(c->ttl);
        for (int l = 3; l >= 0; l--) { B(v6s[l] >> 24); B(v6s[l] >> 16); B(v6s[l] >> 8); B(v6s[l]); }
        for (int l = 3; l >= 0; l--) { B(v6d[l] >> 24); B(v6d[l] >> 16); B(v6d[l] >> 8); B(v6d[l]); }
    } else {
        int total_len = 20 + ip_pl;
        B(0x45); B(tos); B(total_len >> 8); B(total_len); B(0); B(0); B(0x40); B(0);
        B(c->ttl); B(l4proto); B(csum >> 8); B(csum);
        B(sip >> 24); B(sip >> 16); B(sip >> 8); B(sip);
        B(dip >> 24); B(dip >> 16); B(dip >> 8); B(dip);
    }
    if (tmpl == 2) { built = off; goto emit; }
    B(sp >> 8); B(sp); B(dp >> 8); B(dp);
    if (is_tcp) {
        B(seq >> 24); B(seq >> 16); B(seq >> 8); B(seq);
        B(0); B(0); B(0); B(0);
        B(0x50); B(c->tcp_flags); B(0xFF); B(0xFF);
        B(ucsum >> 8); B(ucsum); B(0); B(0);
    } else {
        B(tl >> 8); B(tl);
        if (is_v6) { B(ucsum >> 8); B(ucsum); } else { B(0); B(0); }
    }
    if (tmpl == 0) {
        int t = off;
        B(0xA5); B(0x02); B(0x7E); B(0x57); B(0x00); B(0x01); B(0x00); B(0x00);
        B(c->global_flow_id >> 24); B(c->global_flow_id >> 16); B(c->global_flow_id >> 8); B(c->global_flow_id);
        for (int i = 7; i >= 0; i--) B(seq >> (8 * i));
        for (int i = 7; i >= 0; i--) B(ts >> (8 * i));
        off = t;                 /* off stays at the payload start */
        built = t + 32;
    } else {
        built = off;
    }
    #undef B
emit:;
    int frame_len = (off + (int)pay) & 0xFFF;
    for (int gb = 0; gb < frame_len; gb++)
        buf[gb] = (gb < built) ? fb[gb & 0xFF] : 0;
    return frame_len;
}

#endif
