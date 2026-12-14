/* Fake card backend: pure-software model used by unit tests and as a
 * stand-in when no real hardware is attached. Mimics the documented
 * CSR semantics closely enough that flow compilation and stats
 * aggregation can be exercised end to end on a laptop. */

#include "packetwyrm/backend.h"
#include "packetwyrm/flow_template.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define FAKE_NUM_FLOWS      256
#define FAKE_NUM_CLASSIFIER 256
#define FAKE_NUM_HIST_BINS  64
#define FAKE_SLOW_PATH_DEPTH 64
#define FAKE_SLOW_FRAME_MAX  2048

struct fake_slow_entry {
    uint8_t  data[FAKE_SLOW_FRAME_MAX];
    size_t   len;
    uint32_t logical_if_id;
    uint8_t  egress_local_port;   /* TX only */
};

struct fake_slow_fifo {
    struct fake_slow_entry q[FAKE_SLOW_PATH_DEPTH];
    size_t                 head;   /* push */
    size_t                 tail;   /* pop  */
    size_t                 count;
    /* The slow-path FIFO is the one bit of fake-backend state that two threads
     * can genuinely touch at once (the card worker's slow_path_rx/tx and a test
     * helper), so it is mutex-guarded -- honoring backend.h's concurrency
     * contract. The flow/stats/global state is touched only by the main-thread
     * control ops, disjoint from the worker's FIFO ops (same as the BAR
     * backend), so it needs no lock. */
    pthread_mutex_t        lock;
};

struct fake_ctx {
    char     pci[PW_PCI_BDF_MAX];
    uint32_t global_ctl;
    uint32_t global_status;

    uint64_t timestamp;

    struct pw_port_stats port[PW_PORTS_PER_CARD];

    struct pwfpga_flow_config       flow[FAKE_NUM_FLOWS];
    struct pwfpga_flow_config       flow_staged[FAKE_NUM_FLOWS];
    struct pwfpga_classifier_entry  cls[FAKE_NUM_CLASSIFIER];
    struct pwfpga_classifier_entry  cls_staged[FAKE_NUM_CLASSIFIER];

    struct pw_flow_stats            flow_stats[FAKE_NUM_FLOWS];
    struct pw_flow_stats            flow_stats_snapshot[FAKE_NUM_FLOWS];

    struct fake_slow_fifo punt_rx;   /* FPGA -> host */
    struct fake_slow_fifo tx_inject; /* host -> FPGA */

    struct pw_fake_wr_counts wr;     /* per-window CSR write counts (test hook) */
    /* RX per port: the ports each checker slot's classifier entries name, and
     * the ports the next snapshot merges (0 = all). The traffic model splits a
     * flow's RX evenly over its ports, the remainder to the lowest. */
    uint8_t  rx_ports[FAKE_NUM_FLOWS];
    uint8_t  stats_ports;
    int      fail_armed;             /* test hook: next flow_commit fails once */
    int      flag_was_present;       /* test hook: prior PW_FAKE_FAIL_FLAG state */
};

static int slow_push(struct fake_slow_fifo *f, const void *data, size_t len,
                     uint32_t lif, uint8_t egress) {
    pthread_mutex_lock(&f->lock);
    int rc = -1;
    if (f->count < FAKE_SLOW_PATH_DEPTH && len <= FAKE_SLOW_FRAME_MAX) {
        struct fake_slow_entry *e = &f->q[f->head];
        memcpy(e->data, data, len);
        e->len               = len;
        e->logical_if_id     = lif;
        e->egress_local_port = egress;
        f->head = (f->head + 1) % FAKE_SLOW_PATH_DEPTH;
        f->count++;
        rc = 0;
    }
    pthread_mutex_unlock(&f->lock);
    return rc;
}

static int slow_pop(struct fake_slow_fifo *f, void *buf, size_t buflen,
                    uint32_t *out_lif, uint8_t *out_egress) {
    pthread_mutex_lock(&f->lock);
    int rc = 0;
    if (f->count > 0) {
        struct fake_slow_entry *e = &f->q[f->tail];
        size_t copy = e->len < buflen ? e->len : buflen;
        memcpy(buf, e->data, copy);
        if (out_lif)    *out_lif    = e->logical_if_id;
        if (out_egress) *out_egress = e->egress_local_port;
        f->tail = (f->tail + 1) % FAKE_SLOW_PATH_DEPTH;
        f->count--;
        rc = (int)copy;
    }
    pthread_mutex_unlock(&f->lock);
    return rc;
}

