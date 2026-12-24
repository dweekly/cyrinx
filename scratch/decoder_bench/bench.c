/* Decode a fixed set of made-up frames and print what came out and how long it took.
 *
 * compare.py builds this against two versions of the C core and compares the lines. Every
 * registered profile is sent through a synthetic channel (one echo, a clock offset, white noise)
 * at several noise levels with one and two microphones, chosen so that some frames decode whole,
 * some in part and some not at all. A few damaged inputs (silence, NaN, infinity, no noise) and
 * constellations no profile uses follow. All results are SIMULATED.
 *
 * usage: bench REPEATS [PROFILE]      R lines are results, T lines are the least CPU time seen. */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_profiles.h"
#include "cyrinx_bulk_internal.h"

cyrinx_abi_status_t cyrinx_internal_profile_to_bulk_config(const cyrinx_profile_t *profile,
                                                           cyrinx_bulk_config *out_config);

enum { LEAD = 1500, SLACK = 4000, LEVELS = 5, DAMAGES = 5 };
enum { NONE, CLEAN, SILENT, NOT_A_NUMBER, INFINITE_SAMPLE };
static const double kSNR[LEVELS] = {40, 22, 15, 10, 6};

static double cpu_seconds(void) {
    struct timespec t;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
    return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}

static double uniform(cyrinx_detrng *r) {
    return ((double)(cyrinx_detrng_u64(r) >> 11) + 0.5) / 9007199254740992.0;
}

static double gaussian(cyrinx_detrng *r) {
    double radius = sqrt(-2.0 * log(uniform(r)));
    return radius * cos(6.283185307179586 * uniform(r));
}

typedef struct {
    int id;
    cyrinx_bulk_config cfg;
    uint32_t scrambler, receiver;
} setup;

static void *allocate(size_t count, size_t size) {
    void *p = calloc(count, size);
    if (p == NULL) {
        fprintf(stderr, "out of memory\n");
        exit(1);
    }
    return p;
}

static void run_case(const setup *u, double snr_db, int channels, int damage, int repeats,
                     double *encode_total, double *decode_total) {
    cyrinx_bulk_geometry g;
    if (cyrinx_bulk_compute_geometry(&u->cfg, &g) != 0) {
        fprintf(stderr, "bad geometry for %d\n", u->id);
        exit(1);
    }
    size_t n = (size_t)g.frame_samples + SLACK, bytes = (size_t)g.payload_bytes;
    float *sent = allocate(n, sizeof(float)), *moved = allocate(n, sizeof(float));
    float *mic1 = allocate(n, sizeof(float)), *mic2 = allocate(n, sizeof(float));
    uint8_t *payload = allocate(bytes, 1), *out = allocate(bytes, 1);
    uint8_t *valid = allocate((size_t)g.n_blocks, 1);
    cyrinx_detrng rng;
    cyrinx_detrng_init(&rng, (uint64_t)u->id * 1000 + (uint64_t)snr_db * 10 + (uint64_t)channels);
    cyrinx_detrng_bytes(&rng, payload, bytes);

    double encode = 1e9, decode = 1e9;
    for (int r = 0; r < repeats; ++r) {
        double t = cpu_seconds();
        if (cyrinx_internal_bulk_modulate(&u->cfg, u->scrambler, payload, bytes, sent + LEAD,
                                          (size_t)g.frame_samples, NULL) != g.frame_samples) {
            fprintf(stderr, "encode failed for %d\n", u->id);
            exit(1);
        }
        encode = fmin(encode, cpu_seconds() - t);
    }
    cyrinx_internal_clock_resample(sent, n, channels == 1 ? 35.0 : -20.0, moved, n);
    double energy = 0.0;
    for (size_t i = 0; i < n; ++i)
        energy += (double)moved[i] * (double)moved[i];
    double sigma = sqrt(energy / g.frame_samples) * pow(10.0, -snr_db / 20.0);
    if (damage == CLEAN)
        sigma = 0.0;
    for (size_t i = 0; i < n; ++i) {
        mic1[i] = (float)(moved[i] + (i >= 70 ? 0.4 * moved[i - 70] : 0.0) + sigma * gaussian(&rng));
        mic2[i] = (float)(0.8 * moved[i] - (i >= 41 ? 0.3 * moved[i - 41] : 0.0) + sigma * gaussian(&rng));
        if (damage == SILENT)
            mic1[i] = mic2[i] = 0.0f;
    }
    if (damage == NOT_A_NUMBER)
        mic1[n / 2] = NAN;
    if (damage == INFINITE_SAMPLE)
        mic1[n - 10] = INFINITY;

    int ok = 0, total = 0;
    double evm = 0.0;
    long status = 0;
    cyrinx_bulk_diversity_diagnostics diagnostics;
    memset(&diagnostics, 0, sizeof(diagnostics));
    for (int r = 0; r < repeats; ++r) {
        double t = cpu_seconds();
        status = cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity(
            &u->cfg, u->scrambler, u->receiver, mic1, n, channels == 2 ? mic2 : NULL, channels == 2 ? n : 0,
            out, bytes, &ok, &total, &evm, valid, (size_t)g.n_blocks, &diagnostics);
        decode = fmin(decode, cpu_seconds() - t);
    }
    printf("R %d/%g/%d/%d status=%ld ok=%d/%d payload=%08x valid=%08x picked=%d waveform=%08x evm~%.17g "
           "ratio~%.17g\n",
           u->id, snr_db, channels, damage, status, ok, total, cyrinx_bulk_crc32(out, bytes),
           cyrinx_bulk_crc32(valid, (size_t)g.n_blocks), diagnostics.selected_receiver,
           cyrinx_bulk_crc32((const uint8_t *)sent, n * sizeof(float)), evm,
           diagnostics.observed_mrc_to_primary_pilot_rms_ratio);
    *encode_total += encode;
    *decode_total += decode;
    free(sent);
    free(moved);
    free(mic1);
    free(mic2);
    free(payload);
    free(out);
    free(valid);
}

