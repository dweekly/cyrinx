/* Cyrinx wideband bulk PHY — portable C core. See cyrinx/cyrinx_bulk.h.
 * Reference: scratch/hw20k/modem.py. Validated against Tests/Fixtures/golden. */
#include "cyrinx/cyrinx_bulk.h"

#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_fft.h"
#include "cyrinx_bulk_internal.h"

/* ---------------- splitmix64 DetRng ---------------- */
/* modem.py:DetRng — constants are the standard splitmix64 mixer. */
#define CYRINX_SM64_GAMMA 0x9E3779B97F4A7C15ULL
#define CYRINX_SM64_MIX1 0xBF58476D1CE4E5B9ULL
#define CYRINX_SM64_MIX2 0x94D049BB133111EBULL
#define CYRINX_PI 3.14159265358979323846264338327950288

/* A two-symbol noise estimate can be spuriously tiny. Limit the per-bin
 * inverse-variance weight ratio between microphone branches to 40 dB. */
#define CYRINX_MRC_NV_RELATIVE_FLOOR 1e-4

/* Pilot phase fit weights are sync-SNR (inverse phase-variance) estimates.
 * Bound their leverage because a two-symbol noise estimate has optimistic
 * outliers. Keep these values in lockstep with modem.py. */
#define CYRINX_PILOT_SNR_WEIGHT_FLOOR 0.1
#define CYRINX_PILOT_SNR_WEIGHT_PERCENTILE 0.90

/* Turn the known-pilot residuals into a frequency-selective LLR reliability
 * estimate. The window and blend were frozen on one development capture before
 * replaying the held-out set; neither payload-bearing data-symbol bins nor
 * decoded results contribute. Public integer constants are the single source
 * of truth for both production arithmetic and the binary contract query. */
#define CYRINX_GLOBAL_PILOT_EVM_WEIGHT                                                                       \
    ((double)CYRINX_BULK_RECEIVER_GLOBAL_WEIGHT_NUMERATOR_V1 /                                               \
     (double)CYRINX_BULK_RECEIVER_WEIGHT_DENOMINATOR_V1)
#define CYRINX_LOCAL_PILOT_EVM_WEIGHT                                                                        \
    ((double)CYRINX_BULK_RECEIVER_LOCAL_WEIGHT_NUMERATOR_V1 /                                                \
     (double)CYRINX_BULK_RECEIVER_WEIGHT_DENOMINATOR_V1)

/* The most one pilot adds to a symbol's mean residual in the clock-corrected receiver: this many times
 * the symbol's median, or the floor if that is more. See cyrinx_limited_mean_residual. */
#define CYRINX_PILOT_RESIDUAL_LIMIT_MEDIANS 8.0
#define CYRINX_PILOT_RESIDUAL_LIMIT_FLOOR 1.0

_Static_assert(sizeof(cyrinx_bulk_receiver_contract_v1) == 72,
               "receiver contract v1 must retain its fixed 72-byte layout");
_Static_assert(offsetof(cyrinx_bulk_receiver_contract_v1, snr_floor) == 56,
               "receiver contract v1 floating-point fields moved");
_Static_assert(offsetof(cyrinx_bulk_receiver_contract_v1, nonfinite_residual_ceiling) == 64,
               "receiver contract v1 residual field moved");
_Static_assert(CYRINX_BULK_RECEIVER_LOCAL_PILOT_WINDOW_V1 > 0 &&
                   (CYRINX_BULK_RECEIVER_LOCAL_PILOT_WINDOW_V1 % 2) == 1,
               "receiver local-pilot window must be positive and odd");
_Static_assert(CYRINX_BULK_RECEIVER_WEIGHT_DENOMINATOR_V1 > 0,
               "receiver reliability blend denominator must be positive");
_Static_assert(CYRINX_BULK_RECEIVER_GLOBAL_WEIGHT_NUMERATOR_V1 +
                       CYRINX_BULK_RECEIVER_LOCAL_WEIGHT_NUMERATOR_V1 ==
                   CYRINX_BULK_RECEIVER_WEIGHT_DENOMINATOR_V1,
               "receiver reliability blend weights must sum to the denominator");

/* cos and sin of start + step * i for i in [0, n). A library sine and cosine is
 * evaluated every CYRINX_RAMP_STRIDE entries and the ones between follow by the
 * angle-sum identity, so the error stays at a few units in the last place
 * however long the ramp is. */
#define CYRINX_RAMP_STRIDE 32
#define CYRINX_RAMP_CHUNK 512 /* entries the two users below hold on the stack */
static void cyrinx_phase_ramp(double start, double step, int n, double *c, double *s) {
    double rc[CYRINX_RAMP_STRIDE], rs[CYRINX_RAMP_STRIDE];
    int rows = n < CYRINX_RAMP_STRIDE ? n : CYRINX_RAMP_STRIDE;
    for (int j = 0; j < rows; ++j) {
        rc[j] = cos(step * (double)j);
        rs[j] = sin(step * (double)j);
    }
    for (int i = 0; i < n; i += CYRINX_RAMP_STRIDE) {
        double angle = start + step * (double)i;
        double ac = cos(angle), as = sin(angle);
        int m = n - i < CYRINX_RAMP_STRIDE ? n - i : CYRINX_RAMP_STRIDE;
        for (int j = 0; j < m; ++j) {
            c[i + j] = ac * rc[j] - as * rs[j];
            s[i + j] = as * rc[j] + ac * rs[j];
        }
    }
}

/* Multiply re + j im by exp(j step i), entry by entry. */
static void cyrinx_rotate_by_ramp(double *re, double *im, double step, int n) {
    double c[CYRINX_RAMP_CHUNK], s[CYRINX_RAMP_CHUNK];
    for (int i = 0; i < n; i += CYRINX_RAMP_CHUNK) {
        int m = n - i < CYRINX_RAMP_CHUNK ? n - i : CYRINX_RAMP_CHUNK;
        cyrinx_phase_ramp(step * (double)i, step, m, c, s);
        for (int j = 0; j < m; ++j) {
            double rotated = re[i + j] * c[j] - im[i + j] * s[j];
            im[i + j] = re[i + j] * s[j] + im[i + j] * c[j];
            re[i + j] = rotated;
        }
    }
}

/* sum of (re + j im) exp(j (start + step i)). */
static void cyrinx_sum_with_ramp(const double *re, const double *im, double start, double step, int n,
                                 double *sum_re, double *sum_im) {
    double c[CYRINX_RAMP_CHUNK], s[CYRINX_RAMP_CHUNK];
    double total_re = 0.0, total_im = 0.0;
    for (int i = 0; i < n; i += CYRINX_RAMP_CHUNK) {
        int m = n - i < CYRINX_RAMP_CHUNK ? n - i : CYRINX_RAMP_CHUNK;
        cyrinx_phase_ramp(start + step * (double)i, step, m, c, s);
        /* Four running sums, so an addition need not wait for the one before. */
        double lane_re[4] = {0.0}, lane_im[4] = {0.0};
        int j = 0;
        for (; j + 4 <= m; j += 4) {
            for (int lane = 0; lane < 4; ++lane) {
                int k = j + lane;
                lane_re[lane] += re[i + k] * c[k] - im[i + k] * s[k];
                lane_im[lane] += re[i + k] * s[k] + im[i + k] * c[k];
            }
        }
        for (; j < m; ++j) {
            lane_re[0] += re[i + j] * c[j] - im[i + j] * s[j];
            lane_im[0] += re[i + j] * s[j] + im[i + j] * c[j];
        }
        total_re += (lane_re[0] + lane_re[1]) + (lane_re[2] + lane_re[3]);
        total_im += (lane_im[0] + lane_im[1]) + (lane_im[2] + lane_im[3]);
    }
    *sum_re = total_re;
    *sum_im = total_im;
}

static int cyrinx_compare_double(const void *a, const void *b) {
    double x = *(const double *)a;
    double y = *(const double *)b;
    return (x > y) - (x < y);
}

/* Build fixed weights from the two sync symbols only. Percentile interpolation
 * matches numpy.percentile's default linear method: index=(n-1)*q. */
static int cyrinx_pilot_phase_weights(const double *sync_snr, int n, double *weights) {
    double *ordered = (double *)malloc((size_t)n * sizeof(double));
    if (ordered == NULL)
        return -1;
    for (int i = 0; i < n; ++i) {
        double value = sync_snr[i];
        ordered[i] = (isfinite(value) && value > 0.0) ? value : 0.0;
    }
    qsort(ordered, (size_t)n, sizeof(double), cyrinx_compare_double);
    double index = (double)(n - 1) * CYRINX_PILOT_SNR_WEIGHT_PERCENTILE;
    int lower = (int)floor(index);
    int upper = (int)ceil(index);
    double fraction = index - (double)lower;
    double cap = ordered[lower] * (1.0 - fraction) + ordered[upper] * fraction;
    if (cap < CYRINX_PILOT_SNR_WEIGHT_FLOOR)
        cap = CYRINX_PILOT_SNR_WEIGHT_FLOOR;
    double mean = 0.0;
    for (int i = 0; i < n; ++i) {
        double value = (isfinite(sync_snr[i]) && sync_snr[i] > 0.0) ? sync_snr[i] : 0.0;
        if (value < CYRINX_PILOT_SNR_WEIGHT_FLOOR)
            value = CYRINX_PILOT_SNR_WEIGHT_FLOOR;
        if (value > cap)
            value = cap;
        weights[i] = value;
        mean += value;
    }
    mean /= (double)n;
    for (int i = 0; i < n; ++i)
        weights[i] /= mean;
    free(ordered);
    return 0;
}

/* Fit slope and CPE from received pilot phases. The observations are projected
 * onto the unit circle, so their data-symbol magnitudes cannot become hidden
 * reliability weights. All explicit weights come from sync_snr above. */
static void cyrinx_fit_pilot_phase(double *ewr, double *ewi, const double *weights, int n, int pilot_every,
                                   double *slope_out, double *cpe_out) {
    for (int i = 0; i < n; ++i) {
        double magnitude = hypot(ewr[i], ewi[i]);
        if (isfinite(ewr[i]) && isfinite(ewi[i]) && isfinite(magnitude) && magnitude > 1e-12) {
            ewr[i] /= magnitude;
            ewi[i] /= magnitude;
        } else {
            /* Nonfinite or null observations carry no phase evidence. In
             * particular, never evaluate infinity/infinity while projecting
             * onto the unit circle. */
            ewr[i] = 0.0;
            ewi[i] = 0.0;
        }
    }
    double slope_total = 0.0;
    for (int it = 0; it < 3; ++it) {
        double sr = 0.0, si = 0.0;
        for (int i = 1; i < n; ++i) {
            /* A phase difference is only as reliable as its weaker endpoint.
             * Independent phase variances add, giving the harmonic SNR. */
            double left_weight = isfinite(weights[i - 1]) && weights[i - 1] > 0.0 ? weights[i - 1] : 0.0;
            double right_weight = isfinite(weights[i]) && weights[i] > 0.0 ? weights[i] : 0.0;
            double pair_weight = left_weight * right_weight / fmax(left_weight + right_weight, 1e-12);
            double dr = ewr[i] * ewr[i - 1] + ewi[i] * ewi[i - 1];
            double di = ewi[i] * ewr[i - 1] - ewr[i] * ewi[i - 1];
            sr += pair_weight * dr;
            si += pair_weight * di;
        }
        double slope = atan2(si, sr) / (double)pilot_every;
        slope_total += slope;
        cyrinx_rotate_by_ramp(ewr, ewi, -slope * (double)pilot_every, n);
    }
    double sr = 0.0, si = 0.0;
    for (int i = 0; i < n; ++i) {
        double weight = isfinite(weights[i]) && weights[i] > 0.0 ? weights[i] : 0.0;
        sr += weight * ewr[i];
        si += weight * ewi[i];
    }
    *slope_out = slope_total;
    *cpe_out = atan2(si, sr);
}

/* Every call site names the fit through this macro. A build that leaves it
 * undefined gets the fit above and is token-for-token the same decoder; the
 * research build in scratch/garage/clock_offset.c points it at a dispatcher so
 * an alternative fit can be compared on the same captures. */
#ifndef CYRINX_PILOT_PHASE_FIT
#define CYRINX_PILOT_PHASE_FIT cyrinx_fit_pilot_phase
#endif

/* ---------------- Coherent pilot timing fit ----------------
 * Used by receiver CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1 only; the
 * released receiver never calls it. The fit above estimates each symbol's
 * timing slope from the average phase step between neighbouring pilots. With
 * about a thousand pilots across a wide band, a small error in that average is
 * multiplied by the width of the band: on retained 2.5 ft captures it reported
 * slides of up to a sample that were not there, which rotated the band edges
 * by one to two radians and lost the frame
 * (docs/research/pilot-fit-and-blind-clock-correction-2026-11-10.md). This fit
 * starts from that estimate and then searches near it for the slope that makes
 * all pilots add up in phase, the maximum of
 * |sum_i w_i e_i exp(-j slope k_i)|, which uses the whole band at once.
 * Moved unchanged from the research decoder scratch/garage/clock_offset.c. */
#define CYRINX_COHERENT_FIT_SEARCH_LOBES 4 /* search +/- this many main-lobe half-widths */
#define CYRINX_COHERENT_FIT_STEPS_PER_LOBE 8
#define CYRINX_COHERENT_FIT_REFINEMENTS 3

static double cyrinx_coherent_fit_score(const double *ewr, const double *ewi, const double *weights, int n,
                                        int pilot_every, double slope, double *sum_re, double *sum_im) {
    double sr = 0.0, si = 0.0;
    double weighted_re[CYRINX_RAMP_CHUNK], weighted_im[CYRINX_RAMP_CHUNK];
    double step = -slope * (double)pilot_every;
    for (int i = 0; i < n; i += CYRINX_RAMP_CHUNK) {
        int m = n - i < CYRINX_RAMP_CHUNK ? n - i : CYRINX_RAMP_CHUNK;
        double chunk_re = 0.0, chunk_im = 0.0;
        for (int j = 0; j < m; ++j) {
            double weight = isfinite(weights[i + j]) && weights[i + j] > 0.0 ? weights[i + j] : 0.0;
            weighted_re[j] = weight * ewr[i + j];
            weighted_im[j] = weight * ewi[i + j];
        }
        cyrinx_sum_with_ramp(weighted_re, weighted_im, step * (double)i, step, m, &chunk_re, &chunk_im);
        sr += chunk_re;
        si += chunk_im;
    }
    if (sum_re != NULL)
        *sum_re = sr;
    if (sum_im != NULL)
        *sum_im = si;
    return sr * sr + si * si;
}

static void cyrinx_fit_pilot_phase_coherent(double *ewr, double *ewi, const double *weights, int n,
                                            int pilot_every, double *slope_out, double *cpe_out) {
    /* The released fit projects the observations onto the unit circle, rotates
     * them by its slope in place, and gives the search its starting point. */
    double start = 0.0, unused = 0.0;
    cyrinx_fit_pilot_phase(ewr, ewi, weights, n, pilot_every, &start, &unused);
    /* ewr/ewi now hold unit phasors with `start` already removed; search the
     * remaining slope around zero. */
    double lobe = 2.0 * CYRINX_PI / (double)((n > 1 ? n - 1 : 1) * pilot_every);
    double step = lobe / (double)CYRINX_COHERENT_FIT_STEPS_PER_LOBE;
    double best = 0.0, best_score = -1.0;
    int reach = CYRINX_COHERENT_FIT_SEARCH_LOBES * CYRINX_COHERENT_FIT_STEPS_PER_LOBE;
    /* Slopes that differ by 2 pi / pilot_every give every pilot the same phase
     * but rotate the bins between them differently, so the pilots cannot tell
     * them apart. With few pilots the lobes above are that wide; the search
     * stays inside the one interval around the released estimate. */
    double unambiguous = CYRINX_PI / (double)pilot_every;
    for (int pass = 0; pass <= CYRINX_COHERENT_FIT_REFINEMENTS; ++pass) {
        double centre = best;
        for (int i = -reach; i <= reach; ++i) {
            double slope = centre + step * (double)i;
            if (fabs(slope) >= unambiguous)
                continue;
            double score = cyrinx_coherent_fit_score(ewr, ewi, weights, n, pilot_every, slope, NULL, NULL);
            if (score > best_score) {
                best_score = score;
                best = slope;
            }
        }
        step /= (double)CYRINX_COHERENT_FIT_STEPS_PER_LOBE;
        reach = CYRINX_COHERENT_FIT_STEPS_PER_LOBE;
    }
    double sr = 0.0, si = 0.0;
    cyrinx_coherent_fit_score(ewr, ewi, weights, n, pilot_every, best, &sr, &si);
    /* leave the observations de-sloped, as the released fit does */
    cyrinx_rotate_by_ramp(ewr, ewi, -best * (double)pilot_every, n);
    *slope_out = start + best;
    *cpe_out = atan2(si, sr);
}

/* The fit a decode uses, chosen by that decode's receiver. coherent == 0 is
 * the released fit through the macro above, so the released receiver's
 * arithmetic is unchanged. */
static void cyrinx_pilot_fit(int coherent, double *ewr, double *ewi, const double *weights, int n,
                             int pilot_every, double *slope_out, double *cpe_out) {
    if (coherent)
        cyrinx_fit_pilot_phase_coherent(ewr, ewi, weights, n, pilot_every, slope_out, cpe_out);
    else
        CYRINX_PILOT_PHASE_FIT(ewr, ewi, weights, n, pilot_every, slope_out, cpe_out);
}

/* A symbol's mean pilot residual with the outliers limited, for the clock-corrected receiver. A phone
 * speaker puts out almost nothing near 21 kHz, so a pilot there is noise divided by a near-zero channel and
 * its residual can reach thousands. In a plain mean one such tone makes every bin of the symbol untrusted,
 * and a frame whose other tones are sound is lost. A burst raises most pilots, and so the median, and still
 * counts nearly in full. A residual of 1 is that of a pilot that came out as zero: below that floor nothing
 * is limited. `ordered` is scratch space for n values. */
