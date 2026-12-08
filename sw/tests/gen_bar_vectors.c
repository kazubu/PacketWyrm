/* Vector generator for the C-side <-> RTL-side wire-format check.
 *
 * Opens a tmpfs file (the size of the window map) as a synthetic BAR0, runs the real
 * pw_bar_backend ops to program a set of known flows, then dumps
 *
 *   <out.hex>     the BAR image as a Verilog $readmemh-friendly hex file
 *                 (one 32-bit dword per line, dword 0 first), and
 *   <frames.hex>  the frames the host's model of the generator
 *                 (pwfpga_flow_row_emit) says those flows emit: for each
 *                 flow, VEC_FRAMES records of VEC_REC bytes, one byte per
 *                 line -- 2 bytes little-endian frame length, then the frame.
 *
 * The companion RTL TB in sim/wire_vectors_tb replays the image dwords
 * through pw_csr_full as AXI-Lite writes into the real flow table and the
 * real generator, and requires the generated frames to equal the model's
 * byte for byte.
 *
 * Usage:
 *   build/gen_bar_vectors <out.hex> [<frames.hex>]
 *
 * Together the two files are the contract between the host side (csr.h,
 * flow_template.c, the BAR backend) and the RTL side (pw_flow_table_bram,
 * pw_flow_gen_multi). If either side drifts -- row word layout, patch
 * source numbering, checksum arithmetic, window base -- the frames differ. */

#include <fcntl.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "packetwyrm/packetwyrm.h"
#include "packetwyrm/flow_template.h"

#define BAR_SIZE ((uint32_t)PWFPGA_WIN_END)

/* Must match sim/wire_vectors_tb/tb_wire_vectors.sv. */
#define VEC_FLOWS  5
#define VEC_FRAMES 6
#define VEC_REC    512
#define VEC_TS     0x0123456789ABCDEFull   /* the TB holds timestamp_i at this */

static void mac(uint8_t *m, uint8_t last) {
    m[0] = 0x02; m[1] = 0xa5; m[2] = 0x02; m[3] = 0x00; m[4] = 0x00; m[5] = last;
}
static void common(struct pwfpga_flow_config *fc, unsigned idx) {
    memset(fc, 0, sizeof *fc);
    fc->enable = 1; fc->tx_enable = 1;
    fc->egress_local_port = (uint8_t)idx;       /* one flow per generator in the TB */
    fc->local_flow_id  = idx;
    fc->global_flow_id = 42 + idx;
    mac(fc->dst_mac, 0x02); mac(fc->src_mac, 0x01);
    fc->ip_version = 4;
    fc->src_ipv4 = 0xC0000201u; fc->dst_ipv4 = 0xC0000202u;
    fc->ttl = 64; fc->dscp = 46;
    fc->udp_src_port = 49152; fc->udp_dst_port = (uint16_t)(50001 + idx);
    fc->l4_proto = 17;
    fc->tokens_per_tick_fp = 4u * PWFPGA_TOKENS_ONE;   /* 4 bytes/cycle; checked by the TB (flow 0) */
    fc->burst_bytes = 256;
    fc->frame_len_min = fc->frame_len_max = 128; fc->frame_len_step = 1;
}
static void v6(uint8_t *a, uint8_t last) {
    static const uint8_t pfx[16] = { 0x20, 0x01, 0x0d, 0xb8, 0x12, 0x34, 0x56, 0x78,
                                     0x9a, 0xbc, 0xde, 0xf0, 0x11, 0x22, 0x33, 0x00 };
    memcpy(a, pfx, 16); a[15] = last;
}

/* The flows: between them every template, both L3 families, both L4s, VLAN,
 * every encapsulation, both outer families and all three modifier modes. */
