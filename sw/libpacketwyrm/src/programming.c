/* Per-card CSR table programming: write a compiled pw_card_program's flow rows,
 * flow-id map, field+UDF classifier (comparators / UDFs / rules) and hash exact
 * table into a backend via its write ops. Shared by the daemon (program_backends)
 * and the unit tests, so the programming sequence has one source of truth and is
 * CI-coverable against the fake backend's per-window write recording.
 *
 * The resulting table state is FULLY DETERMINED by the program: every slot up to
 * capacity is written, the configured entries enabled and all others invalidated
 * (flow rows disabled, rules enable=0, hash buckets + flow-id-map entries
 * valid=0). Without this, a reload that shrinks the config would leave the old
 * (now-deleted) flows / rules / hash / map entries live, since the RTL commit
 * just copies shadow->live without invalidating un-written rows.
 *
 * Returns the worst *hard* status seen. A backend that lacks a window returns
 * PW_E_NOT_IMPLEMENTED, treated as a soft (non-fatal) legacy case; a real fault
 * (BAR write error, card drop) is returned so the caller can report the FPGA is
 * out of sync. Does NOT touch the data-plane soft reset -- that quiesce is the
 * daemon's orchestration policy, applied around this call. */

#include "packetwyrm/flow_compiler.h"
#include "packetwyrm/backend.h"
#include "packetwyrm/csr.h"

#include <stdarg.h>
#include <stdio.h>

/* The hash window holds PWFPGA_HASH_WINDOW_SLOTS entries, and
 * the bucket/way split must agree with PWFPGA_HASH_LOG2_DEPTH. */
_Static_assert(PWFPGA_HASH_SLOTS <= PWFPGA_HASH_WINDOW_SLOTS,
               "hash buckets x ways exceed the hash CSR window");
_Static_assert((1u << PWFPGA_HASH_LOG2_DEPTH) == PWFPGA_HASH_DEPTH,
               "PWFPGA_HASH_LOG2_DEPTH != log2(PWFPGA_HASH_DEPTH)");
_Static_assert((PWFPGA_HASH_WAYS & (PWFPGA_HASH_WAYS - 1u)) == 0u && PWFPGA_HASH_WAYS >= 1u,
               "PWFPGA_HASH_WAYS must be a power of two");

/* Local diag setter (config.c's diag_set is file-static). Fills the concrete
 * numbers behind a programming rejection so the caller can show them. */
static void prog_diag(struct pw_diag *d, pw_status code,
                      const char *path, const char *fmt, ...) {
    if (!d) return;
    d->code = code;
    if (path) snprintf(d->path, sizeof(d->path), "%s", path);
    else d->path[0] = '\0';
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(d->message, sizeof(d->message), fmt, ap);
    va_end(ap);
}