static double cyrinx_limited_mean_residual(const double *residual, int n, double *ordered) {
    memcpy(ordered, residual, (size_t)n * sizeof(double));
    qsort(ordered, (size_t)n, sizeof(double), cyrinx_compare_double);
    double limit =
        fmax(CYRINX_PILOT_RESIDUAL_LIMIT_MEDIANS * ordered[n / 2], CYRINX_PILOT_RESIDUAL_LIMIT_FLOOR);
    double sum = 0.0;
    for (int i = 0; i < n; ++i)
        sum += fmin(residual[i], limit);
    return sum / n;
}

/* Smooth residual power over nearby known pilots only. Replicate the endpoint
 * pilot at the band edges (numpy.pad(mode="edge") followed by an 11-tap
 * boxcar in the frozen replay prototype), so every output has the same window
 * mass and a frequency-uniform residual remains uniform. */
static void cyrinx_smooth_pilot_evm2(const double *pilot_evm2, int n, double *smoothed_evm2) {
    const int radius = CYRINX_BULK_RECEIVER_LOCAL_PILOT_WINDOW_V1 / 2;
    for (int i = 0; i < n; ++i) {
        double sum = 0.0;
        for (int offset = -radius; offset <= radius; ++offset) {
            int64_t candidate = (int64_t)i + (int64_t)offset;
            if (candidate < 0)
                candidate = 0;
            else if (candidate >= n)
                candidate = n - 1;
            sum += pilot_evm2[(int)candidate];
        }
        smoothed_evm2[i] = sum / (double)CYRINX_BULK_RECEIVER_LOCAL_PILOT_WINDOW_V1;
    }
}

/* Linearly interpolate the smoothed pilot reliability onto a used-bin
 * position. The last comb interval can end without a right-hand pilot; extend
 * the final estimate over that short edge interval. */
static double cyrinx_interpolate_pilot_evm2(const double *smoothed_evm2, int n_pilots, int pilot_every,
                                            int used_position) {
    int left = used_position / pilot_every;
    if (left >= n_pilots - 1)
        return smoothed_evm2[n_pilots - 1];
    double fraction = (double)(used_position - left * pilot_every) / (double)pilot_every;
    return smoothed_evm2[left] * (1.0 - fraction) + smoothed_evm2[left + 1] * fraction;
}

int cyrinx_bulk_get_receiver_contract_v1(cyrinx_bulk_receiver_contract_v1 *out, size_t out_size) {
    if (out == NULL || out_size != sizeof(*out))
        return -1;

    cyrinx_bulk_receiver_contract_v1 contract;
    memset(&contract, 0, sizeof(contract));
    contract.struct_size = (uint32_t)sizeof(contract);
    contract.abi_version = CYRINX_BULK_RECEIVER_CONTRACT_ABI_VERSION;
    contract.semantics_version = CYRINX_BULK_RECEIVER_SEMANTICS_VERSION;
    contract.reliability_estimator = CYRINX_BULK_RECEIVER_ESTIMATOR_KNOWN_PILOT_LOCAL_LINEAR_BOXCAR_V1;
    contract.local_pilot_window = CYRINX_BULK_RECEIVER_LOCAL_PILOT_WINDOW_V1;
    contract.edge_mode = CYRINX_BULK_RECEIVER_EDGE_REPLICATE;
    contract.global_weight_numerator = CYRINX_BULK_RECEIVER_GLOBAL_WEIGHT_NUMERATOR_V1;
    contract.local_weight_numerator = CYRINX_BULK_RECEIVER_LOCAL_WEIGHT_NUMERATOR_V1;
    contract.weight_denominator = CYRINX_BULK_RECEIVER_WEIGHT_DENOMINATOR_V1;
    contract.final_comb_mode = CYRINX_BULK_RECEIVER_FINAL_COMB_EXTEND_LAST;
    contract.snr_floor = CYRINX_BULK_RECEIVER_SNR_FLOOR_V1;
    contract.nonfinite_residual_ceiling = CYRINX_BULK_RECEIVER_NONFINITE_RESIDUAL_CEILING_V1;
    *out = contract;
    return 0;
}

int cyrinx_bulk_receiver_reliability_diagnostic_v1(const double *pilot_evm2, int n_pilots, int pilot_every,
                                                   const int *used_positions, size_t used_position_count,
                                                   double *smoothed_out, size_t smoothed_cap,
                                                   double *interpolated_out, size_t interpolation_cap) {
    if (pilot_evm2 == NULL || n_pilots < 1 || pilot_every <= 0 || smoothed_out == NULL ||
        smoothed_cap < (size_t)n_pilots || (size_t)n_pilots > SIZE_MAX / sizeof(double) ||
        (used_position_count == 0 &&
         (used_positions != NULL || interpolated_out != NULL || interpolation_cap != 0)) ||
        (used_position_count != 0 &&
         (used_positions == NULL || interpolated_out == NULL || interpolation_cap < used_position_count)) ||
        used_position_count > SIZE_MAX / sizeof(double)) {
        return -1;
    }
    for (int i = 0; i < n_pilots; ++i) {
        if (!isfinite(pilot_evm2[i]) || pilot_evm2[i] < 0.0)
            return -1;
    }
    for (size_t i = 0; i < used_position_count; ++i) {
        if (used_positions[i] < 0)
            return -1;
    }

    double *temporary_smoothed = (double *)malloc((size_t)n_pilots * sizeof(double));
    double *temporary_interpolated = NULL;
    if (used_position_count != 0)
        temporary_interpolated = (double *)malloc(used_position_count * sizeof(double));
    if (temporary_smoothed == NULL || (used_position_count != 0 && temporary_interpolated == NULL)) {
        free(temporary_smoothed);
        free(temporary_interpolated);
        return -1;
    }

    cyrinx_smooth_pilot_evm2(pilot_evm2, n_pilots, temporary_smoothed);
    for (size_t i = 0; i < used_position_count; ++i) {
        temporary_interpolated[i] =
            cyrinx_interpolate_pilot_evm2(temporary_smoothed, n_pilots, pilot_every, used_positions[i]);
    }
    memcpy(smoothed_out, temporary_smoothed, (size_t)n_pilots * sizeof(double));
    if (used_position_count != 0)
        memcpy(interpolated_out, temporary_interpolated, used_position_count * sizeof(double));
    free(temporary_smoothed);
    free(temporary_interpolated);
    return 0;
}

void cyrinx_detrng_init(cyrinx_detrng *r, uint64_t seed) {
    r->s = seed;
}

uint64_t cyrinx_detrng_u64(cyrinx_detrng *r) {
    r->s += CYRINX_SM64_GAMMA;
    uint64_t z = r->s;
    z = (z ^ (z >> 30)) * CYRINX_SM64_MIX1;
    z = (z ^ (z >> 27)) * CYRINX_SM64_MIX2;
    return z ^ (z >> 31);
}

uint64_t cyrinx_detrng_mod(cyrinx_detrng *r, uint64_t m) {
    return cyrinx_detrng_u64(r) % m;
}

void cyrinx_detrng_bits(cyrinx_detrng *r, uint8_t *out, size_t n) {
    for (size_t i = 0; i < n; ++i) {
        out[i] = (uint8_t)(cyrinx_detrng_u64(r) >> 63);
    }
}

void cyrinx_detrng_bytes(cyrinx_detrng *r, uint8_t *out, size_t n) {
    for (size_t i = 0; i < n; ++i) {
        out[i] = (uint8_t)((cyrinx_detrng_u64(r) >> 56) & 0xFF);
    }
}

void cyrinx_detrng_permutation(uint64_t seed, int64_t *out, size_t n) {
    if (out == NULL || n == 0) {
        return;
    }
    cyrinx_detrng r;
    cyrinx_detrng_init(&r, seed);
    for (size_t i = 0; i < n; ++i) {
        out[i] = (int64_t)i;
    }
    if (n < 2) {
        return;
    }
    /* for i in range(n-1, 0, -1): j = mod(i+1); swap(p[i], p[j]) */
    for (size_t i = n - 1; i >= 1; --i) {
        uint64_t j = cyrinx_detrng_mod(&r, (uint64_t)i + 1);
        int64_t tmp = out[i];
        out[i] = out[j];
        out[j] = tmp;
        if (i == 1) {
            break; /* size_t underflow guard (loop would wrap below 0) */
        }
    }
}

void cyrinx_prbs_bits(uint8_t *out, size_t n, uint64_t seed) {
    cyrinx_detrng r;
    cyrinx_detrng_init(&r, seed);
    cyrinx_detrng_bits(&r, out, n);
}

/* ---------------- CRC-32 (IEEE / zlib) ---------------- */
/* Reflected polynomial 0xEDB88320, init/xorout 0xFFFFFFFF. The table is built
 * once behind a C11 atomic lock because BulkPHY is Sendable and concurrent
 * first use must not race on mutable global state. */
static uint32_t g_crc32_table[256];
static atomic_bool g_crc32_ready = 0;
static atomic_flag g_crc32_init_lock = ATOMIC_FLAG_INIT;

static void cyrinx_crc32_init_table(void) {
    for (uint32_t i = 0; i < 256; ++i) {
        uint32_t c = i;
        for (int k = 0; k < 8; ++k) {
            c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        }
        g_crc32_table[i] = c;
    }
}

static void cyrinx_crc32_ensure_table(void) {
    if (atomic_load_explicit(&g_crc32_ready, memory_order_acquire)) {
        return;
    }
    while (atomic_flag_test_and_set_explicit(&g_crc32_init_lock, memory_order_acquire)) {
    }
    if (!atomic_load_explicit(&g_crc32_ready, memory_order_relaxed)) {
        cyrinx_crc32_init_table();
        atomic_store_explicit(&g_crc32_ready, 1, memory_order_release);
    }
    atomic_flag_clear_explicit(&g_crc32_init_lock, memory_order_release);
}

uint32_t cyrinx_bulk_crc32(const uint8_t *data, size_t len) {
    cyrinx_crc32_ensure_table();
    uint32_t crc = 0xFFFFFFFFu;
    for (size_t i = 0; i < len; ++i) {
        crc = g_crc32_table[(crc ^ data[i]) & 0xFFu] ^ (crc >> 8);
    }
    return crc ^ 0xFFFFFFFFu;
}

/* ---------------- Convolutional code K=7 (171,133) ---------------- */
/* modem.py: G0 = 0o171 (121), G1 = 0o133 (91); reg = (bit << 6) | state(6 bits).
 * NB: Python 0o171 == C 0171 (decimal 121); 0o133 == C 0133 (decimal 91). */

static uint8_t cyrinx_parity7(uint32_t v) {
    /* parity of the low 7 bits */
    v &= 0x7Fu;
    v ^= v >> 4;
    v ^= v >> 2;
    v ^= v >> 1;
    return (uint8_t)(v & 1u);
}

size_t cyrinx_conv_encode(const uint8_t *bits, size_t n, uint8_t *out) {
    uint32_t s = 0;
    size_t o = 0;
    for (size_t i = 0; i < n + 6; ++i) {
        uint32_t b = (i < n) ? (bits[i] & 1u) : 0u; /* 6 zero tail bits */
        uint32_t reg = (b << 6) | s;
        out[o++] = cyrinx_parity7(reg & CYRINX_CONV_G0);
        out[o++] = cyrinx_parity7(reg & CYRINX_CONV_G1);
        s = reg >> 1;
    }
    return o;
}

/* ---------------- Puncture ---------------- */
/* modem.py PUNCTURE table. */
static const uint8_t kPat12[] = {1, 1};
static const uint8_t kPat23[] = {1, 1, 0, 1};
static const uint8_t kPat34[] = {1, 1, 0, 1, 1, 0};
static const uint8_t kPat56[] = {1, 1, 0, 1, 1, 0, 0, 1, 1, 0};

size_t cyrinx_puncture_pattern(const char *rate, const uint8_t **out_pattern) {
    if (strcmp(rate, "1/2") == 0) {
        *out_pattern = kPat12;
        return sizeof(kPat12);
    }
    if (strcmp(rate, "2/3") == 0) {
        *out_pattern = kPat23;
        return sizeof(kPat23);
    }
    if (strcmp(rate, "3/4") == 0) {
        *out_pattern = kPat34;
        return sizeof(kPat34);
    }
    if (strcmp(rate, "5/6") == 0) {
        *out_pattern = kPat56;
        return sizeof(kPat56);
    }
    *out_pattern = NULL;
    return 0;
}

size_t cyrinx_puncture(const uint8_t *coded, size_t n, const uint8_t *pattern, size_t p, uint8_t *out) {
    size_t kept = 0;
    for (size_t i = 0; i < n; ++i) {
        if (pattern[i % p]) {
            out[kept++] = coded[i];
        }
    }
    return kept;
}

/* ---------------- Gray-coded QAM ---------------- */
/* modem.py: _QAM_NORM = {1:1, 2:sqrt2, 4:sqrt10, 6:sqrt42, 8:sqrt170}. */
static double cyrinx_qam_norm(int nbits) {
    switch (nbits) {
    case 1:
        return 1.0;
    case 2:
        return sqrt(2.0);
    case 4:
        return sqrt(10.0);
    case 6:
        return sqrt(42.0);
    case 8:
        return sqrt(170.0);
    default:
        return 1.0;
    }
}

/* One Gray-coded PAM axis: integer g (na bits) -> level (2*order[g]-(L-1)),
 * where order is the inverse Gray permutation (order[gray[k]] = k). */
static double cyrinx_pam_level(uint32_t g, int na) {
    int L = 1 << na;
    /* order[gray] = k  ==>  for our g we need k with gray[k] == g. */
    int order_g = 0;
    for (int k = 0; k < L; ++k) {
        if ((uint32_t)(k ^ (k >> 1)) == g) {
            order_g = k;
            break;
        }
    }
    return (double)(2 * order_g - (L - 1));
}

void cyrinx_qam_map(const uint8_t *bits, int nbits, double *out_re, double *out_im) {
    if (nbits == 1) {
        *out_re = 1.0 - 2.0 * (bits[0] & 1u); /* BPSK */
        *out_im = 0.0;
        return;
    }
    int na = nbits / 2;
    uint32_t gi = 0, gq = 0;
    for (int b = 0; b < na; ++b) { /* MSB first */
        gi = (gi << 1) | (bits[b] & 1u);
        gq = (gq << 1) | (bits[na + b] & 1u);
    }
    double norm = cyrinx_qam_norm(nbits);
    *out_re = cyrinx_pam_level(gi, na) / norm;
    *out_im = cyrinx_pam_level(gq, na) / norm;
}

/* ---------------- Frame geometry ---------------- */
static int cyrinx_rate_fraction(const char *rate, int64_t *numerator, int64_t *denominator) {
    if (rate == NULL) {
        return -1;
    }
    if (strcmp(rate, "1/2") == 0) {
        *numerator = 1;
        *denominator = 2;
        return 0;
    }
    if (strcmp(rate, "2/3") == 0) {
        *numerator = 2;
        *denominator = 3;
        return 0;
    }
    if (strcmp(rate, "3/4") == 0) {
        *numerator = 3;
        *denominator = 4;
        return 0;
    }
    if (strcmp(rate, "5/6") == 0) {
        *numerator = 5;
        *denominator = 6;
        return 0;
    }
    return -1;
}

static int cyrinx_checked_mul_nonnegative_i64(int64_t lhs, int64_t rhs, int64_t *out) {
    if (lhs < 0 || rhs < 0 || (lhs != 0 && rhs > INT64_MAX / lhs)) {
        return -1;
    }
    *out = lhs * rhs;
    return 0;
}

static int cyrinx_is_supported_bits_per_bin(int bits_per_bin) {
    return bits_per_bin == 1 || bits_per_bin == 2 || bits_per_bin == 4 || bits_per_bin == 6 ||
           bits_per_bin == 8;
}