static void make_flow(struct pwfpga_flow_config *fc, unsigned idx) {
    common(fc, idx);
    switch (idx) {
    case 0:   /* v4 UDP + VLAN, TEST; random src host bits, incrementing dst port,
               * random VLAN id bits; swept length */
        fc->vlan_enable = 1; fc->vlan_id = 100; fc->pcp = 5;
        fc->src_ipv4_mod = 2; fc->src_ipv4_mask = 0x000003FFu;
        fc->udp_dst_mod  = 1; fc->udp_dst_mask  = 0x00FF;
        fc->vlan_mod     = 2; fc->vlan_mask     = 0x000F;
        fc->frame_len_min = 90; fc->frame_len_max = 150; fc->frame_len_step = 17;
        break;
    case 1:   /* v6 TCP, TEST; full-128 random dst, incrementing src (upper lanes),
               * random src MAC, incrementing dst MAC */
        fc->ip_version = 6; v6(fc->ipv6_src, 1); v6(fc->ipv6_dst, 2);
        fc->l4_proto = 6; fc->tcp_flags = 0x12;
        fc->src_ipv4_mod = 1; fc->src_ipv4_mask = 0x0000FFFFu;
        fc->dst_ipv4_mod = 2; fc->dst_ipv4_mask = 0xFFFFFFFFu;
        for (int i = 0; i < 12; i++) {
            fc->src_ipv6_mask_hi[i] = (uint8_t)(0xA0 + i);
            fc->dst_ipv6_mask_hi[i] = (uint8_t)(0xB0 + i);
        }
        fc->src_mac_mod = 2; memset(fc->src_mac_mask, 0xFF, 6);
        fc->dst_mac_mod = 1; fc->dst_mac_mask[4] = 0x0F; fc->dst_mac_mask[5] = 0xFF;
        fc->frame_len_min = fc->frame_len_max = 200;
        break;
    case 2:   /* EtherIP: v6 UDP inner in a v4 outer (outer header checksum),
               * random src port, swept length */
        fc->ip_version = 6; v6(fc->ipv6_src, 3); v6(fc->ipv6_dst, 4);
        fc->encap_type = PWFPGA_ENCAP_ETHERIP; fc->outer_ip_version = 4;
        fc->outer_src_ipv4 = 0x0A000001u; fc->outer_dst_ipv4 = 0x0A000002u;
        fc->outer_ttl = 32; fc->outer_dscp = 8;
        mac(fc->inner_dst_mac, 0xB2); mac(fc->inner_src_mac, 0xB1);
        fc->udp_src_mod = 2; fc->udp_src_mask = 0xFFFF;
        fc->frame_len_min = 180; fc->frame_len_max = 260; fc->frame_len_step = 40;
        break;
    case 3:   /* GRE: v4 TCP inner in a v6 outer, L4RAW (no test header);
               * incrementing inner dst address */
        fc->frame_template = PWFPGA_FRAME_TEMPLATE_L4RAW;
        fc->l4_proto = 6; fc->tcp_flags = 0x02;
        fc->encap_type = PWFPGA_ENCAP_GRE; fc->outer_ip_version = 6;
        v6(fc->outer_ipv6_src, 5); v6(fc->outer_ipv6_dst, 6);
        fc->outer_ttl = 17; fc->outer_dscp = 10;
        fc->dst_ipv4_mod = 1; fc->dst_ipv4_mask = 0x00FFFFFFu;
        fc->frame_len_min = fc->frame_len_max = 160;
        break;
    default:  /* L3RAW v4 with VLAN, random both addresses; (the L2RAW ethertype
               * override is set but must be ignored outside L2RAW) */
        fc->frame_template = PWFPGA_FRAME_TEMPLATE_L3RAW;
        fc->vlan_enable = 1; fc->vlan_id = 7;
        fc->l2_ethertype = 0x88B5;
        fc->src_ipv4_mod = 2; fc->src_ipv4_mask = 0x0000FF00u;
        fc->dst_ipv4_mod = 2; fc->dst_ipv4_mask = 0xFFFF0000u;
        fc->frame_len_min = 64; fc->frame_len_max = 72; fc->frame_len_step = 1;
        break;
    }
}