static pw_status fake_read32(void *vctx, uint32_t off, uint32_t *out) {
    struct fake_ctx *c = vctx;
    if (!out) return PW_E_INVAL;
    switch (off) {
    case PWFPGA_REG_DEVICE_ID:      *out = 0xA502BEEF; return PW_OK;
    case PWFPGA_REG_VERSION:        *out = 0x00010000; return PW_OK;
    case PWFPGA_REG_BUILD_ID:       *out = 0xFACE0000; return PW_OK;
    case PWFPGA_REG_GIT_HASH:       *out = 0xDEADBEEF; return PW_OK;
    case PWFPGA_REG_CAPABILITIES:   *out = PWFPGA_CAP_HAS_HISTOGRAM | PWFPGA_CAP_FLOW_TEMPLATE | PWFPGA_CAP_HASH_GEOM | PWFPGA_CAP_WIDE_MAP | PWFPGA_CAP_RATE_Q24 | PWFPGA_CAP_HASH_EMASK | PWFPGA_CAP_RX_PER_PORT; return PW_OK;
    case PWFPGA_REG_HASH_GEOM:      *out = PWFPGA_HASH_GEOM_EXPECTED; return PW_OK;
    case PWFPGA_REG_NUM_LOCAL_PORTS:    *out = PW_PORTS_PER_CARD; return PW_OK;
    case PWFPGA_REG_NUM_LOCAL_FLOWS:    *out = FAKE_NUM_FLOWS; return PW_OK;
    case PWFPGA_REG_NUM_LOGICAL_IFS:    *out = 256; return PW_OK;
    case PWFPGA_REG_NUM_CLASSIFIER:     *out = FAKE_NUM_CLASSIFIER; return PW_OK;
    case PWFPGA_REG_NUM_HIST_BINS:      *out = FAKE_NUM_HIST_BINS; return PW_OK;
    case PWFPGA_REG_GLOBAL_CONTROL:     *out = c->global_ctl; return PW_OK;
    case PWFPGA_REG_GLOBAL_STATUS:      *out = c->global_status; return PW_OK;
    case PWFPGA_REG_TIMESTAMP_LOW:      *out = (uint32_t)c->timestamp; return PW_OK;
    case PWFPGA_REG_TIMESTAMP_HIGH:     *out = (uint32_t)(c->timestamp >> 32); return PW_OK;
    }
    *out = 0;
    return PW_OK;
}