int cyrinx_bulk_compute_geometry(const cyrinx_bulk_config *cfg, cyrinx_bulk_geometry *out) {
    if (cfg == NULL || out == NULL) {
        return -1;
    }

    int64_t rate_numerator = 0;
    int64_t rate_denominator = 0;
    if (cyrinx_rate_fraction(cfg->rate, &rate_numerator, &rate_denominator) != 0 || cfg->sr <= 0 ||
        cfg->nfft < 2 || (cfg->nfft & 1) != 0 || cfg->cp < 0 || cfg->cp > cfg->nfft ||
        cfg->pilot_every <= 0 || !cyrinx_is_supported_bits_per_bin(cfg->bits_per_bin) || cfg->n_sym <= 0 ||
        !isfinite(cfg->f_lo) || !isfinite(cfg->f_hi) || !isfinite(cfg->amp) || cfg->amp <= 0.0 ||
        cfg->amp > 1.0 || !isfinite(cfg->clip_sigma) || cfg->clip_sigma <= 0.0 || cfg->clip_sigma > 10.0 ||
        !isfinite(cfg->chirp_f0) || !isfinite(cfg->chirp_f1) || cfg->chirp_f0 < 0.0 || cfg->chirp_f1 < 0.0) {
        return -1;
    }

    double nyquist = (double)cfg->sr / 2.0;
    if (cfg->f_lo < 0.0 || cfg->f_lo >= cfg->f_hi || cfg->f_hi > nyquist) {
        return -1;
    }
    double chirp_f0 = cfg->chirp_f0 > 0.0 ? cfg->chirp_f0 : CYRINX_BULK_CHIRP_F0;
    double chirp_f1 = cfg->chirp_f1 > 0.0 ? cfg->chirp_f1 : CYRINX_BULK_CHIRP_F1;
    if (chirp_f0 < 0.0 || chirp_f0 >= chirp_f1 || chirp_f1 > nyquist) {
        return -1;
    }

    double bin_hz = (double)cfg->sr / (double)cfg->nfft;
    int bin_lo = (int)ceil(cfg->f_lo / bin_hz);
    int bin_hi = (int)floor(cfg->f_hi / bin_hz);
    /* DC and Nyquist are self-conjugate in a real FFT and therefore cannot
     * carry the complex QAM/pilot values used by this modem. */
    if (bin_lo <= 0 || bin_hi >= cfg->nfft / 2) {
        return -1;
    }
    int64_t n_used = (int64_t)bin_hi - (int64_t)bin_lo + 1;
    if (n_used <= 0 || n_used > INT_MAX) {
        return -1;
    }
    /* pilots at used[::pilot_every] */
    int64_t n_pilots = (n_used + (int64_t)cfg->pilot_every - 1) / (int64_t)cfg->pilot_every;
    int64_t n_data_bins = n_used - n_pilots;
    if (n_pilots < 2 || n_pilots > INT_MAX || n_data_bins < 1 || n_data_bins > INT_MAX) {
        return -1;
    }

    int64_t bits_per_sym = 0;
    int64_t cap = 0;
    int64_t rated_capacity = 0;
    if (cyrinx_checked_mul_nonnegative_i64(n_data_bins, cfg->bits_per_bin, &bits_per_sym) != 0 ||
        bits_per_sym > INT_MAX || cyrinx_checked_mul_nonnegative_i64(bits_per_sym, cfg->n_sym, &cap) != 0 ||
        cap > INT_MAX || cyrinx_checked_mul_nonnegative_i64(cap, rate_numerator, &rated_capacity) != 0) {
        return -1;
    }
    int64_t info = rated_capacity / rate_denominator - 6;
    int64_t block_bits = (CYRINX_BULK_CRC_BLOCK + 4) * 8;
    int64_t n_blocks = info / block_bits;
    int64_t payload_bytes = 0;
    int64_t coded_bits = 0;
    if (info <= 0 || info > INT_MAX || n_blocks < 1 || n_blocks > INT_MAX ||
        cyrinx_checked_mul_nonnegative_i64(n_blocks, CYRINX_BULK_CRC_BLOCK, &payload_bytes) != 0 ||
        payload_bytes > INT_MAX || cyrinx_checked_mul_nonnegative_i64(info + 6, 2, &coded_bits) != 0 ||
        coded_bits > INT_MAX) {
        return -1;
    }

    int64_t symbol_samples = (int64_t)cfg->nfft + cfg->cp;
    int64_t frame_body_samples = 0;
    if (symbol_samples > INT_MAX ||
        cyrinx_checked_mul_nonnegative_i64((int64_t)cfg->n_sym + 2, symbol_samples, &frame_body_samples) !=
            0 ||
        frame_body_samples > INT_MAX - CYRINX_BULK_CHIRP_LEN - CYRINX_BULK_GUARD) {
        return -1;
    }
    int64_t frame_samples = CYRINX_BULK_CHIRP_LEN + CYRINX_BULK_GUARD + frame_body_samples;

    cyrinx_bulk_geometry geometry;
    geometry.bin_lo = bin_lo;
    geometry.bin_hi = bin_hi;
    geometry.n_used = (int)n_used;
    geometry.n_pilots = (int)n_pilots;
    geometry.n_data_bins = (int)n_data_bins;
    geometry.bits_per_sym = (int)bits_per_sym;
    geometry.cap = (int)cap;
    geometry.info_bits = (int)info;
    geometry.n_blocks = (int)n_blocks;
    geometry.payload_bytes = (int)payload_bytes;
    geometry.frame_samples = (int)frame_samples;
    *out = geometry;
    return 0;
}

/* ---------------- TX helpers ---------------- */
/* modem.py:make_chirp — linear chirp f0..f1 with 128-sample raised-cosine ramps. */
static void cyrinx_make_chirp(double *out, int n, double sr, double f0, double f1) {
    double T = (double)n / sr;
    int r = 128;
    for (int i = 0; i < n; ++i) {
        double t = (double)i / sr;
        double ph = 2.0 * CYRINX_PI * (f0 * t + 0.5 * (f1 - f0) * t * t / T);
        double w = sin(ph);
        double env = 1.0;
        if (i < r) {
            env = 0.5 - 0.5 * cos(CYRINX_PI * (double)i / (double)r);
        } else if (i >= n - r) {
            int j = n - 1 - i; /* mirror of the leading ramp */
            env = 0.5 - 0.5 * cos(CYRINX_PI * (double)j / (double)r);
        }
        out[i] = w * env;
    }
}

/* QPSK unit symbols from a DetRng phase stream (pilots / sync). */
static void cyrinx_phase_symbols(uint64_t seed, int n, double *re, double *im) {
    cyrinx_detrng r;
    cyrinx_detrng_init(&r, seed);
    for (int i = 0; i < n; ++i) {
        uint64_t ph = cyrinx_detrng_mod(&r, 4);
        double theta = CYRINX_PI / 4.0 + CYRINX_PI / 2.0 * (double)ph;
        re[i] = cos(theta);
        im[i] = sin(theta);
    }
}

/* OFDM symbol: place freq values on used bins, irfft, prepend CP. Writes
 * (cp+nfft) real samples to `out`. */
static void cyrinx_ofdm_mod_symbol(cyrinx_irfft_plan *plan, int nfft, int cp, int bin_lo, int n_used,
                                   const double *fv_re, const double *fv_im, double *spec_re, double *spec_im,
                                   double *tbuf, double *out) {
    int half = nfft / 2 + 1;
    memset(spec_re, 0, (size_t)half * sizeof(double));
    memset(spec_im, 0, (size_t)half * sizeof(double));
    for (int k = 0; k < n_used; ++k) {
        spec_re[bin_lo + k] = fv_re[k];
        spec_im[bin_lo + k] = fv_im[k];
    }
    cyrinx_irfft(plan, spec_re, spec_im, tbuf);
    for (int i = 0; i < cp; ++i) {
        out[i] = tbuf[nfft - cp + i]; /* cyclic prefix */
    }
    memcpy(out + cp, tbuf, (size_t)nfft * sizeof(double));
}

/* ---------------- Payload scrambler ----------------
 * Mode CYRINX_PAYLOAD_SCRAMBLER_FRAMED_BITS_V1 XORs the framed bits, which are
 * each block's 256 payload bytes followed by its four CRC bytes unpacked most
 * significant bit first, with one mask. Mask bit i is the high bit of the i-th
 * SplitMix64 output from CYRINX_PAYLOAD_SCRAMBLER_V1_SEED. The mask starts at
 * bit zero of the frame and runs across CRCs and block boundaries without a
 * reset. The seed-7 information padding after the framed bits is not masked.
 * XOR is its own inverse, so the receiver calls the same function. */
bool cyrinx_internal_payload_scrambler_supported(uint32_t payload_scrambler) {
    return payload_scrambler == CYRINX_PAYLOAD_SCRAMBLER_NONE ||
           payload_scrambler == CYRINX_PAYLOAD_SCRAMBLER_FRAMED_BITS_V1;
}

static void cyrinx_scramble_framed_bits(uint32_t payload_scrambler, uint8_t *bits, size_t n) {
    if (payload_scrambler != CYRINX_PAYLOAD_SCRAMBLER_FRAMED_BITS_V1) {
        return;
    }
    cyrinx_detrng r;
    cyrinx_detrng_init(&r, CYRINX_PAYLOAD_SCRAMBLER_V1_SEED);
    for (size_t i = 0; i < n; ++i) {
        bits[i] ^= (uint8_t)(cyrinx_detrng_u64(&r) >> 63);
    }
}

long cyrinx_bulk_modulate(const cyrinx_bulk_config *cfg, const uint8_t *payload, size_t payload_len,
                          float *wave_out, size_t wave_cap, double *data_freq_out) {
    return cyrinx_internal_bulk_modulate(cfg, CYRINX_PAYLOAD_SCRAMBLER_NONE, payload, payload_len, wave_out,
                                         wave_cap, data_freq_out);
}

long cyrinx_internal_bulk_modulate(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                   const uint8_t *payload, size_t payload_len, float *wave_out,
                                   size_t wave_cap, double *data_freq_out) {
    if (!cyrinx_internal_payload_scrambler_supported(payload_scrambler)) {
        return -1;
    }
    cyrinx_bulk_geometry g;
    if (cyrinx_bulk_compute_geometry(cfg, &g) != 0) {
        return -1;
    }
    if (payload == NULL || wave_out == NULL || payload_len != (size_t)g.payload_bytes ||
        (size_t)g.frame_samples > wave_cap) {
        return -1;
    }
    const int nfft = cfg->nfft, cp = cfg->cp, sym = nfft + cp;
    const int n_used = g.n_used, cap = g.cap;

    /* ---- work buffers, all requested before any is used ---- */
    const int half = nfft / 2 + 1;
    const int total_syms = 2 + cfg->n_sym;
    const size_t coded_len = (size_t)(2 * (g.info_bits + 6)); /* the encoder adds six tail bits */
    long written = -1;                                        /* samples, or -1 */
    uint8_t *bits = (uint8_t *)malloc((size_t)g.info_bits + 16);
    uint8_t *coded = (uint8_t *)malloc(coded_len + 16);
    uint8_t *punc = (uint8_t *)malloc(coded_len + 16);
    uint8_t *filled = (uint8_t *)malloc((size_t)cap + 16);
    int64_t *perm = (int64_t *)malloc((size_t)cap * sizeof(int64_t));
    uint8_t *inter = (uint8_t *)malloc((size_t)cap);
    double *pilot_re = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    double *pilot_im = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    cyrinx_irfft_plan *plan = cyrinx_irfft_create(nfft);
    double *spec_re = (double *)malloc((size_t)half * sizeof(double));
    double *spec_im = (double *)malloc((size_t)half * sizeof(double));
    double *tbuf = (double *)malloc((size_t)nfft * sizeof(double));
    double *fv_re = (double *)malloc((size_t)n_used * sizeof(double));
    double *fv_im = (double *)malloc((size_t)n_used * sizeof(double));
    double *x = (double *)malloc((size_t)total_syms * (size_t)sym * sizeof(double));
    double *sync_re = (double *)malloc((size_t)n_used * sizeof(double));
    double *sync_im = (double *)malloc((size_t)n_used * sizeof(double));
    double *chirp = (double *)malloc((size_t)CYRINX_BULK_CHIRP_LEN * sizeof(double));
    if (bits == NULL || coded == NULL || punc == NULL || filled == NULL || perm == NULL || inter == NULL ||
        pilot_re == NULL || pilot_im == NULL || plan == NULL || spec_re == NULL || spec_im == NULL ||
        tbuf == NULL || fv_re == NULL || fv_im == NULL || x == NULL || sync_re == NULL || sync_im == NULL ||
        chirp == NULL)
        goto release;

    /* ---- bits: blocks + CRC -> stream -> info bits (+ seed-7 pad) ---- */
    int stream_bytes = g.n_blocks * (CYRINX_BULK_CRC_BLOCK + 4);
    int nbit = 0;
    for (int blk = 0; blk < g.n_blocks; ++blk) {
        const uint8_t *src = payload + blk * CYRINX_BULK_CRC_BLOCK;
        uint32_t crc = cyrinx_bulk_crc32(src, CYRINX_BULK_CRC_BLOCK);
        uint8_t framed[CYRINX_BULK_CRC_BLOCK + 4];
        memcpy(framed, src, CYRINX_BULK_CRC_BLOCK);
        framed[CYRINX_BULK_CRC_BLOCK + 0] = (uint8_t)((crc >> 24) & 0xFF);
        framed[CYRINX_BULK_CRC_BLOCK + 1] = (uint8_t)((crc >> 16) & 0xFF);
        framed[CYRINX_BULK_CRC_BLOCK + 2] = (uint8_t)((crc >> 8) & 0xFF);
        framed[CYRINX_BULK_CRC_BLOCK + 3] = (uint8_t)(crc & 0xFF);
        for (int b = 0; b < CYRINX_BULK_CRC_BLOCK + 4; ++b) {
            for (int k = 7; k >= 0; --k) { /* unpackbits: MSB first */
                bits[nbit++] = (framed[b] >> k) & 1u;
            }
        }
    }
    (void)stream_bytes;
    cyrinx_scramble_framed_bits(payload_scrambler, bits, (size_t)nbit);
    if (nbit < g.info_bits) {
        cyrinx_prbs_bits(bits + nbit, (size_t)(g.info_bits - nbit), 7);
        nbit = g.info_bits;
    }

    /* ---- conv encode + puncture + seed-8 capacity fill ---- */
    size_t coded_n = cyrinx_conv_encode(bits, (size_t)g.info_bits, coded);
    const uint8_t *pat = NULL;
    size_t patlen = cyrinx_puncture_pattern(cfg->rate, &pat);
    size_t punc_n = cyrinx_puncture(coded, coded_n, pat, patlen, punc);
    memcpy(filled, punc, punc_n < (size_t)cap ? punc_n : (size_t)cap);
    if (punc_n < (size_t)cap) {
        cyrinx_prbs_bits(filled + punc_n, (size_t)cap - punc_n, 8);
    }

    /* ---- interleave: inter[perm[i]] = filled[i] ---- */
    cyrinx_detrng_permutation(0x1EAF, perm, (size_t)cap);
    for (int i = 0; i < cap; ++i) {
        inter[perm[i]] = filled[i];
    }

    /* ---- pilots and pilot positions within `used` ---- */
    cyrinx_phase_symbols(0xBEEF, g.n_pilots, pilot_re, pilot_im);
    /* used position is a pilot iff (position % pilot_every) == 0 */

    /* ---- 2 sync symbols ---- */
    for (int w = 0; w < 2; ++w) {
        cyrinx_phase_symbols(0x5EED + (uint64_t)w, n_used, sync_re, sync_im);
        cyrinx_ofdm_mod_symbol(plan, nfft, cp, g.bin_lo, n_used, sync_re, sync_im, spec_re, spec_im, tbuf,
                               x + (size_t)w * sym);
    }

    /* ---- data symbols ---- */
    int pos = 0; /* bit cursor into `inter` */
    for (int s = 0; s < cfg->n_sym; ++s) {
        memset(fv_re, 0, (size_t)n_used * sizeof(double));
        memset(fv_im, 0, (size_t)n_used * sizeof(double));
        int pilot_i = 0;
        for (int k = 0; k < n_used; ++k) {
            if (k % cfg->pilot_every == 0) { /* pilot position */
                fv_re[k] = pilot_re[pilot_i];
                fv_im[k] = pilot_im[pilot_i];
                pilot_i++;
            } else { /* data bin */
                double re, im;
                cyrinx_qam_map(inter + pos, cfg->bits_per_bin, &re, &im);
                pos += cfg->bits_per_bin;
                fv_re[k] = re;
                fv_im[k] = im;
            }
        }
        if (data_freq_out) {
            for (int k = 0; k < n_used; ++k) {
                data_freq_out[((size_t)s * n_used + k) * 2 + 0] = fv_re[k];
                data_freq_out[((size_t)s * n_used + k) * 2 + 1] = fv_im[k];
            }
        }
        cyrinx_ofdm_mod_symbol(plan, nfft, cp, g.bin_lo, n_used, fv_re, fv_im, spec_re, spec_im, tbuf,
                               x + (size_t)(2 + s) * sym);
    }

    /* ---- normalize: clip to clip_sigma*std, then scale peak to amp ---- */
    int xn = total_syms * sym;
    double mean = 0.0;
    for (int i = 0; i < xn; ++i) {
        mean += x[i];
    }
    mean /= xn;
    double var = 0.0;
    for (int i = 0; i < xn; ++i) {
        double d = x[i] - mean;
        var += d * d;
    }
    double sigma = sqrt(var / xn); /* population std (ddof=0) */
    double lim = cfg->clip_sigma * sigma;
    double peak = 0.0;
    for (int i = 0; i < xn; ++i) {
        if (x[i] > lim)
            x[i] = lim;
        else if (x[i] < -lim)
            x[i] = -lim;
        double a = fabs(x[i]);
        if (a > peak)
            peak = a;
    }
    double scale = (peak > 0.0) ? (cfg->amp / peak) : 0.0;

    /* ---- assemble wave: chirp*amp, GUARD zeros, normalized x ---- */
    double cf0 = cfg->chirp_f0 > 0 ? cfg->chirp_f0 : CYRINX_BULK_CHIRP_F0;
    double cf1 = cfg->chirp_f1 > 0 ? cfg->chirp_f1 : CYRINX_BULK_CHIRP_F1;
    cyrinx_make_chirp(chirp, CYRINX_BULK_CHIRP_LEN, (double)cfg->sr, cf0, cf1);
    long w = 0;
    for (int i = 0; i < CYRINX_BULK_CHIRP_LEN; ++i) {
        wave_out[w++] = (float)(chirp[i] * cfg->amp);
    }
    for (int i = 0; i < CYRINX_BULK_GUARD; ++i) {
        wave_out[w++] = 0.0f;
    }
    for (int i = 0; i < xn; ++i) {
        wave_out[w++] = (float)(x[i] * scale);
    }
    written = w;

release:
    free(bits);
    free(coded);
    free(punc);
    free(filled);
    free(perm);
    free(inter);
    free(pilot_re);
    free(pilot_im);
    free(spec_re);
    free(spec_im);
    free(tbuf);
    free(fv_re);
    free(fv_im);
    free(x);
    free(sync_re);
    free(sync_im);
    free(chirp);
    cyrinx_irfft_destroy(plan);
    return written;
}

/* ================= RX ================= */
/* Reference: modem.py:demodulate_frame (single-mic, track_alpha=0 path). */

/* The amplitude levels of one axis of the constellation, lowest first. */
#define CYRINX_QAM_MAX_LEVELS 16 /* 256-QAM */
static void cyrinx_qam_levels(int nbits, double levels[CYRINX_QAM_MAX_LEVELS]) {
    int count = 1 << (nbits / 2);
    double norm = cyrinx_qam_norm(nbits);
    for (int k = 0; k < count; ++k)
        levels[k] = (double)(2 * k - (count - 1)) / norm;
}

/* Max-log QAM LLRs (log P0/P1) for one symbol with noise var n0. `levels` is
 * from cyrinx_qam_levels for the same nbits. Writes nbits values.
 * modem.py:qam_llr. */