pw_status pw_program_card_tables_diag(const struct pw_card_backend_ops *ops,
                                      void *ctx, const struct pw_card_program *cp,
                                      struct pw_diag *diag) {
    pw_status worst = PW_OK;
    if (!ops || !cp) return PW_E_INVAL;

    /* Validate the program's counts/indices against the fixed CSR-window
     * capacities BEFORE any write. The daemon's compiler already constrains
     * these, but this is a public libpacketwyrm entry: a hand-built or corrupt
     * pw_card_program must not turn an out-of-range count/index into a CSR
     * offset that lands in a DIFFERENT (still in-BAR, so size-check-passing)
     * window -- e.g. a wild map flow_id indexing out of the flow-id map into
     * the classifier, or a hash index out of the hash window into the flow
     * table. Reject the whole program up front rather than mis-program. */
    if (cp->n_flow_rows    > PWFPGA_FLOW_TABLE_ROWS)  return PW_E_INVAL;
    if (cp->n_fc_cmps      > PWFPGA_NUM_CMP)          return PW_E_INVAL;
    if (cp->n_fc_udfs      > PWFPGA_NUM_UDF)          return PW_E_INVAL;
    if (cp->n_fc_rules     > PWFPGA_NUM_RULE)         return PW_E_INVAL;
    if (cp->n_hash_entries > PWFPGA_HASH_SLOTS)       return PW_E_INVAL;
    if (cp->n_flow_rows    && !cp->flow_rows)         return PW_E_INVAL;
    if (cp->n_map_entries  && !cp->map_entries)       return PW_E_INVAL;
    if (cp->n_fc_cmps      && !cp->fc_cmps)           return PW_E_INVAL;
    if (cp->n_fc_udfs      && !cp->fc_udfs)           return PW_E_INVAL;
    if (cp->n_fc_rules     && !cp->fc_rules)          return PW_E_INVAL;
    if (cp->n_hash_entries && !cp->hash_entries)      return PW_E_INVAL;
    for (size_t m = 0; m < cp->n_map_entries; m++)
        if (cp->map_entries[m].flow_id >= PWFPGA_FLOWID_MAP_DEPTH) return PW_E_INVAL;
    for (size_t i = 0; i < cp->n_hash_entries; i++)
        if (cp->hash_entries[i].index >= PWFPGA_HASH_DEPTH ||
            cp->hash_entries[i].way   >= PWFPGA_HASH_WAYS ||
            cp->hash_entries[i].port  >= PWFPGA_RX_PORTS_MAX)      return PW_E_INVAL;

    /* Enforce the card's REAL flow capacity, not just the BAR-window ceiling
     * checked above: PWFPGA_FLOW_TABLE_ROWS is how many rows the CSR
     * window can address, but the bitstream only implements num_local_flows
     * (32 on the shipping build) generator/checker slots. A row programmed
     * past that writes back fine yet drives nothing, so the flow would look
     * "programmed" while being silently dead. Reject up front WITH the concrete
     * numbers (via diag) so the caller surfaces "N requested but device
     * supports M" instead of a bare "out of resources". If card_info is
     * unavailable or reports 0 flows (a legacy backend or a bitstream without
     * the register), keep the historical window-only behavior rather than
     * rejecting a possibly-valid program. */
    struct pw_card_info info = {0};
    int have_info = ops->card_info && ops->card_info(ctx, &info) == PW_OK;
    if (have_info && info.num_local_flows != 0 &&
        cp->n_flow_rows > (size_t)info.num_local_flows) {
        char path[32];
        snprintf(path, sizeof(path), "card%u", (unsigned)cp->card_id);
        prog_diag(diag, PW_E_NO_RESOURCES, path,
                  "%zu flow rows requested but device supports %u "
                  "(num_local_flows); reduce measured flows or mark some background",
                  cp->n_flow_rows, (unsigned)info.num_local_flows);
        return PW_E_NO_RESOURCES;
    }

    /* Flow rows are written in the template + patch wire format
     * (flow_template.c). A bitstream that predates it decodes the flow window
     * as the old structured rows at a different base, so programming it would
     * silently produce no (or garbage) traffic: refuse with the concrete reason
     * instead. Only checked when there is something to program, so a daemon
     * can still clear / inspect an old card; and, like the capacity check
     * above, only when card_info is real (num_local_flows != 0). */
    if (have_info && info.num_local_flows != 0 && cp->n_flow_rows > 0 &&
        !(info.capabilities & PWFPGA_CAP_FLOW_TEMPLATE)) {
        char path[32];
        snprintf(path, sizeof(path), "card%u", (unsigned)cp->card_id);
        prog_diag(diag, PW_E_BACKEND, path,
                  "bitstream does not advertise the template flow-table format "
                  "(capabilities 0x%08x lacks FLOW_TEMPLATE 0x%08x); this host "
                  "software cannot program its generator -- update the bitstream "
                  "(or use the matching older host software)",
                  (unsigned)info.capabilities, (unsigned)PWFPGA_CAP_FLOW_TEMPLATE);
        return PW_E_BACKEND;
    }

    /* This library addresses the per-flow windows (flow table, statistics,
     * histogram, latency correction, hash table) above 64 KB in a 1 MB BAR. A
     * bitstream without the wide map keeps them at their old low addresses in
     * a 64 KB BAR, so none of those writes would land. Refuse even an empty
     * program: with nothing to write the mismatch would otherwise surface
     * later as an unexplained failure (seen on hardware: a daemon started
     * with no flows against such a bitstream gave no reason). */
    if (have_info && info.num_local_flows != 0 &&
        !(info.capabilities & PWFPGA_CAP_WIDE_MAP)) {
        char path[32];
        snprintf(path, sizeof(path), "card%u", (unsigned)cp->card_id);
        prog_diag(diag, PW_E_BACKEND, path,
                  "bitstream does not advertise the 1 MB register map "
                  "(capabilities 0x%08x lacks WIDE_MAP 0x%08x); this host "
                  "software addresses the flow windows above 64 KB and cannot "
                  "program it -- update the bitstream (or use the matching "
                  "older host software)",
                  (unsigned)info.capabilities, (unsigned)PWFPGA_CAP_WIDE_MAP);
        return PW_E_BACKEND;
    }

    /* Flow rows carry the token rate with 24 fractional bits. A bitstream that
     * reads it as Q16.16 would send every flow at 256 times its rate. */
    if (have_info && info.num_local_flows != 0 && cp->n_flow_rows > 0 &&
        !(info.capabilities & PWFPGA_CAP_RATE_Q24)) {
        char path[32];
        snprintf(path, sizeof(path), "card%u", (unsigned)cp->card_id);
        prog_diag(diag, PW_E_BACKEND, path,
                  "bitstream predates the Q8.24 flow rate (capabilities 0x%08x "
                  "lacks RATE_Q24 0x%08x): it would read this host software's "
                  "rates 256 times too high -- update the bitstream (or use the "
                  "matching older host software)",
                  (unsigned)info.capabilities, (unsigned)PWFPGA_CAP_RATE_Q24);
        return PW_E_BACKEND;
    }

    /* Header-classified flows are placed with THIS library's hash (CRC-32 fold,
     * PWFPGA_HASH_DEPTH buckets x PWFPGA_HASH_WAYS). A bitstream that folds or
     * sizes the table differently would look in other buckets and silently
     * classify none of them, so refuse when the card does not report exactly
     * that geometry. Only when there are hash entries to write: a configuration
     * without classify: header flows does not depend on it. */
    if (have_info && info.num_local_flows != 0 && cp->n_hash_entries > 0) {
        char path[32];
        snprintf(path, sizeof(path), "card%u", (unsigned)cp->card_id);
        uint32_t geom = 0;
        if (!(info.capabilities & PWFPGA_CAP_HASH_GEOM)) {
            prog_diag(diag, PW_E_BACKEND, path,
                      "bitstream predates the CRC-32 hash table (capabilities "
                      "0x%08x lacks HASH_GEOM 0x%08x): classify: header flows "
                      "would not match -- update the bitstream, or use "
                      "classify: map for these flows",
                      (unsigned)info.capabilities, (unsigned)PWFPGA_CAP_HASH_GEOM);
            return PW_E_BACKEND;
        }
        if (!ops->read32 || ops->read32(ctx, PWFPGA_REG_HASH_GEOM, &geom) != PW_OK ||
            geom != PWFPGA_HASH_GEOM_EXPECTED) {
            prog_diag(diag, PW_E_BACKEND, path,
                      "hash table geometry mismatch: bitstream reports 0x%06x "
                      "(fold %u, %u-way, 2^%u buckets), this host software is "
                      "built for 0x%06x (fold %u, %u-way, 2^%u buckets)",
                      (unsigned)geom, (unsigned)PWFPGA_HASH_GEOM_FOLD(geom),
                      (unsigned)PWFPGA_HASH_GEOM_WAYS(geom),
                      (unsigned)PWFPGA_HASH_GEOM_LOG2_DEPTH(geom),
                      (unsigned)PWFPGA_HASH_GEOM_EXPECTED, (unsigned)PWFPGA_HASH_FOLD_CRC32,
                      (unsigned)PWFPGA_HASH_WAYS, (unsigned)PWFPGA_HASH_LOG2_DEPTH);
            return PW_E_BACKEND;
        }
        /* Entries are written with their own masks into per-port tables. A
         * bitstream without both would verify them under one card-wide mask in
         * tables shared by the ports. */
        if ((info.capabilities & (PWFPGA_CAP_HASH_EMASK | PWFPGA_CAP_RX_PER_PORT)) !=
            (PWFPGA_CAP_HASH_EMASK | PWFPGA_CAP_RX_PER_PORT)) {
            prog_diag(diag, PW_E_BACKEND, path,
                      "bitstream predates per-flow hash masks / per-port RX "
                      "tables (capabilities 0x%08x lacks 0x%08x): classify: "
                      "header flows cannot be programmed -- update the "
                      "bitstream, or use classify: map for these flows",
                      (unsigned)info.capabilities,
                      (unsigned)(PWFPGA_CAP_HASH_EMASK | PWFPGA_CAP_RX_PER_PORT));
            return PW_E_BACKEND;
        }
    }

    #define CHK(call) do { \
        pw_status _s = (call); \
        if (_s != PW_OK && _s != PW_E_NOT_IMPLEMENTED && worst == PW_OK) worst = _s; \
    } while (0)

    /* A backend that lacks an op the program needs can't be silently "ok" --
     * report NOT_IMPLEMENTED so an incomplete backend is visible (and a staging
     * flow_write whose commit never happens isn't passed off as programmed).
     * Flow rows need flow_write + flow_commit; map/classifier/hash need write32. */
    if (cp->n_flow_rows > 0 && (!ops->flow_write || !ops->flow_commit) && worst == PW_OK)
        worst = PW_E_NOT_IMPLEMENTED;
    if (!ops->write32 &&
        (cp->n_map_entries || cp->n_fc_cmps || cp->n_fc_udfs ||
         cp->n_fc_rules || cp->n_hash_entries) && worst == PW_OK)
        worst = PW_E_NOT_IMPLEMENTED;

    /* Flow rows: configured rows, then disabled (zeroed) rows up to the card's
     * capacity so a shrunk config can't leave stale generators running. */
    if (ops->flow_write) {
        unsigned nflows = (unsigned)cp->n_flow_rows;
        if (have_info && info.num_local_flows > nflows)
            nflows = info.num_local_flows;
        /* Never invalidate past the flow-table window even if a card misreports
         * num_local_flows -- the disabled-row writes would alias the histogram. */
        if (nflows > PWFPGA_FLOW_TABLE_ROWS) nflows = PWFPGA_FLOW_TABLE_ROWS;
        struct pwfpga_flow_config zf = {0};
        for (unsigned r = 0; r < nflows; r++)
            CHK(ops->flow_write(ctx, r,
                                r < cp->n_flow_rows ? &cp->flow_rows[r] : &zf));
    }
    if (ops->flow_commit) CHK(ops->flow_commit(ctx));

    if (ops->write32) {
        /* TEST_RX flow-id map: invalidate every entry, then program the
         * configured (structured) test flows. */
        for (uint32_t i = 0; i < PWFPGA_FLOWID_MAP_DEPTH; i++)
            CHK(ops->write32(ctx, PWFPGA_WIN_FLOWID_MAP + i * 4u, 0u));
        for (size_t m = 0; m < cp->n_map_entries; m++)
            CHK(ops->write32(ctx,
                PWFPGA_WIN_FLOWID_MAP + cp->map_entries[m].flow_id * 4u,
                PWFPGA_FLOWID_MAP_VALID | PWFPGA_ENTRY_PORTS(cp->map_entries[m].ports) |
                cp->map_entries[m].local_flow_id));

        /* Field+UDF classifier: configured comparators / UDFs, then ALL rules
         * (configured enabled, the rest enable=0) so deleted punt/forward/
         * classify rules don't persist. Unused comparators/UDFs are harmless --
         * only an enabled rule's care mask references them. */
        for (size_t i = 0; i < cp->n_fc_cmps; i++) {
            const struct pw_fc_cmp *c = &cp->fc_cmps[i];
            CHK(ops->write32(ctx, PWFPGA_FC_CMP_SRC(PWFPGA_WIN_FC_CMP, i), c->src));
            CHK(ops->write32(ctx, PWFPGA_FC_CMP_MASK(PWFPGA_WIN_FC_CMP, i), c->mask));
            CHK(ops->write32(ctx, PWFPGA_FC_CMP_VALUE(PWFPGA_WIN_FC_CMP, i), c->value));
        }
        for (size_t i = 0; i < cp->n_fc_udfs; i++) {
            const struct pw_fc_udf *u = &cp->fc_udfs[i];
            CHK(ops->write32(ctx, PWFPGA_FC_UDF_OFFSET(PWFPGA_WIN_FC_UDF, i), u->offset));
            CHK(ops->write32(ctx, PWFPGA_FC_UDF_MASK(PWFPGA_WIN_FC_UDF, i), u->mask));
            CHK(ops->write32(ctx, PWFPGA_FC_UDF_VALUE(PWFPGA_WIN_FC_UDF, i), u->value));
        }
        for (unsigned i = 0; i < PWFPGA_NUM_RULE; i++) {
            if (i < cp->n_fc_rules) {
                const struct pw_fc_rule *rl = &cp->fc_rules[i];
                CHK(ops->write32(ctx, PWFPGA_FC_RULE_WORD0(PWFPGA_WIN_FC_RULE, i),
                    PWFPGA_FC_RULE_W0(rl->care, rl->action, rl->egress, rl->priority, 1)));
                CHK(ops->write32(ctx, PWFPGA_FC_RULE_LFID(PWFPGA_WIN_FC_RULE, i), rl->local_flow_id));
                CHK(ops->write32(ctx, PWFPGA_FC_RULE_LIF(PWFPGA_WIN_FC_RULE, i), rl->logical_if_id));
            } else {
                /* disabled rule (enable bit clear) */
                CHK(ops->write32(ctx, PWFPGA_FC_RULE_WORD0(PWFPGA_WIN_FC_RULE, i),
                    PWFPGA_FC_RULE_W0(0, 0, 0, 0, 0)));
            }
        }

        /* Hash exact table: invalidate every entry slot, then (if any) write the
         * mask + seed + configured entries. Buckets are sparse-indexed, so a
         * shrunk config must clear all DEPTH x WAYS slots, not just the new ones. */
        /* (a control word without port bits reaches every port's table) */
        for (unsigned b = 0; b < PWFPGA_HASH_SLOTS; b++)
            CHK(ops->write32(ctx, PWFPGA_HASH_CTRL(PWFPGA_WIN_FC_HASH, b), 0u));
        if (cp->n_hash_entries > 0) {
            unsigned nports = (have_info && info.num_local_ports && info.num_local_ports <= PWFPGA_RX_PORTS_MAX)
                              ? info.num_local_ports : PWFPGA_RX_PORTS_MAX;
            for (unsigned p = 0; p < nports; p++) {
                for (unsigned w = 0; w < PWFPGA_HASH_KEY_WORDS; w++)
                    CHK(ops->write32(ctx, PWFPGA_HASH_PORT_MASK_WORD(p, w),
                                     cp->hash_port[p].mask[w]));
                CHK(ops->write32(ctx, PWFPGA_HASH_PORT_SEED(p), cp->hash_port[p].seed));
            }
            for (size_t i = 0; i < cp->n_hash_entries; i++) {
                const struct pw_fc_hash_entry *he = &cp->hash_entries[i];
                unsigned slot = PWFPGA_HASH_SLOT(he->index, he->way);
                /* the entry's mask is staged for this commit only */
                for (unsigned w = 0; w < PWFPGA_HASH_KEY_WORDS; w++)
                    CHK(ops->write32(ctx, PWFPGA_HASH_MASK_WORD(PWFPGA_WIN_HASH_EMASK, w),
                                     he->mask_word[w]));
                for (unsigned w = 0; w < PWFPGA_HASH_KEY_WORDS; w++)
                    CHK(ops->write32(ctx, PWFPGA_HASH_KEY_WORD(PWFPGA_WIN_FC_HASH, slot, w),
                                     he->key_word[w]));
                CHK(ops->write32(ctx, PWFPGA_HASH_CTRL(PWFPGA_WIN_FC_HASH, slot),
                                 PWFPGA_HASH_CTRL_VALID | PWFPGA_ENTRY_PORTS(1u << he->port) |
                                 he->local_flow_id));
            }
        }
    }
    #undef CHK
    return worst;
}

/* Back-compat entry point: same as _diag with no diagnostic sink. */
pw_status pw_program_card_tables(const struct pw_card_backend_ops *ops, void *ctx,
                                 const struct pw_card_program *cp) {
    return pw_program_card_tables_diag(ops, ctx, cp, NULL);
}