static pw_status fake_write32(void *vctx, uint32_t off, uint32_t v) {
    struct fake_ctx *c = vctx;
    /* Test hook: a DP_RESET write arms the NEXT flow_commit to fail once.
     * program_backends() writes DP_RESET before (re)programming a card (the
     * config.load quiesce does not), so this targets the staging/rollback
     * commits. Two modes:
     *   PW_FAKE_FAIL_FLAG         -- RISING EDGE only: arms on the first DP_RESET
     *                                after the flag appears, so config.load's
     *                                staging fails but the rollback re-program
     *                                SUCCEEDS (tests the "rolled back, still
     *                                running" path).
     *   PW_FAKE_FAIL_FLAG_STICKY  -- arms on EVERY DP_RESET while present, so both
     *                                the staging AND the rollback fail (tests the
     *                                "device may be out of sync" path). */
    if (off == PWFPGA_REG_DP_RESET) {
        const char *ff = getenv("PW_FAKE_FAIL_FLAG");
        const char *fs = getenv("PW_FAKE_FAIL_FLAG_STICKY");
        int oneshot = (ff && *ff && access(ff, F_OK) == 0);
        int sticky  = (fs && *fs && access(fs, F_OK) == 0);
        if (sticky)                              c->fail_armed = 1;
        else if (oneshot && !c->flag_was_present) c->fail_armed = 1;
        c->flag_was_present = oneshot;
    }
    switch (off) {
    case PWFPGA_REG_GLOBAL_CONTROL:
        c->global_ctl = v;
        if (v & PWFPGA_GCTL_ENABLE) c->global_status |= PWFPGA_GSTAT_READY;
        if (v & PWFPGA_GCTL_ARM)    c->global_status |= PWFPGA_GSTAT_ARMED;
        if (v & PWFPGA_GCTL_RESET_COUNTERS) {
            memset(c->port, 0, sizeof(c->port));
            memset(c->flow_stats, 0, sizeof(c->flow_stats));
        }
        return PW_OK;
    case PWFPGA_REG_STATS_PORTS:
        c->stats_ports = (uint8_t)(v & ((1u << PW_PORTS_PER_CARD) - 1u));
        if (c->stats_ports == (1u << PW_PORTS_PER_CARD) - 1u) c->stats_ports = 0;
        return PW_OK;
    case PWFPGA_REG_ERROR_STATUS:
    case PWFPGA_REG_IRQ_STATUS:
        /* W1C; nothing sticky in fake model */
        return PW_OK;
    case PWFPGA_REG_STATS_CLEAR:
        /* Soft stats clear (test.arm / test.start / stats.clear): zero the
         * modeled flow + port counters, like the RTL clears the RX checker /
         * MAC counters. Lets the explicit-start tests re-baseline. */
        memset(c->port, 0, sizeof(c->port));
        memset(c->flow_stats, 0, sizeof(c->flow_stats));
        memset(c->flow_stats_snapshot, 0, sizeof(c->flow_stats_snapshot));
        return PW_OK;
    }
    /* Record writes to the classification windows so daemon-programming tests
     * can assert each table was actually programmed (otherwise the fake just
     * swallows them and a forgotten/misaddressed window goes unnoticed). */
    /* Which ports a slot is received on: from the flow-id map / hash entry words
     * (programming invalidates map entry 0 first -- forget everything then). */
    {
        bool is_map  = off >= PWFPGA_WIN_FLOWID_MAP && off < PWFPGA_WIN_FLOWID_MAP + 0x400u;
        bool is_hctl = off >= PWFPGA_WIN_FC_HASH && off < PWFPGA_WIN_END &&
                       ((off - PWFPGA_WIN_FC_HASH) & 0x3Fu) == 0x2Cu;
        if (off == PWFPGA_WIN_FLOWID_MAP && v == 0) memset(c->rx_ports, 0, sizeof(c->rx_ports));
        if ((is_map || is_hctl) && (v & (1u << 31))) {
            uint32_t lfid = v & 0xFFFFu;
            uint8_t  pm   = (uint8_t)((v >> 24) & 0xFu);
            if (pm == 0) pm = (uint8_t)((1u << PW_PORTS_PER_CARD) - 1u);
            if (lfid < FAKE_NUM_FLOWS) c->rx_ports[lfid] |= pm;
        }
    }
    if      (off >= PWFPGA_WIN_FLOWID_MAP && off < PWFPGA_WIN_FLOWID_MAP + 0x400u) c->wr.flowid_map++;
    else if (off >= PWFPGA_WIN_FC_CMP     && off < PWFPGA_WIN_FC_UDF)              c->wr.fc_cmp++;
    else if (off >= PWFPGA_WIN_FC_UDF     && off < PWFPGA_WIN_FC_RULE)             c->wr.fc_udf++;
    else if (off >= PWFPGA_WIN_FC_RULE    && off < PWFPGA_WIN_FC_RULE + PWFPGA_NUM_RULE * 16u) c->wr.fc_rule++;
    else if ((off >= PWFPGA_WIN_HASH_MASK && off <= PWFPGA_REG_HASH_SEED) ||
             (off >= PWFPGA_WIN_HASH_PORT && off < PWFPGA_WIN_HASH_PORT + PWFPGA_RX_PORTS_MAX * 64u) ||
             (off >= PWFPGA_WIN_FC_HASH   && off < PWFPGA_WIN_END))                c->wr.hash++;
    return PW_OK;
}

void pw_fake_backend_wr_counts(void *ctx, struct pw_fake_wr_counts *out) {
    struct fake_ctx *c = ctx;
    if (c && out) *out = c->wr;
}

static pw_status fake_card_info(void *vctx, struct pw_card_info *out) {
    (void)vctx;
    if (!out) return PW_E_INVAL;
    out->device_id = 0xA502BEEF;
    out->version   = 0x00010000;
    out->build_id  = 0xFACE0000;
    out->git_hash  = 0xDEADBEEF;
    out->capabilities = PWFPGA_CAP_HAS_HISTOGRAM | PWFPGA_CAP_FLOW_TEMPLATE | PWFPGA_CAP_HASH_GEOM | PWFPGA_CAP_WIDE_MAP | PWFPGA_CAP_RATE_Q24 | PWFPGA_CAP_HASH_EMASK | PWFPGA_CAP_RX_PER_PORT;
    out->num_local_ports = PW_PORTS_PER_CARD;
    out->num_local_flows = FAKE_NUM_FLOWS;
    out->num_logical_interfaces = 256;
    out->num_classifier_entries = FAKE_NUM_CLASSIFIER;
    return PW_OK;
}