static void cyrinx_qam_llr(const double *levels, double zre, double zim, int nbits, double n0, double *out) {
    /* Erasures are safer than allowing a nonfinite observation or variance to
     * inject NaNs (or accidental high confidence) into Viterbi path metrics. */
    if (!isfinite(zre) || !isfinite(zim) || !isfinite(n0)) {
        for (int i = 0; i < nbits; ++i)
            out[i] = 0.0;
        return;
    }
    double inv = 1.0 / (n0 > 1e-9 ? n0 : 1e-9);
    if (nbits == 1) {
        double llr = 4.0 * zre * inv; /* BPSK */
        out[0] = isfinite(llr) ? llr : 0.0;
        return;
    }
    int na = nbits / 2;
    int L = 1 << na;
    for (int axis = 0; axis < 2; ++axis) {
        double y = (axis == 0) ? zre : zim;
        double d2[CYRINX_QAM_MAX_LEVELS];
        for (int k = 0; k < L; ++k) {
            double d = y - levels[k];
            d2[k] = d * d;
        }
        for (int bit = 0; bit < na; ++bit) {
            double nearest[2] = {1e300, 1e300}; /* by the bit's value at that level */
            for (int k = 0; k < L; ++k) {
                int value = ((k ^ (k >> 1)) >> (na - 1 - bit)) & 1;
                if (d2[k] < nearest[value])
                    nearest[value] = d2[k];
            }
            double llr = (nearest[1] - nearest[0]) * inv;
            out[axis * na + bit] = isfinite(llr) ? llr : 0.0;
        }
    }
}

/* Soft Viterbi for the K=7 (171,133) code. llr0/llr1: per-step LLRs (log P0/P1)
 * for the two coded bits. Writes n_info decoded bits. modem.py:viterbi_decode.
 *
 * States 2i and 2i+1 are the only predecessors of states i (input bit 0) and
 * i + 32 (input bit 1). Both generators have their first and last taps set, so
 * within that group of four the branch metrics are +t, -t, -t, +t, where t is
 * the metric of the branch from 2i on a 0. The decision stored per state is
 * which predecessor won; the input bit is the state's own top bit. A tie goes
 * to the odd predecessor, matching argsort in the reference. Returns 0, or -1
 * on allocation failure. */
static int cyrinx_viterbi(const double *llr0, const double *llr1, int n, int n_info, uint8_t *out) {
    double sign0[32], sign1[32];
    for (int i = 0; i < 32; ++i) {
        sign0[i] = cyrinx_parity7((uint32_t)(2 * i) & CYRINX_CONV_G0) ? -0.5 : 0.5;
        sign1[i] = cyrinx_parity7((uint32_t)(2 * i) & CYRINX_CONV_G1) ? -0.5 : 0.5;
    }
    uint64_t *odd_won = (uint64_t *)malloc((size_t)n * sizeof(uint64_t)); /* bit = state */
    if (odd_won == NULL)
        return -1;
    double metric[64], next[64];
    /* The encoder starts in state 0. The others start far behind any path from it. */
    for (int s = 0; s < 64; ++s)
        metric[s] = -1e12;
    metric[0] = 0.0;
    for (int i = 0; i < n; ++i) {
        double l0 = llr0[i], l1 = llr1[i];
        double from_even0[32], from_odd0[32], from_even1[32], from_odd1[32];
        for (int k = 0; k < 32; ++k) {
            double t = sign0[k] * l0 + sign1[k] * l1;
            from_even0[k] = metric[2 * k] + t;
            from_odd0[k] = metric[2 * k + 1] - t;
            from_even1[k] = metric[2 * k] - t;
            from_odd1[k] = metric[2 * k + 1] + t;
        }
        uint64_t decisions = 0;
        for (int k = 0; k < 32; ++k) {
            int odd0 = from_odd0[k] >= from_even0[k];
            int odd1 = from_odd1[k] >= from_even1[k];
            next[k] = odd0 ? from_odd0[k] : from_even0[k];
            next[k + 32] = odd1 ? from_odd1[k] : from_even1[k];
            decisions |= (uint64_t)odd0 << k | (uint64_t)odd1 << (k + 32);
        }
        odd_won[i] = decisions;
        memcpy(metric, next, sizeof(metric));
    }
    /* traceback from state 0 (zero-terminated) */
    uint32_t s = 0;
    for (int i = n - 1; i >= 0; --i) {
        if (i < n_info)
            out[i] = (uint8_t)(s >> 5);
        s = ((s & 31u) << 1) | (uint32_t)((odd_won[i] >> s) & 1u);
    }
    free(odd_won);
    return 0;
}

/* Cross-correlation matched filter (np.correlate valid): returns argmax |sum
 * sig[i+k]*ref[k]| over i in [start, sig_len-ref_len], earliest lag on a tie.
 * Direct evaluation: ref_len multiply-adds per lag. This is the definition the
 * FFT path below must agree with. */
static int cyrinx_matched_filter_direct(const double *sig, int sig_len, const double *ref, int ref_len,
                                        int start) {
    int best_i = start;
    double best = -1.0;
    for (int i = start; i + ref_len <= sig_len; ++i) {
        double acc = 0.0;
        for (int k = 0; k < ref_len; ++k)
            acc += sig[i + k] * ref[k];
        double a = fabs(acc);
        if (a > best && isfinite(a)) {
            best = a;
            best_i = i;
        }
    }
    return best_i;
}

/* Below this many multiply-adds the direct loop is cheaper than planning FFTs. */
#define CYRINX_MF_DIRECT_MAX_WORK 500000.0
/* A lag is re-evaluated exactly when its FFT estimate is within this fraction of
 * sqrt(ref energy * block energy) of the best estimate. Double-precision FFT
 * correlation error is orders of magnitude below it. */
#define CYRINX_MF_TIE_TOLERANCE 1e-9
/* More near-ties than this means a degenerate input (e.g. a constant); the
 * direct loop then decides, so the answer never depends on FFT rounding. */
#define CYRINX_MF_MAX_CANDIDATES 64

/* |correlation| of ref with sig at one lag, evaluated exactly. */
static double cyrinx_correlation_at(const double *sig, const double *ref, int ref_len, int lag) {
    double acc = 0.0;
    const double *s = sig + lag;
    for (int k = 0; k < ref_len; ++k)
        acc += s[k] * ref[k];
    return fabs(acc);
}

#define CYRINX_NO_MEMORY (-2) /* from the helpers below: a request for memory was refused */

/* Estimates of |correlation| at lags start .. start + n_lags - 1 by block FFT
 * cross-correlation, into est[n_lags]. *tol_out bounds their error: a lag
 * whose exact value could reach some level v has an estimate of at least
 * v - tol. Returns 0, or 1 for an all-zero input (every estimate 0). est is not
 * usable after -1, for a non-finite sample, or CYRINX_NO_MEMORY. */
static int cyrinx_correlation_estimates(const double *sig, int sig_len, const double *ref, int ref_len,
                                        int start, int n_lags, double *est, double *tol_out) {
    /* Blocks of four reference lengths, or one block when all the lags fit in a smaller one. */
    int64_t whole = (int64_t)ref_len + n_lags - 1;
    int nfft = 2;
    while (nfft < 4 * ref_len && nfft < whole)
        nfft <<= 1;
    int half = nfft / 2 + 1;
    int block_lags = nfft - ref_len + 1; /* lags per block that do not wrap */

    cyrinx_rfft_plan *fwd = cyrinx_rfft_create(nfft);
    cyrinx_irfft_plan *inv = cyrinx_irfft_create(nfft);
    double *tbuf = (double *)malloc((size_t)nfft * sizeof(double));
    double *ref_re = (double *)malloc((size_t)half * sizeof(double));
    double *ref_im = (double *)malloc((size_t)half * sizeof(double));
    double *x_re = (double *)malloc((size_t)half * sizeof(double));
    double *x_im = (double *)malloc((size_t)half * sizeof(double));
    int result = CYRINX_NO_MEMORY;
    if (fwd && inv && tbuf && ref_re && ref_im && x_re && x_im) {
        result = -1;
        double ref_energy = 0.0;
        memset(tbuf, 0, (size_t)nfft * sizeof(double));
        for (int k = 0; k < ref_len; ++k) {
            tbuf[k] = ref[k];
            ref_energy += ref[k] * ref[k];
        }
        cyrinx_rfft(fwd, tbuf, ref_re, ref_im);

        double max_block_energy = 0.0;
        int finite = 1; /* a NaN or infinite sample poisons a whole FFT block */
        for (int lag0 = 0; lag0 < n_lags; lag0 += block_lags) {
            int avail = sig_len - (start + lag0);
            int take = avail < nfft ? avail : nfft;
            double energy = 0.0;
            for (int j = 0; j < take; ++j) {
                double v = sig[start + lag0 + j];
                tbuf[j] = v;
                energy += v * v;
            }
            if (take < nfft)
                memset(tbuf + take, 0, (size_t)(nfft - take) * sizeof(double));
            if (!isfinite(energy)) {
                finite = 0;
                break;
            }
            int n_here = n_lags - lag0 < block_lags ? n_lags - lag0 : block_lags;
            if (energy == 0.0) { /* silence, or samples whose squares underflow */
                int silent = 1;
                for (int j = 0; j < take && silent; ++j)
                    silent = tbuf[j] == 0.0;
                if (silent) {
                    memset(est + lag0, 0, (size_t)n_here * sizeof(double));
                    continue;
                }
            }
            if (energy > max_block_energy)
                max_block_energy = energy;
            cyrinx_rfft(fwd, tbuf, x_re, x_im);
            for (int b = 0; b < half; ++b) { /* X * conj(R) */
                double re = x_re[b] * ref_re[b] + x_im[b] * ref_im[b];
                double im = x_im[b] * ref_re[b] - x_re[b] * ref_im[b];
                x_re[b] = re;
                x_im[b] = im;
            }
            cyrinx_irfft(inv, x_re, x_im, tbuf);
            for (int j = 0; j < n_here; ++j)
                est[lag0 + j] = fabs(tbuf[j]);
        }
        if (finite) {
            *tol_out = CYRINX_MF_TIE_TOLERANCE * sqrt(ref_energy * max_block_energy);
            result = max_block_energy == 0.0 ? 1 : 0;
        }
    }
    cyrinx_rfft_destroy(fwd);
    cyrinx_irfft_destroy(inv);
    free(tbuf);
    free(ref_re);
    free(ref_im);
    free(x_re);
    free(x_im);
    return result;
}

/* Same result as cyrinx_matched_filter_direct, computed by block FFT
 * cross-correlation: the FFT finds the few lags that could be the maximum and
 * those are then evaluated exactly, so the returned lag is the direct loop's.
 * Cost per second of audio drops from ref_len multiply-adds per sample to a
 * few transforms. NaN and infinite samples are read as zero and the lags that
 * touch one are skipped, so a frame elsewhere in the capture is still found. */
static int cyrinx_matched_filter(const double *sig, int sig_len, const double *ref, int ref_len, int start) {
    int n_lags = sig_len - ref_len - start + 1;
    if (n_lags <= 1 || ref_len <= 0 || (double)n_lags * (double)ref_len <= CYRINX_MF_DIRECT_MAX_WORK)
        return cyrinx_matched_filter_direct(sig, sig_len, ref, ref_len, start);
    double *est = (double *)malloc((size_t)n_lags * sizeof(double));
    double *zeroed = NULL; /* sig with zeros for its non-finite samples, when it has any */
    const double *clean = sig;
    double tol = 0.0;
    int result = -1, status = -1;
    for (int i = start; i < sig_len && zeroed == NULL; ++i) {
        if (isfinite(sig[i]))
            continue;
        zeroed = (double *)malloc((size_t)sig_len * sizeof(double));
        if (zeroed == NULL)
            goto done;
        for (int j = 0; j < sig_len; ++j)
            zeroed[j] = isfinite(sig[j]) ? sig[j] : 0.0;
        clean = zeroed;
    }
    if (est != NULL)
        status = cyrinx_correlation_estimates(clean, sig_len, ref, ref_len, start, n_lags, est, &tol);
    if (status == 1) {
        result = start; /* all-zero input: every lag ties at 0, earliest wins */
    } else if (status == 0) {
        if (zeroed != NULL) {
            int usable_from = start; /* the first lag past the last bad sample seen */
            for (int i = start; i < sig_len; ++i) {
                if (!isfinite(sig[i]))
                    usable_from = i + 1;
                int lag = i - ref_len + 1;
                if (lag >= start && lag < usable_from)
                    est[lag - start] = -INFINITY;
            }
        }
        double best_est = -1.0;
        for (int i = 0; i < n_lags; ++i)
            if (est[i] > best_est)
                best_est = est[i];
        double floor_est = best_est - 2.0 * tol;
        int n_candidates = 0;
        for (int i = 0; i < n_lags && n_candidates <= CYRINX_MF_MAX_CANDIDATES; ++i) {
            if (est[i] >= floor_est)
                ++n_candidates;
        }
        if (n_candidates == 0) {
            result = start; /* every lag touches a bad sample */
        } else if (n_candidates <= CYRINX_MF_MAX_CANDIDATES) {
            double best = -1.0;
            for (int i = 0; i < n_lags; ++i) {
                if (est[i] < floor_est)
                    continue;
                double a = cyrinx_correlation_at(clean, ref, ref_len, start + i);
                if (a > best) {
                    best = a;
                    result = start + i;
                }
            }
        }
    }
done:
    free(est);
    free(zeroed);
    if (result < 0) /* allocation failure or degenerate input */
        return cyrinx_matched_filter_direct(sig, sig_len, ref, ref_len, start);
    return result;
}

/* Earliest-arrival timing. The matched filter returns the strongest arrival.
 * When a reflection is stronger than the direct path, a window timed to it
 * sits late: the earlier path's next symbol enters the end of every FFT
 * window, and no guard length removes that. So, from the strongest peak, look
 * back over lags [lo, peak - CYRINX_SYNC_MIN_LEAD] for the earliest local
 * maximum of |correlation| that is at least CYRINX_SYNC_EARLY_FRACTION of the
 * peak's and at least CYRINX_SYNC_NOISE_RATIO times the median |correlation|
 * over those lags (the floor that keeps a noise lag of a faint frame from
 * being taken), and time the frame from that. An arrival closer to the peak
 * than the decoder's 24-sample back-off is already inside the guard. The
 * floor ratio and the local-maximum rule are those of the measurement code's
 * chirp arrivals (CYRINX_MEASURE_CHIRP_FLOOR_RATIO). The fraction is lower
 * than that code's 0.5: on the retained Pixel 7a desk captures an arrival
 * about 10 ms before the strongest sits at 0.49 to 0.65 of it, and 0.35 takes
 * it on all six where 0.5 takes five; it was chosen with that corpus in view.
 * A candidate is confirmed by exact evaluation; the median comes from the FFT
 * estimate when the look-back is long
 * (docs/research/decoder-defect-tests-2026-12-02.md, claim 1). */
#define CYRINX_SYNC_EARLY_FRACTION 0.35
#define CYRINX_SYNC_NOISE_RATIO 8.0
#define CYRINX_SYNC_MIN_LEAD 24

/* Returns the lag, `peak` when nothing arrives earlier, or -1 when memory was refused. */
static int cyrinx_earliest_arrival(const double *sig, int sig_len, const double *ref, int ref_len, int peak,
                                   int lo) {
    if (lo < 0)
        lo = 0;
    int hi = peak - CYRINX_SYNC_MIN_LEAD;
    if (ref_len <= 0 || peak + ref_len > sig_len || hi < lo)
        return peak;
    const double peak_value = cyrinx_correlation_at(sig, ref, ref_len, peak);
    if (!(peak_value > 0.0) || !isfinite(peak_value))
        return peak;
    /* |correlation| over first .. hi + 1, so every candidate has its
     * neighbours (lag 0 has only a right one): exact when cheap, else the FFT
     * estimate within +/- tol. */
    int first = lo > 0 ? lo - 1 : 0;
    int n_lags = hi + 2 - first;
    double *est = (double *)malloc((size_t)n_lags * sizeof(double));
    double *sorted = (double *)malloc((size_t)n_lags * sizeof(double));
    double tol = 0.0;
    int result = peak;
    if (est == NULL || sorted == NULL) {
        result = -1;
        goto done;
    }
    if ((double)n_lags * (double)ref_len > CYRINX_MF_DIRECT_MAX_WORK) {
        const int status = cyrinx_correlation_estimates(sig, sig_len, ref, ref_len, first, n_lags, est, &tol);
        if (status != 0) {
            result = status == CYRINX_NO_MEMORY ? -1 : peak;
            goto done;
        }
    } else {
        for (int i = 0; i < n_lags; ++i)
            est[i] = cyrinx_correlation_at(sig, ref, ref_len, first + i);
    }
    int n_back = hi - lo + 1; /* the look-back lags lo .. hi */
    memcpy(sorted, est + (lo - first), (size_t)n_back * sizeof(double));
    qsort(sorted, (size_t)n_back, sizeof(double), cyrinx_compare_double);
    double median = sorted[n_back / 2];
    double level = CYRINX_SYNC_EARLY_FRACTION * peak_value;
    if (CYRINX_SYNC_NOISE_RATIO * median > level)
        level = CYRINX_SYNC_NOISE_RATIO * median;
    for (int lag = lo; lag <= hi; ++lag) {
        if (est[lag - first] < level - 2.0 * tol)
            continue; /* cannot reach the level */
        double v = cyrinx_correlation_at(sig, ref, ref_len, lag);
        if (v < level || !isfinite(v))
            continue;
        if ((lag == 0 || v >= cyrinx_correlation_at(sig, ref, ref_len, lag - 1)) &&
            v >= cyrinx_correlation_at(sig, ref, ref_len, lag + 1)) {
            result = lag;
            break;
        }
    }
done:
    free(est);
    free(sorted);
    return result;
}

