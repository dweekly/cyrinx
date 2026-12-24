/* Entry points into the C decoder's internals for receiver.py (research only). */
#include "../../Sources/CCyrinx/cyrinx_bulk.c"

int tr_geometry(const cyrinx_bulk_config *cfg, int *out) {
    cyrinx_bulk_geometry g;
    int status = cyrinx_bulk_compute_geometry(cfg, &g);
    if (status == 0) {
        int v[] = {g.bin_lo, g.n_used, g.n_pilots, g.cap, g.info_bits, g.n_blocks, g.payload_bytes};
        memcpy(out, v, sizeof v);
    }
    return status;
}

void tr_symbols(uint64_t seed, int n, double *re, double *im) {
    cyrinx_phase_symbols(seed, n, re, im);
}

/* Correct x's clock into work as the shipped receiver does and return where the first training
 * symbol starts, or -1. */
int tr_front(const cyrinx_bulk_config *cfg, const float *x, size_t n, float *work, double *ppm) {
    cyrinx_bulk_geometry g;
    cyrinx_bulk_compute_geometry(cfg, &g);
    double *table = NULL, *sig = malloc(n * sizeof *sig), *re = malloc(2 * (size_t)g.n_used * sizeof *re);
    if (cyrinx_clock_correct_receiver(&table, cfg, x, n, work, ppm) != 1)
        memcpy(work, x, n * sizeof *x);
    for (size_t i = 0; i < n; ++i)
        sig[i] = work[i];
    cyrinx_phase_symbols(0x5EED, g.n_used, re, re + g.n_used);
    int base = -1;
    if (cyrinx_clock_locate(cfg, &g, sig, n, re, re + g.n_used, &base) != 0)
        base = -1;
    free(table), free(sig), free(re);
    return base;
}

/* LLRs in transmission order (positive for 0) to payload, block validity and the re-encoded
 * coded bits in transmission order. */
int tr_decode(const cyrinx_bulk_config *cfg, uint32_t scrambler, const double *llr, uint8_t *payload,
              uint8_t *valid, uint8_t *info, uint8_t *again) {
    cyrinx_bulk_geometry g;
    cyrinx_bulk_compute_geometry(cfg, &g);
    int64_t *perm = malloc((size_t)g.cap * sizeof *perm);
    cyrinx_detrng_permutation(0x1EAF, perm, (size_t)g.cap);
    const uint8_t *pat;
    size_t plen = cyrinx_puncture_pattern(cfg->rate, &pat);
    int steps = g.info_bits + 6;
    double *l0 = calloc((size_t)steps, sizeof *l0), *l1 = calloc((size_t)steps, sizeof *l1);
    for (int i = 0, j = 0; i < 2 * steps; ++i)
        if (pat[(size_t)i % plen])
            (i & 1 ? l1 : l0)[i / 2] = llr[perm[j++]];
    cyrinx_viterbi(l0, l1, steps, g.info_bits, info);
    uint8_t *coded = malloc(2 * (size_t)steps);
    cyrinx_conv_encode(info, (size_t)g.info_bits, coded);
    memset(again, 0, (size_t)g.cap);
    for (int i = 0, j = 0; i < 2 * steps; ++i)
        if (pat[(size_t)i % plen])
            again[perm[j++]] = coded[i];
    const int bb = (CYRINX_BULK_CRC_BLOCK + 4) * 8;
    uint8_t *plain = malloc((size_t)g.info_bits);
    memcpy(plain, info, (size_t)g.info_bits);
    cyrinx_scramble_framed_bits(scrambler, plain, (size_t)g.n_blocks * (size_t)bb);
    int ok = 0;
    for (int b = 0; b < g.n_blocks; ++b) {
        uint8_t f[CYRINX_BULK_CRC_BLOCK + 4] = {0};
        for (int i = 0; i < bb; ++i)
            f[i / 8] = (uint8_t)(f[i / 8] << 1 | plain[b * bb + i]);
        uint32_t c = cyrinx_bulk_crc32(f, CYRINX_BULK_CRC_BLOCK);
        const uint8_t *t = f + CYRINX_BULK_CRC_BLOCK;
        valid[b] = c == ((uint32_t)t[0] << 24 | (uint32_t)t[1] << 16 | (uint32_t)t[2] << 8 | t[3]);
        ok += valid[b];
        memcpy(payload + b * CYRINX_BULK_CRC_BLOCK, f, CYRINX_BULK_CRC_BLOCK);
    }
    free(perm), free(l0), free(l1), free(coded), free(plain);
    return ok;
}