static pw_status fake_flow_write(void *vctx, uint32_t row,
                                 const struct pwfpga_flow_config *f) {
    struct fake_ctx *c = vctx;
    if (!f) return PW_E_INVAL;                 /* match bar_flow_write's contract */
    if (row >= FAKE_NUM_FLOWS) return PW_E_OUT_OF_RANGE;
    /* Same acceptance as the real card: the spec must compile to a wire row. */
    struct pwfpga_flow_row wire;
    pw_status r = pwfpga_flow_row_build(f, &wire);
    if (r != PW_OK) return r;
    c->flow_staged[row] = *f;
    return PW_OK;
}

static pw_status fake_flow_commit(void *vctx) {
    struct fake_ctx *c = vctx;
    /* Test hook (see fake_write32): a commit armed by a DP_RESET-while-flag
     * fails once. This targets the config.load STAGING commit specifically --
     * the quiesce that precedes it does no DP_RESET, so its commits still
     * succeed, which is exactly what makes the rollback regression observable. */
    if (c->fail_armed) { c->fail_armed = 0; return PW_E_IO; }
    memcpy(c->flow, c->flow_staged, sizeof(c->flow));
    return PW_OK;
}

/* Coarse traffic model so the explicit-start behavior is testable without
 * hardware: each snapshot advances every COMMITTED flow row whose generator
 * gate is on (enable && tx_enable -- the same condition pw_flow_window.sv
 * gates on) by a fixed frame count, mirroring RX when the row also checks
 * (same-card loopback). A loaded-but-not-started row (gate off) stays at 0,
 * so tests can assert "config.load does not transmit" and "start -> counters
 * grow, stop -> counters freeze". Per-snapshot (not wall-clock): deterministic
 * for CI. */
#define FAKE_FRAMES_PER_SNAPSHOT 1000ull

static pw_status fake_stats_snapshot(void *vctx) {
    struct fake_ctx *c = vctx;
    /* A snapshot of some of the ports: no time passes, and each slot shows the
     * selected ports' share of its RX. */
    if (c->stats_ports) {
        memcpy(c->flow_stats_snapshot, c->flow_stats, sizeof(c->flow_stats));
        for (size_t i = 0; i < FAKE_NUM_FLOWS; i++) {
            struct pw_flow_stats *s = &c->flow_stats_snapshot[i];
            uint8_t fm = c->rx_ports[i] ? c->rx_ports[i] : (uint8_t)((1u << PW_PORTS_PER_CARD) - 1u);
            unsigned n = 0, lowest = 0; bool have_low = false;
            uint64_t frames = 0, bytes = 0;
            for (unsigned p = 0; p < PW_PORTS_PER_CARD; p++)
                if (fm & (1u << p)) { if (!have_low) { lowest = p; have_low = true; } n++; }
            for (unsigned p = 0; p < PW_PORTS_PER_CARD && n; p++) {
                if (!(fm & c->stats_ports & (1u << p))) continue;
                frames += s->rx_frames / n + (p == lowest ? s->rx_frames % n : 0);
                bytes  += s->rx_bytes  / n + (p == lowest ? s->rx_bytes  % n : 0);
            }
            s->rx_frames = frames; s->rx_bytes = bytes;
            s->last_sequence = frames;
        }
        return PW_OK;
    }
    for (size_t i = 0; i < FAKE_NUM_FLOWS; i++) {
        const struct pwfpga_flow_config *f = &c->flow[i];
        if (!f->enable || !f->tx_enable) continue;
        uint64_t flen = f->frame_len_min ? f->frame_len_min : 64u;
        c->flow_stats[i].tx_frames += FAKE_FRAMES_PER_SNAPSHOT;
        c->flow_stats[i].tx_bytes  += FAKE_FRAMES_PER_SNAPSHOT * flen;
        if (f->rx_check_enable) {   /* same-card loopback: RX mirrors TX */
            c->flow_stats[i].rx_frames += FAKE_FRAMES_PER_SNAPSHOT;
            c->flow_stats[i].rx_bytes  += FAKE_FRAMES_PER_SNAPSHOT * flen;
            c->flow_stats[i].last_sequence = c->flow_stats[i].rx_frames;
        }
    }
    /* free-running 156.25 MHz timestamp: pretend 100 ms passed per snapshot */
    c->timestamp += PWFPGA_DATA_PLANE_CLOCK_HZ / 10u;
    memcpy(c->flow_stats_snapshot, c->flow_stats, sizeof(c->flow_stats));
    return PW_OK;
}

static pw_status fake_port_stats_read(void *vctx, uint8_t local_port,
                                      struct pw_port_stats *out) {
    struct fake_ctx *c = vctx;
    if (!out || local_port >= PW_PORTS_PER_CARD) return PW_E_INVAL;
    *out = c->port[local_port];
    return PW_OK;
}