static void cyrinx_init_diversity_diagnostics(cyrinx_bulk_diversity_diagnostics *diagnostics) {
    if (diagnostics == NULL)
        return;
    diagnostics->struct_size = (uint32_t)sizeof(*diagnostics);
    diagnostics->abi_version = CYRINX_BULK_DIVERSITY_DIAGNOSTICS_ABI_VERSION;
    diagnostics->policy_version = CYRINX_BULK_AUTO_V1_POLICY_VERSION;
    diagnostics->selected_receiver = CYRINX_BULK_DIVERSITY_PRIMARY;
    diagnostics->scores_valid = 0;
    diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_NOT_EVALUATED;
    diagnostics->validation_observations = 0;
    diagnostics->primary_holdout_pilot_rms = INFINITY;
    diagnostics->mrc_holdout_pilot_rms = INFINITY;
    diagnostics->observed_mrc_to_primary_pilot_rms_ratio = INFINITY;
    diagnostics->maximum_mrc_to_primary_pilot_rms_ratio = CYRINX_BULK_AUTO_V1_MAX_MRC_PILOT_RMS_RATIO;
}

static void cyrinx_apply_mrc_noise_floor(double *nv, int n_used) {
    for (int k = 0; k < n_used; ++k) {
        double shared_nv = fmax(nv[k], nv[n_used + k]);
        double relative_floor = shared_nv * CYRINX_MRC_NV_RELATIVE_FLOOR;
        if (nv[k] < relative_floor)
            nv[k] = relative_floor;
        if (nv[n_used + k] < relative_floor)
            nv[n_used + k] = relative_floor;
    }
}

static void cyrinx_snr_for_receiver(const double *hr, const double *hi, const double *nv, int n_used,
                                    int use_mrc, double *snr) {
    int channels = use_mrc ? 2 : 1;
    for (int k = 0; k < n_used; ++k) {
        double value = 0.0;
        for (int ch = 0; ch < channels; ++ch) {
            double h_re = hr[ch * n_used + k];
            double h_im = hi[ch * n_used + k];
            value += (h_re * h_re + h_im * h_im) / nv[ch * n_used + k];
        }
        snr[k] = value;
    }
}

/* Compare the primary and MRC front ends using known pilots only. Even pilot
 * ordinals estimate phase/timing slope; odd ordinals are held out for scoring.
 * This function runs before LLR generation, Viterbi decoding, or CRC checks. */
static int cyrinx_select_auto_v1_receiver(const cyrinx_bulk_config *cfg, const cyrinx_bulk_geometry *g,
                                          cyrinx_rfft_plan *fplan, const double *sig0, const double *sig1,
                                          int base, const double *hr, const double *hi,
                                          const double *nv_primary, const double *nv_mrc,
                                          const double *pil_re, const double *pil_im, int coherent_fit,
                                          cyrinx_bulk_diversity_diagnostics *diagnostics) {
    cyrinx_init_diversity_diagnostics(diagnostics);
    int n_pilots = g->n_pilots;
    int training_count = (n_pilots + 1) / 2;
    int holdout_count = n_pilots / 2;
    if (training_count < 2 || holdout_count < 1 || cfg->pilot_every > INT_MAX / 2) {
        if (diagnostics != NULL)
            diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_INSUFFICIENT_PILOTS;
        return CYRINX_BULK_DIVERSITY_PRIMARY;
    }

    int64_t observation_count64 = (int64_t)cfg->n_sym * (int64_t)holdout_count;
    if (observation_count64 <= 0 || observation_count64 > INT_MAX) {
        if (diagnostics != NULL)
            diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_INSUFFICIENT_PILOTS;
        return CYRINX_BULK_DIVERSITY_PRIMARY;
    }
    int observation_count = (int)observation_count64;
    int n_used = g->n_used;
    int half = cfg->nfft / 2 + 1;
    size_t pilot_values = (size_t)2 * (size_t)n_pilots;

    double *yr = (double *)malloc((size_t)half * sizeof(double));
    double *yi = (double *)malloc((size_t)half * sizeof(double));
    double *y_re = (double *)malloc(pilot_values * sizeof(double));
    double *y_im = (double *)malloc(pilot_values * sizeof(double));
    double *z_re = (double *)malloc((size_t)n_pilots * sizeof(double));
    double *z_im = (double *)malloc((size_t)n_pilots * sizeof(double));
    double *training_re = (double *)malloc((size_t)training_count * sizeof(double));
    double *training_im = (double *)malloc((size_t)training_count * sizeof(double));
    double *training_weights = (double *)malloc((size_t)training_count * sizeof(double));
    double *pilot_snr = (double *)malloc((size_t)n_pilots * sizeof(double));
    double *primary_weights = (double *)malloc((size_t)n_pilots * sizeof(double));
    double *mrc_weights = (double *)malloc((size_t)n_pilots * sizeof(double));
    double *ramp_c = (double *)malloc((size_t)n_pilots * sizeof(double));
    double *ramp_s = (double *)malloc((size_t)n_pilots * sizeof(double));
    if (yr == NULL || yi == NULL || y_re == NULL || y_im == NULL || z_re == NULL || z_im == NULL ||
        training_re == NULL || training_im == NULL || training_weights == NULL || pilot_snr == NULL ||
        primary_weights == NULL || mrc_weights == NULL || ramp_c == NULL || ramp_s == NULL)
        goto resource_failure;

    for (int m = 0; m < n_pilots; ++m) {
        int k = m * cfg->pilot_every;
        double h_re = hr[k], h_im = hi[k];
        pilot_snr[m] = (h_re * h_re + h_im * h_im) / nv_primary[k];
    }
    if (cyrinx_pilot_phase_weights(pilot_snr, n_pilots, primary_weights) != 0)
        goto resource_failure;
    for (int m = 0; m < n_pilots; ++m) {
        int k = m * cfg->pilot_every;
        double value = 0.0;
        for (int ch = 0; ch < 2; ++ch) {
            double h_re = hr[ch * n_used + k], h_im = hi[ch * n_used + k];
            value += (h_re * h_re + h_im * h_im) / nv_mrc[ch * n_used + k];
        }
        pilot_snr[m] = value;
    }
    if (cyrinx_pilot_phase_weights(pilot_snr, n_pilots, mrc_weights) != 0)
        goto resource_failure;

    double squared_error[2] = {0.0, 0.0};
    const double *signals[2] = {sig0, sig1};
    for (int symbol = 0; symbol < cfg->n_sym; ++symbol) {
        int pos = base + (2 + symbol) * (cfg->nfft + cfg->cp) + cfg->cp;
        for (int ch = 0; ch < 2; ++ch) {
            cyrinx_rfft(fplan, signals[ch] + pos, yr, yi);
            for (int m = 0; m < n_pilots; ++m) {
                int k = m * cfg->pilot_every;
                int b = g->bin_lo + k;
                y_re[ch * n_pilots + m] = yr[b];
                y_im[ch * n_pilots + m] = yi[b];
            }
        }

        for (int receiver = 0; receiver < 2; ++receiver) {
            const double *weights = receiver == CYRINX_BULK_DIVERSITY_PRIMARY ? primary_weights : mrc_weights;
            for (int m = 0; m < n_pilots; ++m) {
                int k = m * cfg->pilot_every;
                double numerator_re = 0.0, numerator_im = 0.0, denominator = 0.0;
                int channels = receiver == CYRINX_BULK_DIVERSITY_MRC ? 2 : 1;
                for (int ch = 0; ch < channels; ++ch) {
                    double h_re = hr[ch * n_used + k], h_im = hi[ch * n_used + k];
                    double sample_re = y_re[ch * n_pilots + m];
                    double sample_im = y_im[ch * n_pilots + m];
                    if (receiver == CYRINX_BULK_DIVERSITY_PRIMARY) {
                        numerator_re += sample_re * h_re + sample_im * h_im;
                        numerator_im += sample_im * h_re - sample_re * h_im;
                        denominator += h_re * h_re + h_im * h_im;
                    } else {
                        double inverse_noise = 1.0 / nv_mrc[ch * n_used + k];
                        numerator_re += (sample_re * h_re + sample_im * h_im) * inverse_noise;
                        numerator_im += (sample_im * h_re - sample_re * h_im) * inverse_noise;
                        denominator += (h_re * h_re + h_im * h_im) * inverse_noise;
                    }
                }
                double divisor = receiver == CYRINX_BULK_DIVERSITY_PRIMARY ? fmax(denominator, 1e-300)
                                                                           : denominator + 1e-12;
                z_re[m] = numerator_re / divisor;
                z_im[m] = numerator_im / divisor;
            }

            int training_index = 0;
            for (int m = 0; m < n_pilots; m += 2) {
                training_re[training_index] = z_re[m] * pil_re[m] + z_im[m] * pil_im[m];
                training_im[training_index] = z_im[m] * pil_re[m] - z_re[m] * pil_im[m];
                training_weights[training_index] = weights[m];
                training_index++;
            }
            double slope = 0.0, phase = 0.0;
            cyrinx_pilot_fit(coherent_fit, training_re, training_im, training_weights, training_count,
                             cfg->pilot_every * 2, &slope, &phase);
            cyrinx_phase_ramp(-phase, -slope * (double)cfg->pilot_every, n_pilots, ramp_c, ramp_s);
            for (int m = 1; m < n_pilots; m += 2) {
                double cosine = ramp_c[m], sine = ramp_s[m];
                double corrected_re = z_re[m] * cosine - z_im[m] * sine;
                double corrected_im = z_re[m] * sine + z_im[m] * cosine;
                double residual_re = corrected_re * pil_re[m] + corrected_im * pil_im[m] - 1.0;
                double residual_im = corrected_im * pil_re[m] - corrected_re * pil_im[m];
                squared_error[receiver] += residual_re * residual_re + residual_im * residual_im;
            }
        }
    }

    double primary_mse = squared_error[CYRINX_BULK_DIVERSITY_PRIMARY] / (double)observation_count;
    double mrc_mse = squared_error[CYRINX_BULK_DIVERSITY_MRC] / (double)observation_count;
    int scores_valid = isfinite(primary_mse) && primary_mse >= 0.0 && isfinite(mrc_mse) && mrc_mse >= 0.0;
    double maximum_ratio = CYRINX_BULK_AUTO_V1_MAX_MRC_PILOT_RMS_RATIO;
    int selected = CYRINX_BULK_DIVERSITY_PRIMARY;
    if (scores_valid && mrc_mse < maximum_ratio * maximum_ratio * primary_mse)
        selected = CYRINX_BULK_DIVERSITY_MRC;
    if (diagnostics != NULL) {
        double primary_pilot_rms = scores_valid ? sqrt(primary_mse) : INFINITY;
        double mrc_pilot_rms = scores_valid ? sqrt(mrc_mse) : INFINITY;
        double observed_ratio =
            scores_valid && primary_pilot_rms > 0.0 ? mrc_pilot_rms / primary_pilot_rms : INFINITY;
        diagnostics->selected_receiver = selected;
        diagnostics->scores_valid = scores_valid;
        diagnostics->selection_reason =
            !scores_valid
                ? CYRINX_BULK_AUTO_REASON_NONFINITE_SCORE
                : (selected == CYRINX_BULK_DIVERSITY_MRC ? CYRINX_BULK_AUTO_REASON_MRC_IMPROVED
                                                         : CYRINX_BULK_AUTO_REASON_PRIMARY_MARGIN_NOT_MET);
        diagnostics->validation_observations = observation_count;
        diagnostics->primary_holdout_pilot_rms = primary_pilot_rms;
        diagnostics->mrc_holdout_pilot_rms = mrc_pilot_rms;
        diagnostics->observed_mrc_to_primary_pilot_rms_ratio = observed_ratio;
    }

    free(yr);
    free(yi);
    free(y_re);
    free(y_im);
    free(z_re);
    free(z_im);
    free(training_re);
    free(training_im);
    free(training_weights);
    free(pilot_snr);
    free(primary_weights);
    free(mrc_weights);
    free(ramp_c);
    free(ramp_s);
    return selected;

resource_failure:
    free(yr);
    free(yi);
    free(y_re);
    free(y_im);
    free(z_re);
    free(z_im);
    free(training_re);
    free(training_im);
    free(training_weights);
    free(pilot_snr);
    free(primary_weights);
    free(mrc_weights);
    free(ramp_c);
    free(ramp_s);
    if (diagnostics != NULL) {
        cyrinx_init_diversity_diagnostics(diagnostics);
        diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE;
    }
    return CYRINX_BULK_DIVERSITY_PRIMARY;
}

/* Shared single/dual-mic demodulator. rx2 == NULL -> single-mic (bit-identical
 * to the original cyrinx_bulk_demodulate); rx2 != NULL -> per-subcarrier MRC
 * (ports modem.py demodulate_frame(rx2=...), the validated Python reference).
 * Sync runs on rx; rx2 must be sample-aligned (a second channel of the same
 * capture). */
/* Decode the coded bits' log-likelihood ratios, with zeros where punctured, into payload and block validity
 * (optional). Returns the number of valid blocks, or -1 when out of memory. */
static int cyrinx_decode_coded(const cyrinx_bulk_geometry *g, uint32_t payload_scrambler, const double *full,
                               uint8_t *out_payload, uint8_t *block_valid_out) {
    const int nstep = g->info_bits + 6;
    int ok = -1;
    /* the even and odd coded bits */
    double *l0 = (double *)malloc((size_t)nstep * sizeof(double));
    double *l1 = (double *)malloc((size_t)nstep * sizeof(double));
    uint8_t *info = (uint8_t *)malloc((size_t)g->info_bits);
    if (l0 == NULL || l1 == NULL || info == NULL)
        goto done;
    for (int i = 0; i < nstep; ++i) {
        l0[i] = full[2 * i];
        l1[i] = full[2 * i + 1];
    }
    if (cyrinx_viterbi(l0, l1, nstep, g->info_bits, info) != 0)
        goto done;
    cyrinx_scramble_framed_bits(payload_scrambler, info,
                                (size_t)g->n_blocks * (CYRINX_BULK_CRC_BLOCK + 4) * 8);

    /* ---- repack info bits -> stream bytes; CRC per block ---- */
    ok = 0;
    for (int blk = 0; blk < g->n_blocks; ++blk) {
        uint8_t framed[CYRINX_BULK_CRC_BLOCK + 4];
        for (int by = 0; by < CYRINX_BULK_CRC_BLOCK + 4; ++by) {
            int bitbase = (blk * (CYRINX_BULK_CRC_BLOCK + 4) + by) * 8;
            uint8_t v = 0;
            for (int k = 0; k < 8; ++k)
                v = (uint8_t)((v << 1) | (info[bitbase + k] & 1u));
            framed[by] = v;
        }
        uint32_t crc = cyrinx_bulk_crc32(framed, CYRINX_BULK_CRC_BLOCK);
        uint32_t got = ((uint32_t)framed[CYRINX_BULK_CRC_BLOCK] << 24) |
                       ((uint32_t)framed[CYRINX_BULK_CRC_BLOCK + 1] << 16) |
                       ((uint32_t)framed[CYRINX_BULK_CRC_BLOCK + 2] << 8) |
                       (uint32_t)framed[CYRINX_BULK_CRC_BLOCK + 3];
        int valid = crc == got;
        if (block_valid_out != NULL)
            block_valid_out[blk] = (uint8_t)valid;
        if (valid)
            ok++;
        memcpy(out_payload + blk * CYRINX_BULK_CRC_BLOCK, framed, CYRINX_BULK_CRC_BLOCK);
    }
done:
    free(l0);
    free(l1);
    free(info);
    return ok;
}

int cyrinx_internal_bulk_decode_coded(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                      const double *full, uint8_t *payload, uint8_t *valid) {
    cyrinx_bulk_geometry g;
    return cyrinx_bulk_compute_geometry(cfg, &g) != 0
               ? -1
               : cyrinx_decode_coded(&g, payload_scrambler, full, payload, valid);
}