int main(int argc, char **argv) {
    if (argc != 2 && argc != 3) {
        fprintf(stderr, "usage: %s <out.hex> [<frames.hex>]\n", argv[0]);
        return 2;
    }
    const char *out_path = argv[1];
    const char *frames_path = (argc == 3) ? argv[2] : NULL;

    char tmp_path[] = "/tmp/pw_vec_XXXXXX";
    int fd = mkstemp(tmp_path);
    if (fd < 0) { perror("mkstemp"); return 1; }
    if (ftruncate(fd, BAR_SIZE) < 0) { perror("ftruncate"); close(fd); return 1; }
    close(fd);

    struct pw_card_backend b;
    pw_status r = pw_bar_backend_open_path(tmp_path, &b);
    if (r != PW_OK) {
        fprintf(stderr, "bar_backend_open_path: %s\n", pw_strerror(r));
        unlink(tmp_path);
        return 1;
    }

    /* (The legacy classifier table is retired; this golden image exercises
     * the flow window only. The field/hash classifier programming is
     * register-based and covered by tb_field_classifier / tb_hash_classifier
     * + tb_csr_full.) */
    struct pwfpga_flow_config fcs[VEC_FLOWS];
    for (unsigned i = 0; i < VEC_FLOWS; i++) {
        make_flow(&fcs[i], i);
        if ((r = b.ops->flow_write(b.ctx, i, &fcs[i])) != PW_OK) {
            fprintf(stderr, "flow_write(%u): %s\n", i, pw_strerror(r));
            goto fail;
        }
    }
    if ((r = b.ops->flow_commit(b.ctx)) != PW_OK) {
        fprintf(stderr, "flow_commit: %s\n", pw_strerror(r));
        goto fail;
    }

    /* Re-mmap to grab the post-write image. The BAR backend uses
     * MAP_SHARED so the kernel has already pushed the writes to
     * the underlying tmpfs file. */
    int rfd = open(tmp_path, O_RDONLY);
    if (rfd < 0) { perror("open"); goto fail; }
    uint8_t *img = mmap(NULL, BAR_SIZE, PROT_READ, MAP_SHARED, rfd, 0);
    close(rfd);
    if (img == MAP_FAILED) { perror("mmap"); goto fail; }

    FILE *fp = fopen(out_path, "w");
    if (!fp) { perror("fopen"); munmap(img, BAR_SIZE); goto fail; }
    fprintf(fp, "// PacketWyrm BAR image, %u dwords (= %u bytes).\n",
            BAR_SIZE / 4, BAR_SIZE);
    fprintf(fp, "// Generated by gen_bar_vectors. DO NOT EDIT.\n");
    for (size_t i = 0; i < BAR_SIZE; i += 4) {
        uint32_t v;
        memcpy(&v, img + i, 4);
        fprintf(fp, "%08x\n", v);
    }
    fclose(fp);
    munmap(img, BAR_SIZE);

    /* Expected frames, from the host's model of the generator. The sequence
     * number counts from 0; the length sweeps min -> max by step, wrapping. */
    if (frames_path) {
        FILE *ff = fopen(frames_path, "w");
        if (!ff) { perror("fopen frames"); goto fail; }
        fprintf(ff, "// %u flows x %u frames x %u-byte records (len LE16, frame).\n",
                (unsigned)VEC_FLOWS, (unsigned)VEC_FRAMES, (unsigned)VEC_REC);
        fprintf(ff, "// Generated by gen_bar_vectors. DO NOT EDIT.\n");
        for (unsigned i = 0; i < VEC_FLOWS; i++) {
            struct pwfpga_flow_row row;
            if (pwfpga_flow_row_build(&fcs[i], &row) != PW_OK) { fclose(ff); goto fail; }
            unsigned len = fcs[i].frame_len_min;
            for (unsigned n = 0; n < VEC_FRAMES; n++) {
                uint8_t rec[VEC_REC];
                memset(rec, 0, sizeof rec);
                int fl = pwfpga_flow_row_emit(&row, n, VEC_TS, (uint16_t)len,
                                              rec + 2, sizeof rec - 2, NULL);
                if (fl < 0) { fprintf(stderr, "frame too long for the record\n"); fclose(ff); goto fail; }
                rec[0] = (uint8_t)fl; rec[1] = (uint8_t)(fl >> 8);
                for (unsigned k = 0; k < VEC_REC; k++) fprintf(ff, "%02x\n", rec[k]);
                len += fcs[i].frame_len_step;
                if (len > fcs[i].frame_len_max) len = fcs[i].frame_len_min;
            }
        }
        fclose(ff);
        printf("wrote %s (%u frames)\n", frames_path, (unsigned)(VEC_FLOWS * VEC_FRAMES));
    }

    pw_card_backend_close(&b);
    unlink(tmp_path);
    printf("wrote %s (%u dwords)\n", out_path, BAR_SIZE / 4);
    return 0;

fail:
    pw_card_backend_close(&b);
    unlink(tmp_path);
    return 1;
}