static pw_status fake_flow_stats_read(void *vctx, uint32_t lfid,
                                      struct pw_flow_stats *out) {
    struct fake_ctx *c = vctx;
    if (!out || lfid >= FAKE_NUM_FLOWS) return PW_E_INVAL;
    *out = c->flow_stats_snapshot[lfid];
    return PW_OK;
}

static pw_status fake_flow_hist_read(void *vctx, uint32_t lfid,
                                     uint64_t *buckets, size_t n_buckets,
                                     size_t *n_buckets_out) {
    (void)vctx; (void)lfid;
    /* Fake backend has no histogram data; return zeroed buckets so
     * callers see a stable, well-formed response. */
    if (!buckets || !n_buckets_out) return PW_E_INVAL;
    size_t n = n_buckets < FAKE_NUM_HIST_BINS ? n_buckets : FAKE_NUM_HIST_BINS;
    for (size_t i = 0; i < n; i++) buckets[i] = 0;
    *n_buckets_out = n;
    return PW_OK;
}

static int fake_slow_path_rx(void *vctx, void *buf, size_t buflen,
                             uint32_t *out_lif, uint64_t *out_rx_ts) {
    struct fake_ctx *c = vctx;
    if (out_rx_ts) *out_rx_ts = 0;                    /* fake backend: no wire clock */
    return slow_pop(&c->punt_rx, buf, buflen, out_lif, NULL);
}

static pw_status fake_slow_path_tx(void *vctx, const void *frame, size_t len,
                                   uint32_t logical_if_id,
                                   uint8_t  egress_local_port) {
    struct fake_ctx *c = vctx;
    if (!frame && len) return PW_E_INVAL;      /* don't memcpy from NULL in slow_push */
    if (slow_push(&c->tx_inject, frame, len, logical_if_id, egress_local_port) < 0)
        return PW_E_NO_RESOURCES;
    return PW_OK;
}

static void fake_close(void *vctx) {
    struct fake_ctx *c = vctx;
    if (c) {
        pthread_mutex_destroy(&c->punt_rx.lock);
        pthread_mutex_destroy(&c->tx_inject.lock);
        free(c);
    }
}

static const struct pw_card_backend_ops fake_ops = {
    .read32              = fake_read32,
    .write32             = fake_write32,
    .card_info           = fake_card_info,
    .flow_write          = fake_flow_write,
    .flow_commit         = fake_flow_commit,
    .stats_snapshot      = fake_stats_snapshot,
    .port_stats_read     = fake_port_stats_read,
    .flow_stats_read     = fake_flow_stats_read,
    .flow_hist_read      = fake_flow_hist_read,
    .slow_path_rx        = fake_slow_path_rx,
    .slow_path_tx        = fake_slow_path_tx,
    .close               = fake_close,
};

pw_status pw_fake_backend_inject_punt(struct pw_card_backend *b,
                                      uint32_t logical_if_id,
                                      const void *frame, size_t len) {
    if (!b || !b->ctx || !frame) return PW_E_INVAL;
    if (b->ops != &fake_ops) return PW_E_BACKEND;
    struct fake_ctx *c = b->ctx;
    if (slow_push(&c->punt_rx, frame, len, logical_if_id, 0) < 0)
        return PW_E_NO_RESOURCES;
    return PW_OK;
}

int pw_fake_backend_drain_tx(struct pw_card_backend *b,
                             void *buf, size_t buflen,
                             uint32_t *out_lif_id,
                             uint8_t  *out_egress_local_port) {
    if (!b || !b->ctx || !buf) return PW_E_INVAL;
    if (b->ops != &fake_ops) return PW_E_BACKEND;
    struct fake_ctx *c = b->ctx;
    return slow_pop(&c->tx_inject, buf, buflen,
                    out_lif_id, out_egress_local_port);
}

pw_status pw_fake_backend_open(const char *pci_bdf, struct pw_card_backend *out) {
    if (!out) return PW_E_INVAL;
    struct fake_ctx *c = calloc(1, sizeof(*c));
    if (!c) return PW_E_NO_RESOURCES;
    pthread_mutex_init(&c->punt_rx.lock, NULL);
    pthread_mutex_init(&c->tx_inject.lock, NULL);
    if (pci_bdf) snprintf(c->pci, sizeof(c->pci), "%s", pci_bdf);
    out->ops = &fake_ops;
    out->ctx = c;
    if (pci_bdf) snprintf(out->pci_bdf, sizeof(out->pci_bdf), "%s", pci_bdf);
    out->card_id = 0;
    return PW_OK;
}