static long cyrinx_bulk_demod_impl(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler, const float *rx,
                                   size_t rx_len, const float *rx2, size_t rx2_len, uint8_t *out_payload,
                                   size_t out_cap, int *blocks_ok, int *blocks_total, double *evm_rms,
                                   uint8_t *block_valid_out, size_t block_valid_cap, int auto_v1,
                                   int coherent_fit, cyrinx_bulk_diversity_diagnostics *diagnostics,
                                   int *base_out, double *soft) {
    if (!cyrinx_internal_payload_scrambler_supported(payload_scrambler))
        return -1;
    if (auto_v1)
        cyrinx_init_diversity_diagnostics(diagnostics);
    cyrinx_bulk_geometry g;
    if (cyrinx_bulk_compute_geometry(cfg, &g) != 0)
        return -1;
    if (rx == NULL || out_payload == NULL || rx_len < (size_t)g.frame_samples || rx_len > INT_MAX ||
        (rx2 == NULL && rx2_len != 0) ||
        (rx2 != NULL && (rx2_len < (size_t)g.frame_samples || rx2_len > INT_MAX)) ||
        (size_t)g.payload_bytes > out_cap)
        return -1;
    if ((block_valid_out == NULL) != (block_valid_cap == 0))
        return -1;
    if (block_valid_out != NULL && (size_t)g.n_blocks > block_valid_cap)
        return -1;
    if (block_valid_out != NULL) {
        memset(block_valid_out, 0, (size_t)g.n_blocks * sizeof(*block_valid_out));
    }
    const int nfft = cfg->nfft, cp = cfg->cp, sym = nfft + cp;
    const int n_used = g.n_used, cap = g.cap;
    const int half = nfft / 2 + 1;
    const int nch = rx2 ? 2 : 1;

    /* ---- work buffers for everything up to the demapper, all requested before any is used ---- */
    cyrinx_irfft_plan *iplan = cyrinx_irfft_create(nfft);
    cyrinx_rfft_plan *fplan = cyrinx_rfft_create(nfft);
    double *sig = (double *)malloc(rx_len * sizeof(double));
    double *sig1 = rx2 ? (double *)malloc(rx2_len * sizeof(double)) : NULL;
    double *chirp = (double *)malloc((size_t)CYRINX_BULK_CHIRP_LEN * sizeof(double));
    double *spec_re = (double *)malloc((size_t)half * sizeof(double));
    double *spec_im = (double *)malloc((size_t)half * sizeof(double));
    double *tbuf = (double *)malloc((size_t)nfft * sizeof(double));
    double *sync0_re = (double *)malloc((size_t)n_used * sizeof(double));
    double *sync0_im = (double *)malloc((size_t)n_used * sizeof(double));
    double *ref = (double *)malloc((size_t)sym * sizeof(double));
    double *Yr = (double *)malloc((size_t)half * sizeof(double));
    double *Yi = (double *)malloc((size_t)half * sizeof(double));
    double *Hr = (double *)malloc((size_t)(nch * n_used) * sizeof(double));
    double *Hi = (double *)malloc((size_t)(nch * n_used) * sizeof(double));
    double *nv = (double *)malloc((size_t)(nch * n_used) * sizeof(double));
    double *dre = (double *)malloc((size_t)n_used * sizeof(double));
    double *dim = (double *)malloc((size_t)n_used * sizeof(double));
    double *sre = (double *)malloc((size_t)n_used * sizeof(double));
    double *sim = (double *)malloc((size_t)n_used * sizeof(double));
    double *nraw = (double *)malloc((size_t)n_used * sizeof(double));
    double *pil_re = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    double *pil_im = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    double *snr = (double *)malloc((size_t)n_used * sizeof(double));
    double *pilot_snr = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    double *pilot_weights = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    double *nv_mrc = nv; /* a buffer of its own where both noise estimates are needed */
    if (iplan == NULL || fplan == NULL || sig == NULL || chirp == NULL || spec_re == NULL ||
        spec_im == NULL || tbuf == NULL || sync0_re == NULL || sync0_im == NULL || ref == NULL ||
        Yr == NULL || Yi == NULL || Hr == NULL || Hi == NULL || nv == NULL || dre == NULL || dim == NULL ||
        sre == NULL || sim == NULL || nraw == NULL || pil_re == NULL || pil_im == NULL || snr == NULL ||
        pilot_snr == NULL || pilot_weights == NULL || (rx2 != NULL && sig1 == NULL))
        goto resource_failure;

    for (size_t i = 0; i < rx_len; ++i)
        sig[i] = (double)rx[i];
    if (rx2) {
        for (size_t i = 0; i < rx2_len; ++i)
            sig1[i] = (double)rx2[i];
    }

    /* ---- coarse sync: chirp matched filter ---- */
    double cf0 = cfg->chirp_f0 > 0 ? cfg->chirp_f0 : CYRINX_BULK_CHIRP_F0;
    double cf1 = cfg->chirp_f1 > 0 ? cfg->chirp_f1 : CYRINX_BULK_CHIRP_F1;
    cyrinx_make_chirp(chirp, CYRINX_BULK_CHIRP_LEN, (double)cfg->sr, cf0, cf1);
    int start = cyrinx_matched_filter(sig, (int)rx_len, chirp, CYRINX_BULK_CHIRP_LEN, 0);
    start = cyrinx_earliest_arrival(sig, (int)rx_len, chirp, CYRINX_BULK_CHIRP_LEN, start, start - cp);
    if (start < 0)
        goto resource_failure;
    int64_t coarse_base = (int64_t)start + CYRINX_BULK_CHIRP_LEN + CYRINX_BULK_GUARD;

    /* ---- fine sync: correlate against the first sync OFDM symbol ---- */
    cyrinx_phase_symbols(0x5EED, n_used, sync0_re, sync0_im);
    cyrinx_ofdm_mod_symbol(iplan, nfft, cp, g.bin_lo, n_used, sync0_re, sync0_im, spec_re, spec_im, tbuf,
                           ref);
    int fine_window = 400;
    int64_t lo64 = coarse_base - fine_window;
    if (lo64 < 0)
        lo64 = 0;
    if (coarse_base > INT_MAX || lo64 > INT_MAX || lo64 + sym > (int64_t)rx_len) {
        goto release;
    }
    int lo = (int)lo64;
    int64_t desired_stop = coarse_base + fine_window + sym;
    int stop = desired_stop < (int64_t)rx_len ? (int)desired_stop : (int)rx_len;
    int seg_len = stop - lo;
    int off = cyrinx_matched_filter(sig + lo, seg_len, ref, sym, 0);
    int base = cyrinx_earliest_arrival(sig, stop, ref, sym, lo + off, lo);
    if (base < 0)
        goto resource_failure;
    base -= 24; /* bias early so pre-cursor taps stay in the CP */

    int64_t required_stop = (int64_t)base + ((int64_t)2 + cfg->n_sym) * sym;
    if (base < 0 || required_stop > (int64_t)rx_len || (rx2 != NULL && required_stop > (int64_t)rx2_len)) {
        goto release;
    }

    if (base_out != NULL)
        *base_out = base;

    /* ---- channel estimation from the 2 sync symbols, per microphone ---- */
    cyrinx_phase_symbols(0x5EED + 1, n_used, sre, sim);
    for (int ch = 0; ch < nch; ++ch) {
        const double *csig = ch ? sig1 : sig;
        double *chr = Hr + ch * n_used, *chi = Hi + ch * n_used;
        double *cnv = nv + ch * n_used;
        /* H0 from sync0, H1 from sync1; H = mean, diff for noise var */
        for (int w = 0; w < 2; ++w) {
            int pos = base + w * sym + cp;
            cyrinx_rfft(fplan, csig + pos, Yr, Yi);
            const double *xr = (w == 0) ? sync0_re : sre;
            const double *xi = (w == 0) ? sync0_im : sim;
            for (int k = 0; k < n_used; ++k) {
                int b = g.bin_lo + k;
                /* H = Y / X (X unit-modulus): Y * conj(X) / |X|^2, |X|=1 */
                double yr = Yr[b], yi = Yi[b];
                double h_r = yr * xr[k] + yi * xi[k]; /* conj(X)=xr-ixi; Y*conj(X) */
                double h_i = yi * xr[k] - yr * xi[k];
                if (w == 0) {
                    chr[k] = h_r;
                    chi[k] = h_i;
                } else {
                    dre[k] = chr[k] - h_r;
                    dim[k] = chi[k] - h_i; /* H0 - H1 */
                    chr[k] = 0.5 * (chr[k] + h_r);
                    chi[k] = 0.5 * (chi[k] + h_i);
                }
            }
        }
        /* noise var: box-filter(|H0-H1|^2/2, 9) + 1e-12 */
        for (int k = 0; k < n_used; ++k)
            nraw[k] = (dre[k] * dre[k] + dim[k] * dim[k]) * 0.5;
        for (int k = 0; k < n_used; ++k) {
            double acc = 0.0;
            for (int j = k - 4; j <= k + 4; ++j) {
                /* np.convolve 'same' with ones/9 divides by 9 incl. zero-pad */
                if (j >= 0 && j < n_used)
                    acc += nraw[j];
            }
            cnv[k] = acc / 9.0 + 1e-12;
        }
    }
    /* ---- pilots ---- */
    cyrinx_phase_symbols(0xBEEF, g.n_pilots, pil_re, pil_im);

    /* Raw MRC keeps its historical in-place floor and arithmetic. Auto-v1
     * diversity preserves the original primary variance separately, so a
     * primary selection is bit-identical to the mono decoder. */
    if (nch == 2 && auto_v1) {
        nv_mrc = (double *)malloc((size_t)2 * (size_t)n_used * sizeof(double));
        if (nv_mrc != NULL) {
            memcpy(nv_mrc, nv, (size_t)2 * (size_t)n_used * sizeof(double));
            cyrinx_apply_mrc_noise_floor(nv_mrc, n_used);
        } else if (diagnostics != NULL) {
            diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE;
        }
    } else if (nch == 2) {
        cyrinx_apply_mrc_noise_floor(nv, n_used);
    }

    int use_mrc = nch == 2 && !auto_v1;
    if (auto_v1 && nch == 2 && nv_mrc != NULL) {
        use_mrc =
            cyrinx_select_auto_v1_receiver(cfg, &g, fplan, sig, sig1, base, Hr, Hi, nv, nv_mrc, pil_re,
                                           pil_im, coherent_fit, diagnostics) == CYRINX_BULK_DIVERSITY_MRC;
    } else if (auto_v1 && nch == 1 && diagnostics != NULL) {
        diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_SECOND_UNAVAILABLE;
    }
    const double *decode_nv = use_mrc ? nv_mrc : nv;

    /* Per-bin effective SNR belongs to the selected receiver. */
    cyrinx_snr_for_receiver(Hr, Hi, decode_nv, n_used, use_mrc, snr);
    for (int m = 0; m < g.n_pilots; ++m)
        pilot_snr[m] = snr[m * cfg->pilot_every];
    if (cyrinx_pilot_phase_weights(pilot_snr, g.n_pilots, pilot_weights) != 0)
        goto resource_failure;

    /* ---- per-symbol demap ---- */
    double *llr_stream = (double *)malloc((size_t)cap * sizeof(double));
    double *Zr = (double *)malloc((size_t)n_used * sizeof(double));
    double *Zi = (double *)malloc((size_t)n_used * sizeof(double));
    double *den = (double *)malloc((size_t)n_used * sizeof(double));
    double *ramp_c = (double *)malloc((size_t)n_used * sizeof(double));
    double *ramp_s = (double *)malloc((size_t)n_used * sizeof(double));
    double *ewr = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    double *ewi = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    double *pilot_evm2 = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    double *smoothed_pilot_evm2 = (double *)malloc((size_t)g.n_pilots * sizeof(double));
    if (llr_stream == NULL || Zr == NULL || Zi == NULL || den == NULL || ramp_c == NULL || ramp_s == NULL ||
        ewr == NULL || ewi == NULL || pilot_evm2 == NULL || smoothed_pilot_evm2 == NULL)
        goto demap_resource_failure;
    double levels[CYRINX_QAM_MAX_LEVELS];
    cyrinx_qam_levels(cfg->bits_per_bin, levels);
    double evm_acc = 0.0;
    int lpos = 0;
    for (int s = 0; s < cfg->n_sym; ++s) {
        /* equalize: one mic Z = Y/H (G = 1); two mics combine per subcarrier
         * with inverse-noise-variance MRC:
         *   Z = sum_m(conj(H_m) Y_m / nv_m) / sum_m(|H_m|^2 / nv_m)
         * matching modem.py demodulate_frame */
        for (int k = 0; k < n_used; ++k) {
            Zr[k] = 0.0;
            Zi[k] = 0.0;
            den[k] = 0.0;
        }
        int decode_channels = use_mrc ? 2 : 1;
        for (int ch = 0; ch < decode_channels; ++ch) {
            const double *csig = ch ? sig1 : sig;
            int pos = base + (2 + s) * sym + cp;
            cyrinx_rfft(fplan, csig + pos, Yr, Yi);
            const double *chr = Hr + ch * n_used, *chi = Hi + ch * n_used;
            const double *cnv = decode_nv + ch * n_used;
            for (int k = 0; k < n_used; ++k) {
                int b = g.bin_lo + k;
                double yr = Yr[b], yi = Yi[b], hr = chr[k], hi = chi[k];
                if (!use_mrc) {
                    /* Keep the original mono arithmetic exactly. */
                    Zr[k] += yr * hr + yi * hi; /* conj(H) * Y, real */
                    Zi[k] += yi * hr - yr * hi; /* conj(H) * Y, imag */
                    den[k] += hr * hr + hi * hi;
                } else {
                    double inv_nv = 1.0 / cnv[k];
                    Zr[k] += (yr * hr + yi * hi) * inv_nv;
                    Zi[k] += (yi * hr - yr * hi) * inv_nv;
                    den[k] += (hr * hr + hi * hi) * inv_nv;
                }
            }
        }
        for (int k = 0; k < n_used; ++k) {
            double d = !use_mrc ? (den[k] < 1e-300 ? 1e-300 : den[k]) : den[k] + 1e-12;
            Zr[k] /= d;
            Zi[k] /= d;
        }
        /* Pilot phase tracking: weak/null pilots cannot have the same leverage
         * as strong pilots. Fit unit phasors with sync-only SNR weights, so no
         * data-symbol magnitude or decoded value leaks into reliability. */
        int np = g.n_pilots;
        for (int m = 0; m < np; ++m) {
            int k = m * cfg->pilot_every; /* pilot used-position */
            /* e = Z[pil] * conj(pilot) */
            ewr[m] = Zr[k] * pil_re[m] + Zi[k] * pil_im[m];
            ewi[m] = Zi[k] * pil_re[m] - Zr[k] * pil_im[m];
        }
        double slope_tot = 0.0, ph0 = 0.0;
        cyrinx_pilot_fit(coherent_fit, ewr, ewi, pilot_weights, np, cfg->pilot_every, &slope_tot, &ph0);
        cyrinx_phase_ramp(-ph0, -slope_tot, n_used, ramp_c, ramp_s);
        for (int k = 0; k < n_used; ++k) {
            double cr = ramp_c[k], ci = ramp_s[k];
            double nr = Zr[k] * cr - Zi[k] * ci;
            double ni = Zr[k] * ci + Zi[k] * cr;
            Zr[k] = nr;
            Zi[k] = ni;
        }
        /* Pilot EVM^2 after correction. Its global mean preserves the existing
         * per-symbol burst/dropout weighting. The local estimate adds only
         * known-pilot frequency structure and is therefore payload-independent. */
        double evm2 = 0.0;
        for (int m = 0; m < np; ++m) {
            int k = m * cfg->pilot_every;
            double pr = Zr[k] * pil_re[m] + Zi[k] * pil_im[m];
            double pi = Zi[k] * pil_re[m] - Zr[k] * pil_im[m];
            double er = pr - 1.0;
            double residual = er * er + pi * pi;
            /* A nonfinite observation must not produce spuriously confident
             * LLRs. Saturation is preferable to decoding with NaN/zero noise. */
            if (!isfinite(residual) || residual < 0.0 ||
                residual > CYRINX_BULK_RECEIVER_NONFINITE_RESIDUAL_CEILING_V1)
                residual = CYRINX_BULK_RECEIVER_NONFINITE_RESIDUAL_CEILING_V1;
            pilot_evm2[m] = residual;
            evm2 += residual;
        }
        evm2 /= np;
        evm_acc += sqrt(evm2); /* reported with every pilot in full; only the weighting below is limited */
        if (coherent_fit)
            evm2 = cyrinx_limited_mean_residual(pilot_evm2, np, smoothed_pilot_evm2);
        cyrinx_smooth_pilot_evm2(pilot_evm2, np, smoothed_pilot_evm2);
        /* demap data bins (positions k with k % pilot_every != 0) */
        for (int k = 0; k < n_used; ++k) {
            if (k % cfg->pilot_every == 0)
                continue;
            double s_ =
                snr[k] > CYRINX_BULK_RECEIVER_SNR_FLOOR_V1 ? snr[k] : CYRINX_BULK_RECEIVER_SNR_FLOOR_V1;
            double local_evm2 = cyrinx_interpolate_pilot_evm2(smoothed_pilot_evm2, np, cfg->pilot_every, k);
            double n0 =
                1.0 / s_ + CYRINX_GLOBAL_PILOT_EVM_WEIGHT * evm2 + CYRINX_LOCAL_PILOT_EVM_WEIGHT * local_evm2;
            cyrinx_qam_llr(levels, Zr[k], Zi[k], cfg->bits_per_bin, n0, llr_stream + lpos);
            lpos += cfg->bits_per_bin;
        }
    }
    if (evm_rms)
        *evm_rms = evm_acc / cfg->n_sym;

    /* ---- deinterleave: llr[i] = llr_stream[perm[i]] ---- */
    int n_coded_full = (g.info_bits + 6) * 2;
    int64_t *perm = (int64_t *)malloc((size_t)cap * sizeof(int64_t));
    double *llr = (double *)malloc((size_t)cap * sizeof(double));
    double *llr_full = (double *)calloc((size_t)n_coded_full, sizeof(double));
    if (perm == NULL || llr == NULL || llr_full == NULL)
        goto decode_resource_failure;
    cyrinx_detrng_permutation(0x1EAF, perm, (size_t)cap);
    for (int i = 0; i < cap; ++i)
        llr[i] = llr_stream[perm[i]];

    /* ---- depuncture into the full rate-1/2 stream ---- */
    const uint8_t *pat = NULL;
    size_t patlen = cyrinx_puncture_pattern(cfg->rate, &pat);
    int j = 0;
    for (int i = 0; i < n_coded_full; ++i) {
        if (pat[i % patlen])
            llr_full[i] = llr[j++];
    }
    if (soft != NULL)
        memcpy(soft, llr_full, (size_t)n_coded_full * sizeof(double));
    int ok = cyrinx_decode_coded(&g, payload_scrambler, llr_full, out_payload, block_valid_out);
    if (ok < 0)
        goto decode_resource_failure;
    if (blocks_ok)
        *blocks_ok = ok;
    if (blocks_total)
        *blocks_total = g.n_blocks;

    cyrinx_irfft_destroy(iplan);
    cyrinx_rfft_destroy(fplan);
    free(sig);
    free(sig1);
    free(chirp);
    free(spec_re);
    free(spec_im);
    free(tbuf);
    free(sync0_re);
    free(sync0_im);
    free(ref);
    free(Yr);
    free(Yi);
    free(Hr);
    if (nv_mrc != nv)
        free(nv_mrc);
    free(Hi);
    free(nv);
    free(dre);
    free(dim);
    free(sre);
    free(sim);
    free(nraw);
    free(snr);
    free(pil_re);
    free(pil_im);
    free(pilot_snr);
    free(pilot_weights);
    free(llr_stream);
    free(Zr);
    free(Zi);
    free(den);
    free(ramp_c);
    free(ramp_s);
    free(ewr);
    free(ewi);
    free(pilot_evm2);
    free(smoothed_pilot_evm2);
    free(perm);
    free(llr);
    free(llr_full);
    return g.payload_bytes;

decode_resource_failure:
    free(perm);
    free(llr);
    free(llr_full);
demap_resource_failure:
    free(llr_stream);
    free(Zr);
    free(Zi);
    free(den);
    free(ramp_c);
    free(ramp_s);
    free(ewr);
    free(ewi);
    free(pilot_evm2);
    free(smoothed_pilot_evm2);
resource_failure:
    if (auto_v1 && diagnostics != NULL) {
        cyrinx_init_diversity_diagnostics(diagnostics);
        diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE;
    }
release:
    cyrinx_irfft_destroy(iplan);
    cyrinx_rfft_destroy(fplan);
    free(sig);
    free(sig1);
    free(chirp);
    free(spec_re);
    free(spec_im);
    free(tbuf);
    free(sync0_re);
    free(sync0_im);
    free(ref);
    free(Yr);
    free(Yi);
    free(Hr);
    if (nv_mrc != nv)
        free(nv_mrc);
    free(Hi);
    free(nv);
    free(dre);
    free(dim);
    free(sre);
    free(sim);
    free(nraw);
    free(snr);
    free(pil_re);
    free(pil_im);
    free(pilot_snr);
    free(pilot_weights);
    return -1;
}