/* The coded bits of a payload in transmission order: payload and CRC by block, scrambled. */
int tr_encode(const cyrinx_bulk_config *cfg, uint32_t scrambler, const uint8_t *payload, uint8_t *coded) {
    cyrinx_bulk_geometry g;
    cyrinx_bulk_compute_geometry(cfg, &g);
    const int bb = (CYRINX_BULK_CRC_BLOCK + 4) * 8, steps = g.info_bits + 6;
    const uint8_t *pat;
    size_t plen = cyrinx_puncture_pattern(cfg->rate, &pat);
    int64_t *perm = malloc((size_t)g.cap * sizeof *perm);
    uint8_t *info = calloc((size_t)g.info_bits, 1), *all = malloc(2 * (size_t)steps);
    int ok = perm != NULL && info != NULL && all != NULL;
    if (ok) {
        cyrinx_detrng_permutation(0x1EAF, perm, (size_t)g.cap);
        for (int b = 0; b < g.n_blocks; ++b) {
            const uint8_t *from = payload + (size_t)b * CYRINX_BULK_CRC_BLOCK;
            uint32_t crc = cyrinx_bulk_crc32(from, CYRINX_BULK_CRC_BLOCK);
            for (int i = 0; i < bb; ++i)
                info[b * bb + i] = i < CYRINX_BULK_CRC_BLOCK * 8 ? from[i / 8] >> (7 - i % 8) & 1
                                                                 : (uint8_t)(crc >> (bb - 1 - i) & 1);
        }
        cyrinx_scramble_framed_bits(scrambler, info, (size_t)g.n_blocks * (size_t)bb);
        cyrinx_conv_encode(info, (size_t)g.info_bits, all);
        memset(coded, 0, (size_t)g.cap);
        for (int i = 0, j = 0; i < 2 * steps; ++i)
            if (pat[(size_t)i % plen])
                coded[perm[j++]] = all[i];
    }
    free(perm), free(info), free(all);
    return ok ? 0 : -1;
}

/* For each coded bit in transmission order: which CRC block fixes it (its whole encoder memory
 * lies inside that block), or -1. */
void tr_owner(const cyrinx_bulk_config *cfg, int *owner) {
    cyrinx_bulk_geometry g;
    cyrinx_bulk_compute_geometry(cfg, &g);
    int64_t *perm = malloc((size_t)g.cap * sizeof *perm);
    cyrinx_detrng_permutation(0x1EAF, perm, (size_t)g.cap);
    const uint8_t *pat;
    size_t plen = cyrinx_puncture_pattern(cfg->rate, &pat);
    const int bb = (CYRINX_BULK_CRC_BLOCK + 4) * 8;
    for (int i = 0; i < g.cap; ++i)
        owner[i] = -1;
    for (int i = 0, j = 0; i < 2 * (g.info_bits + 6); ++i)
        if (pat[(size_t)i % plen]) {
            int step = i / 2, block = step / bb;
            owner[perm[j++]] = block < g.n_blocks && step % bb >= 6 ? block : -1;
        }
    free(perm);
}

void tr_sizes(const cyrinx_bulk_config *cfg, int *out) {
    cyrinx_bulk_geometry g;
    cyrinx_bulk_compute_geometry(cfg, &g);
    out[0] = (int)g.payload_bytes;
    out[1] = (int)g.frame_samples;
}