int main(int argc, char **argv) {
    int repeats = argc > 1 ? atoi(argv[1]) : 1, only = argc > 2 ? atoi(argv[2]) : 0;
    setup desk = {0};
    for (uint32_t id = 1; id <= cyrinx_profile_v2_get_count_all(); ++id) {
        cyrinx_profile_v2_t profile = {.struct_size = CYRINX_PROFILE_V2_SIZE,
                                       .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
        cyrinx_profile_t view;
        setup u = {.id = (int)id};
        if (cyrinx_profile_v2_get_by_id_all(id, &profile) != CYRINX_STATUS_OK)
            return 1;
        memcpy(&view, &profile, CYRINX_PROFILE_V1_SIZE);
        view.struct_size = CYRINX_PROFILE_V1_SIZE;
        view.abi_version = CYRINX_PROFILE_ABI_VERSION;
        if (cyrinx_internal_profile_to_bulk_config(&view, &u.cfg) != CYRINX_STATUS_OK)
            return 1;
        u.scrambler = profile.payload_scrambler;
        u.receiver = profile.receiver;
        if (id == 12)
            desk = u;
        if (only != 0 && only != (int)id)
            continue;
        double encode = 0.0, decode = 0.0;
        for (int level = 0; level < LEVELS; ++level)
            for (int channels = 1; channels <= 2; ++channels)
                run_case(&u, kSNR[level], channels, NONE, repeats, &encode, &decode);
        printf("T %u encode_ms=%.2f decode_ms=%.2f frame_s=%.2f\n", id, encode / (2 * LEVELS) * 1e3,
               decode / (2 * LEVELS) * 1e3,
               (double)(profile.fft_size + profile.cyclic_prefix) / 48000.0 *
                       (double)(profile.symbol_count + 2) +
                   0.128);
        if (id != 1 && id != 3 && id != 12)
            continue;
        for (int damage = CLEAN; damage < DAMAGES; ++damage)
            run_case(&u, 40, 1 + damage % 2, damage, 1, &encode, &decode);
    }
    if (only != 0)
        return 0;
    static const int unused_bits[] = {1, 6, 8};
    for (int i = 0; i < 3; ++i) {
        double ignored = 0.0;
        setup u = desk;
        u.id = 100 + unused_bits[i];
        u.cfg.bits_per_bin = unused_bits[i];
        for (int receiver = 0; receiver < 2; ++receiver) {
            u.receiver = (uint32_t)receiver;
            run_case(&u, receiver ? 22 : 30, 1 + receiver, NONE, 1, &ignored, &ignored);
        }
    }
    return 0;
}