long cyrinx_bulk_demodulate(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                            uint8_t *out_payload, size_t out_cap, int *blocks_ok, int *blocks_total,
                            double *evm_rms) {
    return cyrinx_bulk_demod_impl(cfg, CYRINX_PAYLOAD_SCRAMBLER_NONE, rx, rx_len, NULL, 0, out_payload,
                                  out_cap, blocks_ok, blocks_total, evm_rms, NULL, 0, 0, 0, NULL, NULL, NULL);
}

long cyrinx_bulk_demodulate2(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len, const float *rx2,
                             size_t rx2_len, uint8_t *out_payload, size_t out_cap, int *blocks_ok,
                             int *blocks_total, double *evm_rms) {
    return cyrinx_bulk_demod_impl(cfg, CYRINX_PAYLOAD_SCRAMBLER_NONE, rx, rx_len, rx2, rx2_len, out_payload,
                                  out_cap, blocks_ok, blocks_total, evm_rms, NULL, 0, 0, 0, NULL, NULL, NULL);
}

long cyrinx_bulk_demodulate_with_block_validity(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                                uint8_t *out_payload, size_t out_cap, int *blocks_ok,
                                                int *blocks_total, double *evm_rms, uint8_t *block_valid_out,
                                                size_t block_valid_cap) {
    return cyrinx_bulk_demod_impl(cfg, CYRINX_PAYLOAD_SCRAMBLER_NONE, rx, rx_len, NULL, 0, out_payload,
                                  out_cap, blocks_ok, blocks_total, evm_rms, block_valid_out, block_valid_cap,
                                  0, 0, NULL, NULL, NULL);
}

long cyrinx_bulk_demodulate2_with_block_validity(const cyrinx_bulk_config *cfg, const float *rx,
                                                 size_t rx_len, const float *rx2, size_t rx2_len,
                                                 uint8_t *out_payload, size_t out_cap, int *blocks_ok,
                                                 int *blocks_total, double *evm_rms, uint8_t *block_valid_out,
                                                 size_t block_valid_cap) {
    return cyrinx_bulk_demod_impl(cfg, CYRINX_PAYLOAD_SCRAMBLER_NONE, rx, rx_len, rx2, rx2_len, out_payload,
                                  out_cap, blocks_ok, blocks_total, evm_rms, block_valid_out, block_valid_cap,
                                  0, 0, NULL, NULL, NULL);
}

long cyrinx_bulk_demodulate2_auto_v1(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                     const float *rx2, size_t rx2_len, uint8_t *out_payload, size_t out_cap,
                                     int *blocks_ok, int *blocks_total, double *evm_rms,
                                     cyrinx_bulk_diversity_diagnostics *diagnostics) {
    return cyrinx_bulk_demod_impl(cfg, CYRINX_PAYLOAD_SCRAMBLER_NONE, rx, rx_len, rx2, rx2_len, out_payload,
                                  out_cap, blocks_ok, blocks_total, evm_rms, NULL, 0, 1, 0, diagnostics, NULL,
                                  NULL);
}

long cyrinx_bulk_demodulate2_auto_v1_with_block_validity(const cyrinx_bulk_config *cfg, const float *rx,
                                                         size_t rx_len, const float *rx2, size_t rx2_len,
                                                         uint8_t *out_payload, size_t out_cap, int *blocks_ok,
                                                         int *blocks_total, double *evm_rms,
                                                         uint8_t *block_valid_out, size_t block_valid_cap,
                                                         cyrinx_bulk_diversity_diagnostics *diagnostics) {
    return cyrinx_bulk_demod_impl(cfg, CYRINX_PAYLOAD_SCRAMBLER_NONE, rx, rx_len, rx2, rx2_len, out_payload,
                                  out_cap, blocks_ok, blocks_total, evm_rms, block_valid_out, block_valid_cap,
                                  1, 0, diagnostics, NULL, NULL);
}

/* ---------------- Clock-offset correction ----------------
 * Used by receiver CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1 only. Two
 * devices' audio clocks differ by a fixed fraction, tens of parts per million.
 * On the long symbols an off-contact link needs, that defeats the released
 * receiver (docs/research/range-ladder-2026-11-10.md). The offset is measured
 * from the frame's own two training symbols, and the capture is resampled by
 * it before demodulation. Nothing here sees the payload. Moved unchanged from
 * the research decoder scratch/garage/clock_offset.c, which now wraps it. */
#define CYRINX_CLOCK_KAISER_BETA 5.0
#define CYRINX_CLOCK_COARSE_STEP 0.1 /* samples of slide per training symbol */
#define CYRINX_CLOCK_MIN_APPLY_PPM 0.05

bool cyrinx_internal_receiver_supported(uint32_t receiver) {
    return receiver == CYRINX_RECEIVER_RELEASED_V1 ||
           receiver == CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1 ||
           receiver == CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL;
}

/* I0(sqrt(4 q)) = sum over k of q^k / (k!)^2, for the q the window needs (0 to
 * beta^2 / 4 = 6.25): the terms past the 24th are below 1e-17 of the sum. */
static double cyrinx_clock_window_series(double q) {
    double sum = 1.0;
    for (int k = 24; k >= 1; --k)
        sum = 1.0 + sum * q / ((double)k * (double)k);
    return sum;
}

/* The resampler's filters: row p, CYRINX_CLOCK_TAPS long, reads p / CYRINX_CLOCK_PHASES of a
 * sample after tap CYRINX_CLOCK_TAPS / 2 - 1. One decode builds this once and shares it between
 * its passes and channels. Returns NULL on allocation failure; the caller frees it. */
static double *cyrinx_clock_filters_create(void) {
    const int taps = CYRINX_CLOCK_TAPS, half = taps / 2, phases = CYRINX_CLOCK_PHASES;
    double *table = (double *)malloc((size_t)(phases + 1) * (size_t)taps * sizeof(double));
    if (table == NULL)
        return NULL;
    const double quarter_beta2 = 0.25 * CYRINX_CLOCK_KAISER_BETA * CYRINX_CLOCK_KAISER_BETA;
    /* The window is even, so row phases - p is row p reversed. */
    for (int p = 0; p <= phases / 2; ++p) {
        double frac = (double)p / (double)phases;
        double *row = table + (size_t)p * (size_t)taps;
        double *mirror = table + (size_t)(phases - p) * (size_t)taps;
        /* sin(pi x) for x = frac - (j - half + 1) is this, with the sign alternating in j. */
        double sine = sin(CYRINX_PI * frac) / CYRINX_PI;
        double sum = 0.0;
        for (int j = 0; j < taps; ++j) {
            double x = frac - (double)(j - half + 1); /* distance from tap j to the read point */
            double sinc = fabs(x) < 1e-12 ? 1.0 : (((j - half + 1) & 1) ? -sine : sine) / x;
            double r = x / (double)half;
            double w = 1.0 - r * r;
            /* The division by I0(beta) that normalizes the window cancels in the gain below. */
            row[j] = w <= 0.0 ? 0.0 : sinc * cyrinx_clock_window_series(quarter_beta2 * w);
            sum += row[j];
        }
        for (int j = 0; j < taps; ++j)
            row[j] /= sum; /* unity gain at DC for every fractional delay */
        for (int j = 0; j < taps; ++j)
            mirror[taps - 1 - j] = row[j];
    }
    return table;
}

/* Writes out[from .. to), clipped to the input's length. */
static long cyrinx_clock_resample_range(const double *table, const float *in, size_t in_len, double ppm,
                                        float *out, size_t out_cap, long from, long to) {
    if (table == NULL || in == NULL || out == NULL || out_cap < in_len || in_len > (size_t)INT_MAX ||
        !isfinite(ppm) || fabs(ppm) > 1e5)
        return -1;
    enum { taps = CYRINX_CLOCK_TAPS, half = taps / 2, phases = CYRINX_CLOCK_PHASES, lanes = 8 };
    double scale = 1.0 + ppm * 1e-6;
    long n = (long)in_len;
    if (from < 0)
        from = 0;
    if (to > n)
        to = n;
    for (long i = from; i < to; ++i) {
        double t = (double)i * scale;
        long base = (long)t; /* t >= 0, so this is its floor */
        double pos = (t - (double)base) * (double)phases;
        int p = (int)pos;
        if (p >= phases)
            p = phases - 1;
        double a = pos - (double)p;
        const double *r0 = table + (size_t)p * (size_t)taps, *r1 = r0 + taps;
        long first = base - half + 1;
        float edge[CYRINX_CLOCK_TAPS];
        const float *x = edge;
        if (first >= 0 && first + taps <= n) {
            x = in + first;
        } else { /* samples outside the input read as zero */
            for (int j = 0; j < taps; ++j)
                edge[j] = first + j >= 0 && first + j < n ? in[first + j] : 0.0f;
        }
        /* Eight running sums each, so an addition need not wait for the one before. */
        double sum0[lanes] = {0.0}, sum1[lanes] = {0.0};
        for (int j = 0; j < taps; j += lanes) {
            for (int lane = 0; lane < lanes; ++lane) {
                double v = (double)x[j + lane];
                sum0[lane] += v * r0[j + lane];
                sum1[lane] += v * r1[j + lane];
            }
        }
        double acc0 = 0.0, acc1 = 0.0;
        for (int lane = 0; lane < lanes; ++lane) {
            acc0 += sum0[lane];
            acc1 += sum1[lane];
        }
        out[i] = (float)((1.0 - a) * acc0 + a * acc1);
    }
    return n;
}

static long cyrinx_clock_resample_with(const double *table, const float *in, size_t in_len, double ppm,
                                       float *out, size_t out_cap) {
    return cyrinx_clock_resample_range(table, in, in_len, ppm, out, out_cap, 0, LONG_MAX);
}

long cyrinx_internal_clock_resample(const float *in, size_t in_len, double ppm, float *out, size_t out_cap) {
    double *table = cyrinx_clock_filters_create();
    long n = cyrinx_clock_resample_with(table, in, in_len, ppm, out, out_cap);
    free(table);
    return n;
}

/* The decoder's own synchronization, repeated here so the estimate looks at the
 * same samples the decoder will. Returns 0 and the first training symbol's
 * start, -1 when the frame does not fit in the capture, or CYRINX_NO_MEMORY. */
static int cyrinx_clock_locate(const cyrinx_bulk_config *cfg, const cyrinx_bulk_geometry *g,
                               const double *sig, size_t rx_len, const double *sync0_re,
                               const double *sync0_im, int *base_out) {
    const int nfft = cfg->nfft, cp = cfg->cp, sym = nfft + cp, half = nfft / 2 + 1;
    int result = CYRINX_NO_MEMORY;
    double *chirp = (double *)malloc((size_t)CYRINX_BULK_CHIRP_LEN * sizeof(double));
    double *spec_re = (double *)malloc((size_t)half * sizeof(double));
    double *spec_im = (double *)malloc((size_t)half * sizeof(double));
    double *tbuf = (double *)malloc((size_t)nfft * sizeof(double));
    double *ref = (double *)malloc((size_t)sym * sizeof(double));
    cyrinx_irfft_plan *iplan = cyrinx_irfft_create(nfft);
    if (chirp == NULL || spec_re == NULL || spec_im == NULL || tbuf == NULL || ref == NULL || iplan == NULL)
        goto done;
    double cf0 = cfg->chirp_f0 > 0 ? cfg->chirp_f0 : CYRINX_BULK_CHIRP_F0;
    double cf1 = cfg->chirp_f1 > 0 ? cfg->chirp_f1 : CYRINX_BULK_CHIRP_F1;
    cyrinx_make_chirp(chirp, CYRINX_BULK_CHIRP_LEN, (double)cfg->sr, cf0, cf1);
    int start = cyrinx_matched_filter(sig, (int)rx_len, chirp, CYRINX_BULK_CHIRP_LEN, 0);
    start = cyrinx_earliest_arrival(sig, (int)rx_len, chirp, CYRINX_BULK_CHIRP_LEN, start, start - cp);
    if (start < 0)
        goto done;
    int64_t coarse_base = (int64_t)start + CYRINX_BULK_CHIRP_LEN + CYRINX_BULK_GUARD;
    cyrinx_ofdm_mod_symbol(iplan, nfft, cp, g->bin_lo, g->n_used, sync0_re, sync0_im, spec_re, spec_im, tbuf,
                           ref);
    int fine_window = 400;
    int64_t lo64 = coarse_base - fine_window;
    if (lo64 < 0)
        lo64 = 0;
    if (coarse_base > INT_MAX || lo64 > INT_MAX || lo64 + sym > (int64_t)rx_len) {
        result = -1;
        goto done;
    }
    int lo = (int)lo64;
    int64_t desired_stop = coarse_base + fine_window + sym;
    int stop = desired_stop < (int64_t)rx_len ? (int)desired_stop : (int)rx_len;
    int peak = lo + cyrinx_matched_filter(sig + lo, stop - lo, ref, sym, 0);
    int base = cyrinx_earliest_arrival(sig, stop, ref, sym, peak, lo);
    if (base < 0)
        goto done;
    base -= 24;
    result = base < 0 || (int64_t)base + ((int64_t)2 + cfg->n_sym) * sym > (int64_t)rx_len ? -1 : 0;
    if (result == 0)
        *base_out = base;
done:
    if (iplan != NULL)
        cyrinx_irfft_destroy(iplan);
    free(chirp);
    free(spec_re);
    free(spec_im);
    free(tbuf);
    free(ref);
    return result;
}

/* |sum_k cross[k] * exp(+j 2 pi bin_k t / nfft)|: how well a slide of t samples
 * explains the phase difference between the two training symbols. */
static double cyrinx_clock_slide_score(const double *cr, const double *ci, int n_used, int bin_lo, int nfft,
                                       double t) {
    double step = 2.0 * CYRINX_PI * t / (double)nfft;
    double sr = 0.0, si = 0.0;
    cyrinx_sum_with_ramp(cr, ci, step * (double)bin_lo, step, n_used, &sr, &si);
    return sqrt(sr * sr + si * si);
}

/* cyrinx_internal_estimate_clock_offset, which also gives the frame's first training symbol, and returns
 * CYRINX_NO_MEMORY when memory was refused. */
static int cyrinx_clock_estimate(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                 double max_abs_ppm, double *ppm_out, double *coherence_out, int *base_out) {
    cyrinx_bulk_geometry g;
    if (ppm_out == NULL || rx == NULL || !(max_abs_ppm > 0.0) || max_abs_ppm > 1000.0 ||
        cyrinx_bulk_compute_geometry(cfg, &g) != 0 || rx_len < (size_t)g.frame_samples || rx_len > INT_MAX)
        return -1;
    const int nfft = cfg->nfft, cp = cfg->cp, sym = nfft + cp, half = nfft / 2 + 1, n_used = g.n_used;
    int result = CYRINX_NO_MEMORY;
    double *sig = (double *)malloc(rx_len * sizeof(double));
    double *x_re = (double *)malloc((size_t)2 * (size_t)n_used * sizeof(double));
    double *x_im = (double *)malloc((size_t)2 * (size_t)n_used * sizeof(double));
    double *h_re = (double *)malloc((size_t)n_used * sizeof(double));
    double *h_im = (double *)malloc((size_t)n_used * sizeof(double));
    double *cr = (double *)malloc((size_t)n_used * sizeof(double));
    double *ci = (double *)malloc((size_t)n_used * sizeof(double));
    double *Yr = (double *)malloc((size_t)half * sizeof(double));
    double *Yi = (double *)malloc((size_t)half * sizeof(double));
    cyrinx_rfft_plan *fplan = cyrinx_rfft_create(nfft);
    if (sig == NULL || x_re == NULL || x_im == NULL || h_re == NULL || h_im == NULL || cr == NULL ||
        ci == NULL || Yr == NULL || Yi == NULL || fplan == NULL)
        goto done;
    for (size_t i = 0; i < rx_len; ++i)
        sig[i] = (double)rx[i];
    cyrinx_phase_symbols(0x5EED, n_used, x_re, x_im);
    cyrinx_phase_symbols(0x5EED + 1, n_used, x_re + n_used, x_im + n_used);
    int base = 0;
    result = cyrinx_clock_locate(cfg, &g, sig, rx_len, x_re, x_im, &base);
    if (result != 0)
        goto done;
    result = -1;
    double total = 0.0;
    for (int w = 0; w < 2; ++w) {
        cyrinx_rfft(fplan, sig + base + w * sym + cp, Yr, Yi);
        const double *xr = x_re + w * n_used, *xi = x_im + w * n_used;
        for (int k = 0; k < n_used; ++k) {
            double yr = Yr[g.bin_lo + k], yi = Yi[g.bin_lo + k];
            double hr = yr * xr[k] + yi * xi[k], hi = yi * xr[k] - yr * xi[k];
            if (w == 0) {
                h_re[k] = hr;
                h_im[k] = hi;
            } else { /* cross = H1 * conj(H0) */
                cr[k] = hr * h_re[k] + hi * h_im[k];
                ci[k] = hi * h_re[k] - hr * h_im[k];
                total += sqrt(cr[k] * cr[k] + ci[k] * ci[k]);
            }
        }
    }
    if (!(total > 0.0) || !isfinite(total))
        goto done;
    double limit = max_abs_ppm * 1e-6 * (double)sym;
    double best_t = 0.0, best = -1.0;
    int steps = (int)ceil(limit / CYRINX_CLOCK_COARSE_STEP);
    for (int i = -steps; i <= steps; ++i) {
        /* The grid's end points round outward; hold them to the bound. */
        double t = fmax(-limit, fmin(limit, (double)i * CYRINX_CLOCK_COARSE_STEP));
        double score = cyrinx_clock_slide_score(cr, ci, n_used, g.bin_lo, nfft, t);
        if (score > best) {
            best = score;
            best_t = t;
        }
    }
    double span = CYRINX_CLOCK_COARSE_STEP;
    for (int pass = 0; pass < 3; ++pass) { /* three tenfold refinements: 1e-4 sample */
        double centre = best_t;
        for (int i = -10; i <= 10; ++i) {
            double t = centre + span * (double)i / 10.0;
            if (fabs(t) > limit)
                continue; /* an estimate never leaves +/- max_abs_ppm */
            double score = cyrinx_clock_slide_score(cr, ci, n_used, g.bin_lo, nfft, t);
            if (score > best) {
                best = score;
                best_t = t;
            }
        }
        span /= 10.0;
    }
    *ppm_out = best_t / (double)sym * 1e6;
    if (coherence_out != NULL)
        *coherence_out = best / total;
    *base_out = base;
    result = 0;
done:
    if (fplan != NULL)
        cyrinx_rfft_destroy(fplan);
    free(sig);
    free(x_re);
    free(x_im);
    free(h_re);
    free(h_im);
    free(cr);
    free(ci);
    free(Yr);
    free(Yi);
    return result;
}