long tr_transmit(const cyrinx_bulk_config *cfg, uint32_t scrambler, const uint8_t *payload, float *wave) {
    cyrinx_bulk_geometry g;
    cyrinx_bulk_compute_geometry(cfg, &g);
    return cyrinx_internal_bulk_modulate(cfg, scrambler, payload, (size_t)g.payload_bytes, wave,
                                         (size_t)g.frame_samples, NULL);
}

/* Probability of every coded bit given the whole code word (forward-backward, exact), as LLRs in
 * transmission order. */
int tr_soft(const cyrinx_bulk_config *cfg, const double *llr, double *post) {
    cyrinx_bulk_geometry g;
    cyrinx_bulk_compute_geometry(cfg, &g);
    int64_t *perm = malloc((size_t)g.cap * sizeof *perm);
    cyrinx_detrng_permutation(0x1EAF, perm, (size_t)g.cap);
    const uint8_t *pat;
    size_t plen = cyrinx_puncture_pattern(cfg->rate, &pat);
    const int n = g.info_bits + 6;
    float *l = calloc(2 * (size_t)n, sizeof *l), *o = calloc(2 * (size_t)n, sizeof *o);
    float (*A)[64] = malloc(((size_t)n + 1) * sizeof *A);
    int out[32];
    for (int i = 0, j = 0; i < 2 * n; ++i)
        if (pat[(size_t)i % plen])
            l[i] = (float)fmax(-60, fmin(60, llr[perm[j++]]));
    /* state 2k with input 0 emits out[k]; flipping the input or the oldest bit flips both outputs */
    for (int k = 0; k < 32; ++k)
        out[k] = 2 * cyrinx_parity7((uint32_t)(2 * k) & CYRINX_CONV_G0) +
                 cyrinx_parity7((uint32_t)(2 * k) & CYRINX_CONV_G1);
    memset(A[0], 0, sizeof A[0]);
    A[0][0] = 1;
    float gam[4], B[64] = {1}, N[64];
#define GAMMA(i)                                                                                             \
    do {                                                                                                     \
        float a = l[2 * (i)] / 2, b = l[2 * (i) + 1] / 2, m = fabsf(a) + fabsf(b);                           \
        gam[0] = expf(a + b - m), gam[1] = expf(a - b - m), gam[2] = expf(b - a - m),                        \
        gam[3] = expf(-a - b - m);                                                                           \
    } while (0)
    for (int i = 0; i < n; ++i) {
        GAMMA(i);
        float sum = 0;
        for (int k = 0; k < 32; ++k) {
            float t = gam[out[k]], f = gam[3 - out[k]], e = A[i][2 * k], d = A[i][2 * k + 1];
            A[i + 1][k] = e * t + d * f, A[i + 1][k + 32] = e * f + d * t;
            sum += (e + d) * (t + f);
        }
        for (int s = 0; s < 64; ++s)
            A[i + 1][s] = A[i + 1][s] / sum + 1e-30f;
    }
    for (int i = n - 1; i >= 0; --i) {
        GAMMA(i);
        double P[4] = {0};
        float sum = 0;
        for (int k = 0; k < 32; ++k) {
            float t = gam[out[k]], f = gam[3 - out[k]], e = A[i][2 * k], d = A[i][2 * k + 1], z = B[k],
                  u = B[k + 32];
            P[out[k]] += t * (e * z + d * u), P[3 - out[k]] += f * (d * z + e * u);
            N[2 * k] = t * z + f * u, N[2 * k + 1] = f * z + t * u;
            sum += N[2 * k] + N[2 * k + 1];
        }
        for (int s = 0; s < 64; ++s)
            B[s] = N[s] / sum + 1e-30f;
        o[2 * i] = (float)log((P[0] + P[1] + 1e-30) / (P[2] + P[3] + 1e-30));
        o[2 * i + 1] = (float)log((P[0] + P[2] + 1e-30) / (P[1] + P[3] + 1e-30));
    }
#undef GAMMA
    memset(post, 0, (size_t)g.cap * sizeof *post);
    for (int i = 0, j = 0; i < 2 * n; ++i)
        if (pat[(size_t)i % plen])
            post[perm[j++]] = o[i];
    free(perm), free(l), free(o), free(A);
    return 0;
}