int cyrinx_internal_estimate_clock_offset(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                          double max_abs_ppm, double *ppm_out, double *coherence_out) {
    int base = 0;
    return cyrinx_clock_estimate(cfg, rx, rx_len, max_abs_ppm, ppm_out, coherence_out, &base) == 0 ? 0 : -1;
}

/* The last estimate of a correction: its size, and the fraction of training energy it explained. */
typedef struct {
    double step_ppm, coherence;
} cyrinx_clock_fit;

/* The clock offset to correct `rx` for, from up to `passes` estimates, each on the capture as
 * corrected so far. Leaves the filters it built (or NULL) in *table for the caller to use again
 * and free, and how the last estimate went in *fit. `work` (rx_len samples) is scratch. Returns 1
 * with the total in *ppm_out, 0 with *ppm_out = 0 when no correction applies, -1 on failure. */
static int cyrinx_clock_search(double **table, const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                               double max_abs_ppm, int passes, float *work, double *ppm_out,
                               cyrinx_clock_fit *fit) {
    if (ppm_out != NULL)
        *ppm_out = 0.0;
    fit->step_ppm = fit->coherence = 0.0;
    if (rx == NULL || work == NULL || ppm_out == NULL || passes < 1 || passes > 8)
        return -1;
    double total_ppm = 0.0;
    for (int pass = 0; pass < passes; ++pass) {
        double step_ppm = 0.0, before_ppm = total_ppm;
        int base = 0;
        const int status = cyrinx_clock_estimate(cfg, pass == 0 ? rx : work, rx_len, max_abs_ppm, &step_ppm,
                                                 &fit->coherence, &base);
        if (status == CYRINX_NO_MEMORY)
            return -1;
        if (status != 0)
            break;
        fit->step_ppm = step_ppm;
        total_ppm += step_ppm;
        if (fabs(total_ppm) < CYRINX_CLOCK_MIN_APPLY_PPM)
            return 0;
        if (pass + 1 == passes || fabs(step_ppm) < CYRINX_CLOCK_MIN_APPLY_PPM)
            break;
        if (*table == NULL)
            *table = cyrinx_clock_filters_create();
        /* The next estimate looks at the chirp, the cyclic prefix before it that an earlier arrival
         * is looked for in, and the two training symbols. Only that part is resampled, always from
         * the original so that filter error does not compound; the rest reads as silence. */
        const long margin = 2048;
        long here = (long)((double)base * (1.0 + before_ppm * 1e-6) / (1.0 + total_ppm * 1e-6));
        long from = here - CYRINX_BULK_CHIRP_LEN - CYRINX_BULK_GUARD - cfg->cp - margin;
        long to = here + 2L * (cfg->nfft + cfg->cp) + margin;
        memset(work, 0, rx_len * sizeof(float));
        if (cyrinx_clock_resample_range(*table, rx, rx_len, total_ppm, work, rx_len, from, to) < 0)
            return -1;
    }
    if (total_ppm == 0.0)
        return 0; /* no estimate */
    *ppm_out = total_ppm;
    return 1;
}

/* Resample rx into work by a total from cyrinx_clock_search. Returns 1, or -1 on failure. */
static int cyrinx_clock_apply(double **table, const float *rx, size_t rx_len, double ppm, float *work) {
    if (*table == NULL)
        *table = cyrinx_clock_filters_create();
    return cyrinx_clock_resample_with(*table, rx, rx_len, ppm, work, rx_len) < 0 ? -1 : 1;
}

int cyrinx_internal_clock_correct(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                  double max_abs_ppm, int passes, float *work, double *ppm_out) {
    double *table = NULL;
    cyrinx_clock_fit fit;
    int result = cyrinx_clock_search(&table, cfg, rx, rx_len, max_abs_ppm, passes, work, ppm_out, &fit);
    if (result > 0)
        result = cyrinx_clock_apply(&table, rx, rx_len, *ppm_out, work);
    free(table);
    return result;
}

/* The receiver's correction. The narrow search covers any two audio clocks. A device carried
 * towards or away from the other stretches the frame in the same way but by more, v / c or 2900 ppm
 * per m/s, so when the narrow search has not settled a wider one is tried, and kept only if it
 * explains the training symbols better. */
static int cyrinx_clock_correct_receiver(double **table, const cyrinx_bulk_config *cfg, const float *rx,
                                         size_t rx_len, float *work, double *ppm_out) {
    cyrinx_clock_fit narrow, wide;
    int corrected = cyrinx_clock_search(table, cfg, rx, rx_len, CYRINX_RECEIVER_CLOCK_MAX_ABS_PPM,
                                        CYRINX_RECEIVER_CLOCK_PASSES, work, ppm_out, &narrow);
    if (corrected >= 0 && narrow.coherence > 0.0 &&
        (fabs(narrow.step_ppm) > CYRINX_RECEIVER_CLOCK_SETTLED_PPM ||
         narrow.coherence < CYRINX_RECEIVER_CLOCK_SETTLED_COHERENCE)) {
        double ppm = 0.0;
        int widened = cyrinx_clock_search(table, cfg, rx, rx_len, CYRINX_RECEIVER_CLOCK_WIDE_ABS_PPM,
                                          CYRINX_RECEIVER_CLOCK_WIDE_PASSES, work, &ppm, &wide);
        if (widened < 0) {
            corrected = -1;
        } else if (widened > 0 && wide.coherence > narrow.coherence + CYRINX_RECEIVER_CLOCK_WIDE_GAIN) {
            *ppm_out = ppm;
            corrected = 1;
        }
    }
    return corrected > 0 ? cyrinx_clock_apply(table, rx, rx_len, *ppm_out, work) : corrected;
}

/* Receiver CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1: estimate the clock
 * offset on the synchronization channel `rx`, resample every channel by it
 * from the original samples, then run the automatic receiver selection and
 * demodulation with the coherent pilot fit. A capture whose offset cannot be
 * estimated (no frame fits) is demodulated as given, and every input contract
 * is then enforced by the demodulator itself. */
static long cyrinx_bulk_demod_clock_corrected_once(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                                   const float *rx, size_t rx_len, const float *rx2,
                                                   size_t rx2_len, uint8_t *out_payload, size_t out_cap,
                                                   int *blocks_ok, int *blocks_total, double *evm_rms,
                                                   uint8_t *block_valid_out, size_t block_valid_cap,
                                                   cyrinx_bulk_diversity_diagnostics *diagnostics,
                                                   int *base_out, double *soft) {
    float *work = NULL, *work2 = NULL;
    const float *primary = rx, *secondary = rx2;
    if (rx != NULL && rx_len > 0 && rx_len <= (size_t)INT_MAX && rx2_len <= (size_t)INT_MAX) {
        work = (float *)malloc(rx_len * sizeof(float));
        double *table = NULL;
        double ppm = 0.0;
        int corrected =
            work == NULL ? -1 : cyrinx_clock_correct_receiver(&table, cfg, rx, rx_len, work, &ppm);
        if (corrected > 0) {
            primary = work;
            if (rx2 != NULL && rx2_len > 0) {
                work2 = (float *)malloc(rx2_len * sizeof(float));
                if (work2 == NULL || cyrinx_clock_resample_with(table, rx2, rx2_len, ppm, work2, rx2_len) < 0)
                    corrected = -1;
                secondary = work2;
            }
        }
        free(table);
        if (corrected < 0) {
            free(work);
            free(work2);
            cyrinx_init_diversity_diagnostics(diagnostics);
            if (diagnostics != NULL)
                diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE;
            return -1;
        }
    }
    long n = cyrinx_bulk_demod_impl(cfg, payload_scrambler, primary, rx_len, secondary, rx2_len, out_payload,
                                    out_cap, blocks_ok, blocks_total, evm_rms, block_valid_out,
                                    block_valid_cap, 1, 1, diagnostics, base_out, soft);
    free(work);
    free(work2);
    return n;
}

/* How far apart, in samples, two channels may place the start of one frame: 21 ms at 48 kHz. On recorded
 * Pixel frames they were at most 449 apart (2026-12-24). */
#define CYRINX_SECOND_CHANNEL_START_LIMIT 1024

/* As above, and when two different channels leave blocks missing, decode `rx2` alone as well, with its own
 * synchronization and clock, and take the missing blocks that pass their CRC there. The choice above is
 * between `rx` and both, so a frame whose first microphone turns noisy after the training symbols would
 * otherwise be lost however clean the second is. Alone, the second may find another sender's frame, whose
 * blocks would pass their CRC too. So it has to start where the first did, to within the limit above, and
 * to agree on the blocks that both read. A block that was already good is never replaced. The error and the
 * diagnostics stay those of the choice above. Running out of memory in either decode fails the whole call,
 * with CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE, so that a caller can try again rather than lose blocks. */
static long cyrinx_bulk_demod_clock_corrected(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                              const float *rx, size_t rx_len, const float *rx2,
                                              size_t rx2_len, uint8_t *out_payload, size_t out_cap,
                                              int *blocks_ok, int *blocks_total, double *evm_rms,
                                              uint8_t *block_valid_out, size_t block_valid_cap,
                                              cyrinx_bulk_diversity_diagnostics *diagnostics, double *soft) {
    cyrinx_bulk_geometry g;
    cyrinx_bulk_diversity_diagnostics own, alone;
    if (diagnostics == NULL)
        diagnostics = &own;
    cyrinx_init_diversity_diagnostics(diagnostics);
    int two = rx != NULL && rx2 != NULL && cyrinx_bulk_compute_geometry(cfg, &g) == 0 &&
              rx_len >= (size_t)g.frame_samples && rx2_len >= (size_t)g.frame_samples && rx_len <= INT_MAX &&
              rx2_len <= INT_MAX && (rx_len != rx2_len || memcmp(rx, rx2, rx_len * sizeof(float)) != 0);
    /* Three rows: the first decode's mask, the second's, and the second's payload. */
    size_t blocks = two ? (size_t)g.n_blocks : 0, bytes = two ? (size_t)g.payload_bytes : 0;
    uint8_t *room = two ? (uint8_t *)malloc(2 * blocks + bytes) : NULL;
    if (two && room == NULL) {
        diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE;
        return -1;
    }
    uint8_t *valid = block_valid_out;
    if (room != NULL && valid == NULL && block_valid_cap == 0) {
        valid = room;
        block_valid_cap = blocks;
    }
    int ok = 0, base = 0;
    long n = cyrinx_bulk_demod_clock_corrected_once(cfg, payload_scrambler, rx, rx_len, rx2, rx2_len,
                                                    out_payload, out_cap, &ok, blocks_total, evm_rms, valid,
                                                    block_valid_cap, diagnostics, &base, soft);
    cyrinx_init_diversity_diagnostics(&alone);
    if (n < 0 && two && diagnostics->selection_reason != CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE)
        /* No whole frame where the first channel put its start: the second may still hold one. */
        n = cyrinx_bulk_demod_clock_corrected_once(cfg, payload_scrambler, rx2, rx2_len, NULL, 0, out_payload,
                                                   out_cap, &ok, blocks_total, evm_rms, valid,
                                                   block_valid_cap, &alone, NULL, soft);
    else if (n >= 0 && room != NULL && valid != NULL && ok < (int)blocks) {
        uint8_t *valid2 = room + blocks, *payload2 = valid2 + blocks;
        int ok2 = 0, base2 = 0;
        if (cyrinx_bulk_demod_clock_corrected_once(cfg, payload_scrambler, rx2, rx2_len, NULL, 0, payload2,
                                                   bytes, &ok2, NULL, NULL, valid2, blocks, &alone, &base2,
                                                   NULL) >= 0 &&
            abs(base2 - base) <= CYRINX_SECOND_CHANNEL_START_LIMIT) {
            /* Whose frame is it? Blocks that both decodes read have to be the same, and if the first read
             * any at all there has to be one to compare. */
            int same = 0, different = 0;
            for (size_t b = 0; b < blocks; ++b) {
                if (!valid[b] || !valid2[b])
                    continue;
                size_t at = b * CYRINX_BULK_CRC_BLOCK;
                if (memcmp(out_payload + at, payload2 + at, CYRINX_BULK_CRC_BLOCK) == 0)
                    ++same;
                else
                    ++different;
            }
            int one_frame = different == 0 && (same > 0 || ok == 0);
            for (size_t b = 0; one_frame && b < blocks; ++b) {
                if (valid[b] || !valid2[b])
                    continue;
                size_t at = b * CYRINX_BULK_CRC_BLOCK;
                memcpy(out_payload + at, payload2 + at, CYRINX_BULK_CRC_BLOCK);
                valid[b] = 1;
                ++ok;
            }
        }
    }
    if (alone.selection_reason == CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE) {
        diagnostics->selection_reason = CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE;
        if (valid != NULL && block_valid_cap >= blocks)
            memset(valid, 0, blocks);
        n = -1;
    }
    free(room);
    if (n >= 0 && blocks_ok != NULL)
        *blocks_ok = ok;
    return n;
}

long cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity(
    const cyrinx_bulk_config *cfg, uint32_t payload_scrambler, uint32_t receiver, const float *rx,
    size_t rx_len, const float *rx2, size_t rx2_len, uint8_t *out_payload, size_t out_cap, int *blocks_ok,
    int *blocks_total, double *evm_rms, uint8_t *block_valid_out, size_t block_valid_cap,
    cyrinx_bulk_diversity_diagnostics *diagnostics) {
    return cyrinx_internal_bulk_demodulate_soft(cfg, payload_scrambler, receiver, rx, rx_len, rx2, rx2_len,
                                                out_payload, out_cap, blocks_ok, blocks_total, evm_rms,
                                                block_valid_out, block_valid_cap, diagnostics, NULL);
}

long cyrinx_internal_bulk_demodulate_soft(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                          uint32_t receiver, const float *rx, size_t rx_len, const float *rx2,
                                          size_t rx2_len, uint8_t *out_payload, size_t out_cap,
                                          int *blocks_ok, int *blocks_total, double *evm_rms,
                                          uint8_t *block_valid_out, size_t block_valid_cap,
                                          cyrinx_bulk_diversity_diagnostics *diagnostics, double *soft) {
    if (!cyrinx_internal_payload_scrambler_supported(payload_scrambler) ||
        !cyrinx_internal_receiver_supported(receiver))
        return -1;
    if (receiver != CYRINX_RECEIVER_RELEASED_V1)
        return cyrinx_bulk_demod_clock_corrected(cfg, payload_scrambler, rx, rx_len, rx2, rx2_len,
                                                 out_payload, out_cap, blocks_ok, blocks_total, evm_rms,
                                                 block_valid_out, block_valid_cap, diagnostics, soft);
    return cyrinx_bulk_demod_impl(cfg, payload_scrambler, rx, rx_len, rx2, rx2_len, out_payload, out_cap,
                                  blocks_ok, blocks_total, evm_rms, block_valid_out, block_valid_cap, 1, 0,
                                  diagnostics, NULL, soft);
}

/* ---------------- For cyrinx_bulk_echo.c ---------------- */

void cyrinx_internal_phase_symbols(uint64_t seed, int n, double *re, double *im) {
    cyrinx_phase_symbols(seed, n, re, im);
}

void cyrinx_internal_scramble_framed_bits(uint32_t payload_scrambler, uint8_t *bits, size_t n) {
    cyrinx_scramble_framed_bits(payload_scrambler, bits, n);
}

void cyrinx_internal_sum_with_ramp(const double *re, const double *im, double start, double step, int n,
                                   double *sum_re, double *sum_im) {
    cyrinx_sum_with_ramp(re, im, start, step, n, sum_re, sum_im);
}

int cyrinx_internal_clock_front(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len, double **table,
                                double *ppm_out, int *base_out) {
    cyrinx_bulk_geometry g;
    *table = NULL, *ppm_out = 0.0;
    if (rx == NULL || rx_len == 0 || rx_len > INT_MAX || cyrinx_bulk_compute_geometry(cfg, &g) != 0)
        return -1;
    float *work = (float *)malloc(rx_len * sizeof(float));
    double *sig = (double *)malloc(rx_len * sizeof(double));
    double *sync = (double *)malloc(2 * (size_t)g.n_used * sizeof(double));
    int corrected = work == NULL || sig == NULL || sync == NULL
                        ? -1
                        : cyrinx_clock_correct_receiver(table, cfg, rx, rx_len, work, ppm_out);
    int result = -1;
    if (corrected >= 0) {
        for (size_t i = 0; i < rx_len; ++i)
            sig[i] = (double)(corrected > 0 ? work : rx)[i];
        cyrinx_phase_symbols(0x5EED, g.n_used, sync, sync + g.n_used);
        result = cyrinx_clock_locate(cfg, &g, sig, rx_len, sync, sync + g.n_used, base_out);
        if (*table == NULL)
            *table = cyrinx_clock_filters_create();
    }
    free(work);
    free(sig);
    free(sync);
    return result == 0 && *table != NULL ? 0 : -1;
}
