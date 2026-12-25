/* The compact control frame (control geometry 4). See cyrinx_control_compact.h.
 *
 * A port of scratch/spikes/control_frame_c2/compact_ofdm.py. The frame is a chirp, a gap, two known
 * training symbols and one to four data symbols. Each symbol is a 4096-point OFDM symbol after an
 * equally long cyclic prefix. The body is
 *   [0xC2][payload length][payload, zero-padded to the slot][CRC-32 of those bytes, LE],
 * most significant bit first, scrambled, coded with the K=7 rate-1/2 code (133, 171) and six tail
 * bits, repeated until it fills every data carrier (at least two copies of each bit; in the 248-byte
 * slot one, and a second of every sixth), interleaved over all of them, and sent as QPSK.
 */
#include "cyrinx_control_compact.h"

#include <math.h>
#include <string.h>

#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx_control_compact_tables.h"

enum {
    MESSAGE_TYPE = 0xC2,
    STATES = 64,
    TAIL_BITS = 6,
    CODE_A = 0133,
    CODE_B = 0171,
    BODY_EXTRA = 6, /* type, length, CRC-32 */
    MAX_COMPACT_BODY = CYRINX_CONTROL_MAX_PAYLOAD_BYTES + BODY_EXTRA,
    MAX_STEPS = 8 * MAX_COMPACT_BODY + TAIL_BITS,
    NOISE_SPAN = 31,
    TIMING_STEPS = 129, /* -8 to 8 samples, an eighth of a sample apart */
    RESAMPLE_HALF = 8
};
/* Largest timing slip between the training symbols looked for, in samples: 2,930 parts per million, a
 * path changing at 1 m/s. */
#define MAX_SLIP 24.0
/* Below this (30 parts per million, an ordinary clock offset) the pilots alone follow the slip. */
#define MIN_SLIP 0.25
#define COMPACT_TWO_PI 6.283185307179586
#define HALF_ROOT 0.7071067811865476
/* The transmitter clips at this many times the RMS and scales the clip level to full amplitude. */
#define CLIP_SIGMA 3.0
/* Noise is never taken to be below 25 dB under the carrier's own power: clipping leaves distortion
 * near that level, which two training symbols cannot show. */
#define NOISE_FLOOR_RATIO 0.0031622776601683794
static uint32_t packed_bit(const uint32_t *words, uint32_t i) {
    return (words[i / 32u] >> (i % 32u)) & 1u;
}

/* Bits 2i and 2i+1 as a QPSK point's signs. */
static double sign_of(const uint32_t *words, uint32_t i) {
    return packed_bit(words, i) != 0 ? -HALF_ROOT : HALF_ROOT;
}

static uint32_t parity(uint32_t v) {
    v ^= v >> 4;
    v ^= v >> 2;
    v ^= v >> 1;
    return v & 1u;
}

static uint32_t coded_bits(uint32_t slot) {
    return 2u * (8u * (slot + BODY_EXTRA) + TAIL_BITS);
}

static const uint16_t *interleaver(uint32_t slot) {
    switch (slot) {
    case CYRINX_CONTROL_ACK_SLOT_BYTES:
        return k_compact_interleave_8;
    case CYRINX_CONTROL_BEACON_SLOT_BYTES:
        return k_compact_interleave_16;
    case CYRINX_CONTROL_CAPABILITY_SLOT_BYTES:
        return k_compact_interleave_64;
    case CYRINX_CONTROL_TEXT_SLOT_BYTES:
        return k_compact_interleave_140;
    default:
        return k_compact_interleave_248;
    }
}

uint32_t compact_data_symbols(uint32_t slot) {
    if (slot == CYRINX_CONTROL_LONG_TEXT_SLOT_BYTES) {
        return COMPACT_MAX_DATA_SYMBOLS; /* two copies would need seven */
    }
    const uint32_t per = 2u * COMPACT_DATA;
    return (2u * coded_bits(slot) + per - 1u) / per; /* at least two copies of every coded bit */
}

uint64_t compact_frame_samples(uint32_t slot) {
    return (uint64_t)COMPACT_CHIRP + COMPACT_GAP +
           (uint64_t)(COMPACT_TRAINING + compact_data_symbols(slot)) * COMPACT_SYMBOL;
}

/* ---------------- Transmit ---------------- */

/* One symbol from its carriers. The sum is direct rather than an FFT so that encoding allocates
 * nothing; cosine is one full period of COMPACT_FFT points. */
static void write_symbol(const double *re, const double *im, const double *cosine, double scale,
                         double amplitude, float *out) {
    const uint32_t mask = COMPACT_FFT - 1u;
    for (uint32_t n = 0; n < COMPACT_FFT; ++n) {
        double sum = 0.0;
        uint32_t at = (COMPACT_FIRST_BIN * n) & mask;
        for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
            /* sin(a) = cos(a - quarter period) */
            sum += re[k] * cosine[at] - im[k] * cosine[(at + 3u * COMPACT_FFT / 4u) & mask];
            at = (at + n) & mask;
        }
        double v = sum * scale;
        v = v > 1.0 ? 1.0 : (v < -1.0 ? -1.0 : v);
        out[COMPACT_PREFIX + n] = (float)(v * amplitude);
    }
    memcpy(out, out + COMPACT_FFT, COMPACT_PREFIX * sizeof(float));
}

void compact_encode_symbols(const uint8_t *payload, uint32_t payload_len, uint32_t slot, double amplitude,
                            float *out) {
    uint8_t body[MAX_COMPACT_BODY];
    memset(body, 0, sizeof body);
    body[0] = MESSAGE_TYPE;
    body[1] = (uint8_t)payload_len;
    if (payload_len > 0) {
        memcpy(body + 2, payload, payload_len);
    }
    const uint32_t crc = cyrinx_bulk_crc32(body, 2u + slot);
    for (uint32_t i = 0; i < 4; ++i) {
        body[2u + slot + i] = (uint8_t)((crc >> (8u * i)) & 0xFFu);
    }

    uint8_t coded[2 * MAX_STEPS];
    const uint32_t body_bits = 8u * (slot + BODY_EXTRA);
    uint32_t state = 0;
    for (uint32_t i = 0; i < body_bits + TAIL_BITS; ++i) {
        uint32_t bit = 0;
        if (i < body_bits) {
            bit = ((uint32_t)(body[i / 8u] >> (7u - i % 8u)) & 1u) ^ packed_bit(k_compact_scrambler, i);
        }
        const uint32_t reg = (bit << 6) | state;
        coded[2u * i] = (uint8_t)parity(reg & CODE_A);
        coded[2u * i + 1u] = (uint8_t)parity(reg & CODE_B);
        state = reg >> 1;
    }
    const uint32_t data_symbols = compact_data_symbols(slot);
    const uint32_t places = 2u * COMPACT_DATA * data_symbols;
    const uint32_t coded_len = coded_bits(slot);
    const uint16_t *order = interleaver(slot);
    uint8_t placed[COMPACT_MAX_LLR];
    for (uint32_t i = 0; i < places; ++i) {
        placed[order[i]] = coded[i % coded_len];
    }

    double cosine[COMPACT_FFT];
    for (uint32_t i = 0; i < COMPACT_FFT; ++i) {
        cosine[i] = cos(COMPACT_TWO_PI * (double)i / (double)COMPACT_FFT);
    }
    /* Every carrier of every symbol has unit power, so the frame's RMS is the same for every
     * message. In units of the direct sum above it is sqrt(carriers / 2). */
    const double scale = 1.0 / (CLIP_SIGMA * sqrt((double)COMPACT_CARRIERS / 2.0));
    double re[COMPACT_CARRIERS], im[COMPACT_CARRIERS];
    for (uint32_t s = 0; s < COMPACT_TRAINING + data_symbols; ++s) {
        uint32_t pilot = 0, data = 0;
        for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
            if (s < COMPACT_TRAINING) {
                const uint32_t *t = s == 0 ? k_compact_training0 : k_compact_training1;
                re[k] = sign_of(t, 2u * k);
                im[k] = sign_of(t, 2u * k + 1u);
            } else if (k % COMPACT_PILOT_EVERY == 0) {
                re[k] = sign_of(k_compact_pilots, 2u * pilot);
                im[k] = sign_of(k_compact_pilots, 2u * pilot + 1u);
                pilot++;
            } else {
                const uint8_t *b = placed + 2u * (COMPACT_DATA * (s - COMPACT_TRAINING) + data);
                re[k] = b[0] != 0 ? -HALF_ROOT : HALF_ROOT;
                im[k] = b[1] != 0 ? -HALF_ROOT : HALF_ROOT;
                data++;
            }
        }
        write_symbol(re, im, cosine, scale, amplitude, out + (size_t)s * COMPACT_SYMBOL);
    }
}

/* ---------------- Receive ---------------- */

/* Spectrum of symbol s into work->re and work->im (all bins). symbols points COMPACT_BACKOFF samples
 * before the first training symbol's prefix, so each symbol is read that much early. */
static void symbol_spectrum(compact_work_t *w, cyrinx_rfft_plan *plan, const float *symbols, uint32_t s) {
    const float *x = symbols + (size_t)s * COMPACT_SYMBOL + COMPACT_PREFIX;
    for (uint32_t i = 0; i < COMPACT_FFT; ++i) {
        w->time[i] = (double)x[i];
    }
    cyrinx_rfft(plan, w->time, w->re, w->im);
}

/* What each training symbol alone says about the channel: the first into first_re and first_im, the
 * second into channel_re and channel_im. */
static void training_estimates(compact_work_t *w, cyrinx_rfft_plan *plan, const float *symbols) {
    for (uint32_t s = 0; s < COMPACT_TRAINING; ++s) {
        const uint32_t *t = s == 0 ? k_compact_training0 : k_compact_training1;
        double *hr = s == 0 ? w->first_re : w->channel_re;
        double *hi = s == 0 ? w->first_im : w->channel_im;
        symbol_spectrum(w, plan, symbols, s);
        for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
            const double a = w->re[COMPACT_FIRST_BIN + k], b = w->im[COMPACT_FIRST_BIN + k];
            const double p = sign_of(t, 2u * k), q = sign_of(t, 2u * k + 1u);
            /* Y / T = Y conj(T), because |T| = 1 */
            hr[k] = a * p + b * q;
            hi[k] = b * p - a * q;
        }
    }
}

/* How well the second estimate, moved `delay` samples earlier, agrees with the first. work->re and
 * work->im hold the weighted products that training_slip makes. */
static double slip_agreement(const compact_work_t *w, double delay) {
    const double step = COMPACT_TWO_PI * delay / (double)COMPACT_FFT;
    double c = cos(step * COMPACT_FIRST_BIN), d = sin(step * COMPACT_FIRST_BIN);
    const double sc = cos(step), sd = sin(step);
    double sum = 0.0;
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        sum += w->re[k] * c - w->im[k] * d;
        const double next = c * sc - d * sd;
        d = c * sd + d * sc;
        c = next;
    }
    return sum;
}

/* Bound each carrier's say in a timing estimate, so that a steady tone on one or a few of them cannot
 * decide it. */
static void bound_votes(double *re, double *im, uint32_t count) {
    double mean = 0.0;
    for (uint32_t k = 0; k < count; ++k) {
        mean += log(hypot(re[k], im[k]) + 1e-30);
    }
    mean = exp(mean / (double)count); /* the geometric mean: a few strong ones hardly move it */
    for (uint32_t k = 0; k < count; ++k) {
        const double weight = 1.0 / (hypot(re[k], im[k]) + mean);
        re[k] *= weight;
        im[k] *= weight;
    }
}

/* How many samples late the second training symbol arrived, from -MAX_SLIP to MAX_SLIP. */
static double training_slip(compact_work_t *w) {
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        w->re[k] = w->channel_re[k] * w->first_re[k] + w->channel_im[k] * w->first_im[k];
        w->im[k] = w->channel_im[k] * w->first_re[k] - w->channel_re[k] * w->first_im[k];
    }
    bound_votes(w->re, w->im, COMPACT_CARRIERS);
    double best = 0.0;
    double score = slip_agreement(w, 0.0);
    for (double step = 0.25; step > 0.01; step *= 0.25) {
        const double middle = best;
        const double reach = step == 0.25 ? MAX_SLIP : 4.0 * step;
        for (double delay = middle - reach; delay <= middle + reach; delay += step) {
            const double v = fabs(delay) <= MAX_SLIP ? slip_agreement(w, delay) : -INFINITY;
            if (v > score) {
                score = v;
                best = delay;
            }
        }
    }
    return best;
}

/* Read the frame's symbols as if they had arrived at the nominal rate. The delay is 0 at the middle of
 * the first training symbol's window and grows by `slip` samples a symbol. The frame's own samples go on
 * for COMPACT_BACKOFF beyond `count`, and a late frame needs them. */
static void remove_slip(compact_work_t *w, const float *symbols, uint32_t count, double slip) {
    const double origin = (double)COMPACT_PREFIX + 0.5 * (double)COMPACT_FFT;
    for (uint32_t n = 0; n < count; ++n) {
        const double at = (double)n + slip * ((double)n - origin) / (double)COMPACT_SYMBOL;
        const double whole = floor(at);
        const double frac = at - whole;
        double sum = 0.0;
        for (int j = 1 - RESAMPLE_HALF; j <= RESAMPLE_HALF; ++j) {
            const double i = whole + (double)j;
            if (i < 0.0 || i >= (double)(count + COMPACT_BACKOFF)) {
                continue; /* less than a guard's worth, at the ends only */
            }
            const double d = frac - (double)j;
            const double x = COMPACT_TWO_PI * 0.5 * d;
            const double sinc = fabs(d) < 1e-9 ? 1.0 : sin(x) / x;
            sum += (double)symbols[(size_t)i] * sinc * (0.5 + 0.5 * cos(x / (double)RESAMPLE_HALF));
        }
        w->resampled[n] = (float)sum;
    }
}

/* The channel on each carrier is the mean of the two training symbols' estimates; the noise comes
 * from their difference, averaged over neighbouring carriers. */
static void estimate_channel(compact_work_t *w) {
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        const double dr = w->first_re[k] - w->channel_re[k], di = w->first_im[k] - w->channel_im[k];
        w->raw_noise[k] = 0.5 * (dr * dr + di * di);
        w->channel_re[k] = 0.5 * (w->first_re[k] + w->channel_re[k]);
        w->channel_im[k] = 0.5 * (w->first_im[k] + w->channel_im[k]);
    }
    double mean_power = 0.0;
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        mean_power += w->channel_re[k] * w->channel_re[k] + w->channel_im[k] * w->channel_im[k];
    }
    mean_power /= (double)COMPACT_CARRIERS;
    const int half = NOISE_SPAN / 2;
    for (int k = 0; k < COMPACT_CARRIERS; ++k) {
        double sum = 0.0;
        int count = 0;
        for (int j = k - half; j <= k + half; ++j) {
            if (j >= 0 && j < COMPACT_CARRIERS) {
                sum += w->raw_noise[j];
                count++;
            }
        }
        double v = sum / (double)count;
        const double power = w->channel_re[k] * w->channel_re[k] + w->channel_im[k] * w->channel_im[k];
        v = fmax(v, NOISE_FLOOR_RATIO * power);
        v = fmax(v, 1e-12 * mean_power);
        w->noise[k] = fmax(v, 1e-300); /* digital silence: no information, but never a division by 0 */
    }
}

void compact_soft_bits(compact_work_t *w, cyrinx_rfft_plan *plan, const float *frame, uint32_t slot,
                       double *llr) {
    const uint32_t data_symbols = compact_data_symbols(slot);
    const float *symbols = frame + COMPACT_CHIRP + COMPACT_GAP - COMPACT_BACKOFF;
    training_estimates(w, plan, symbols);
    const double slip = training_slip(w);
    if (fabs(slip) >= MIN_SLIP) {
        const uint32_t used = COMPACT_TRAINING + (llr != NULL ? data_symbols : 0u);
        remove_slip(w, symbols, used * COMPACT_SYMBOL, slip);
        symbols = w->resampled;
        training_estimates(w, plan, symbols);
    }
    estimate_channel(w);
    for (uint32_t s = 0; llr != NULL && s < data_symbols; ++s) {
        symbol_spectrum(w, plan, symbols, COMPACT_TRAINING + s);
        /* z: what each pilot says about the change since training */
        double zr[COMPACT_PILOTS], zi[COMPACT_PILOTS];
        for (uint32_t p = 0; p < COMPACT_PILOTS; ++p) {
            const uint32_t k = p * COMPACT_PILOT_EVERY;
            const double pr = sign_of(k_compact_pilots, 2u * p), pi = sign_of(k_compact_pilots, 2u * p + 1u);
            const double rr = w->channel_re[k] * pr - w->channel_im[k] * pi;
            const double ri = w->channel_re[k] * pi + w->channel_im[k] * pr;
            const double a = w->re[COMPACT_FIRST_BIN + k], b = w->im[COMPACT_FIRST_BIN + k];
            zr[p] = a * rr + b * ri;
            zi[p] = b * rr - a * ri;
        }
        bound_votes(zr, zi, COMPACT_PILOTS);
        /* The delay at which the pilots add up best, and the phase they then share. */
        double best = -1.0, tau = 0.0, phase = 0.0;
        for (uint32_t t = 0; t < TIMING_STEPS; ++t) {
            const double delay = -8.0 + 0.125 * (double)t;
            double sr = 0.0, si = 0.0;
            for (uint32_t p = 0; p < COMPACT_PILOTS; ++p) {
                const double a = COMPACT_TWO_PI * delay *
                                 (double)(COMPACT_FIRST_BIN + p * COMPACT_PILOT_EVERY) / (double)COMPACT_FFT;
                const double c = cos(a), d = sin(a);
                sr += zr[p] * c - zi[p] * d;
                si += zr[p] * d + zi[p] * c;
            }
            const double score = sr * sr + si * si;
            if (score > best) {
                best = score;
                tau = delay;
                phase = atan2(si, sr);
            }
        }
        /* When the pilots fit worse than the training symbols did, trust the whole symbol less. */
        double residual = 0.0;
        for (uint32_t pass = 0, data = 0; pass < 2; ++pass) {
            const double worse = pass == 0 ? 1.0 : fmax(1.0, residual / (double)COMPACT_PILOTS / 2.0);
            uint32_t p = 0;
            for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
                const bool is_pilot = k % COMPACT_PILOT_EVERY == 0;
                if (is_pilot != (pass == 0)) {
                    continue;
                }
                const double a =
                    phase - COMPACT_TWO_PI * (double)(COMPACT_FIRST_BIN + k) * tau / (double)COMPACT_FFT;
                const double c = cos(a), d = sin(a);
                const double hr = w->channel_re[k] * c - w->channel_im[k] * d;
                const double hi = w->channel_re[k] * d + w->channel_im[k] * c;
                const double yr = w->re[COMPACT_FIRST_BIN + k], yi = w->im[COMPACT_FIRST_BIN + k];
                if (is_pilot) {
                    const double pr = sign_of(k_compact_pilots, 2u * p);
                    const double pi = sign_of(k_compact_pilots, 2u * p + 1u);
                    const double er = yr - (hr * pr - hi * pi), ei = yi - (hr * pi + hi * pr);
                    residual += (er * er + ei * ei) / w->noise[k];
                    p++;
                } else {
                    const double weight = sqrt(2.0) / (w->noise[k] * worse);
                    double *out = llr + 2u * (COMPACT_DATA * s + data);
                    out[0] = (yr * hr + yi * hi) * weight;
                    out[1] = (yi * hr - yr * hi) * weight;
                    data++;
                }
            }
        }
    }
}

void compact_measure(compact_work_t *w, uint32_t channel) {
    compact_path_t *path = &w->path[channel];
    /* estimate_channel left the mean of the two estimates; get the second one back. */
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        w->channel_re[k] = 2.0 * w->channel_re[k] - w->first_re[k];
        w->channel_im[k] = 2.0 * w->channel_im[k] - w->first_im[k];
    }
    /* Undo what is left of a steady delay, then the common phase. */
    const double step = COMPACT_TWO_PI * training_slip(w) / (double)COMPACT_FFT;
    double sr = 0.0, si = 0.0;
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        const double a = step * (double)(COMPACT_FIRST_BIN + k), c = cos(a), d = sin(a);
        const double re = w->channel_re[k] * c - w->channel_im[k] * d;
        const double im = w->channel_re[k] * d + w->channel_im[k] * c;
        w->channel_re[k] = re;
        w->channel_im[k] = im;
        sr += re * w->first_re[k] + im * w->first_im[k];
        si += im * w->first_re[k] - re * w->first_im[k];
    }
    const double size = fmax(hypot(sr, si), 1e-300), c = sr / size, d = si / size;
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        const double re = w->channel_re[k] * c + w->channel_im[k] * d;
        const double im = w->channel_im[k] * c - w->channel_re[k] * d;
        w->channel_re[k] = re;
        w->channel_im[k] = im;
        path->change_re[k] = re - w->first_re[k];
        path->change_im[k] = im - w->first_im[k];
    }
    estimate_channel(w);
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        const double power = w->channel_re[k] * w->channel_re[k] + w->channel_im[k] * w->channel_im[k];
        const double root = fmax(sqrt(power), 1e-300);
        path->re[k] = w->channel_re[k] / root;
        path->im[k] = w->channel_im[k] / root;
        /* The mean of two estimates still holds half of one's noise. */
        path->snr[k] = fmax(power - 0.5 * w->noise[k], 1e-3 * power) / w->noise[k];
    }
}

/* The flat channel's ratio that carries as much as these. */
static double flat_snr(const double *snr) {
    double bits = 0.0;
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        bits += log2(1.0 + snr[k]);
    }
    return exp2(bits / (double)COMPACT_CARRIERS) - 1.0;
}

/* The ratios left when the two channels are added in proportion to their ratios, as the bulk receiver adds
 * them. Independent noise adds up in power, and then so do the ratios; noise the channels share adds up
 * like the signal. Noise that would cancel is not counted on. */
static void add_paths(const compact_path_t *a, const compact_path_t *b, double *snr) {
    const int half = NOISE_SPAN / 2;
    for (int k = 0; k < COMPACT_CARRIERS; ++k) {
        double power_a = 0.0, power_b = 0.0, shared_power = 0.0;
        for (int j = k - half; j <= k + half; ++j) {
            if (j >= 0 && j < COMPACT_CARRIERS) {
                /* Each channel's noise by its own signal's phase on that carrier, as it enters the sum.
                 * So a second channel that is only a later copy of the first, noise and all, counts for
                 * nothing. The span is short enough to follow noise that arrives at another time. */
                const double ar = a->change_re[j] * a->re[j] + a->change_im[j] * a->im[j];
                const double ai = a->change_im[j] * a->re[j] - a->change_re[j] * a->im[j];
                const double br = b->change_re[j] * b->re[j] + b->change_im[j] * b->im[j];
                const double bi = b->change_im[j] * b->re[j] - b->change_re[j] * b->im[j];
                power_a += ar * ar + ai * ai;
                power_b += br * br + bi * bi;
                shared_power += ar * br + ai * bi;
            }
        }
        const double both = sqrt(power_a) * sqrt(power_b);
        /* Without any noise there is nothing to tell them apart by, so they count as one. */
        const double shared = both > 0.0 ? fmin(fmax(shared_power / both, 0.0), 1.0) : 1.0;
        const double sum = a->snr[k] + b->snr[k];
        snr[k] = sum > 0.0 ? sum * sum / (sum + 2.0 * shared * sqrt(a->snr[k] * b->snr[k])) : 0.0;
    }
}

double compact_effective_snr_db(const compact_work_t *w, uint32_t channels) {
    double best = 0.0;
    for (uint32_t c = 0; c < CYRINX_CONTROL_RX_MAX_CHANNELS; ++c) {
        if ((channels & (1u << c)) != 0) {
            best = fmax(best, flat_snr(w->path[c].snr));
        }
    }
    if (channels == 3u) {
        double snr[COMPACT_CARRIERS];
        add_paths(&w->path[0], &w->path[1], snr);
        best = fmax(best, flat_snr(snr));
    }
    return 10.0 * log10(fmax(best, 1e-3));
}

bool compact_decide(const double *llr, uint32_t slot, uint8_t *payload, uint32_t *payload_len) {
    const uint32_t coded_len = coded_bits(slot);
    const uint32_t places = 2u * COMPACT_DATA * compact_data_symbols(slot);
    const uint16_t *order = interleaver(slot);
    double soft[2 * MAX_STEPS];
    memset(soft, 0, sizeof soft);
    for (uint32_t i = 0; i < places; ++i) {
        soft[i % coded_len] += llr[order[i]];
    }

    /* Viterbi. A state holds the last six bits, newest highest, so state t is reached from
     * (t << 1) & 63 with either lowest bit, on input bit t >> 5. */
    const uint32_t steps = coded_len / 2u;
    uint64_t from_odd[MAX_STEPS];
    double metric[STATES];
    for (uint32_t s = 0; s < STATES; ++s) {
        metric[s] = s == 0 ? 0.0 : -1e300;
    }
    for (uint32_t i = 0; i < steps; ++i) {
        double next[STATES];
        uint64_t odd = 0;
        for (uint32_t t = 0; t < STATES; ++t) {
            double best = 0.0;
            for (uint32_t low = 0; low < 2; ++low) {
                const uint32_t prev = ((t << 1) & (STATES - 1u)) | low;
                const uint32_t reg = ((t >> 5) << 6) | prev;
                const double v = metric[prev] + (parity(reg & CODE_A) ? -soft[2u * i] : soft[2u * i]) +
                                 (parity(reg & CODE_B) ? -soft[2u * i + 1u] : soft[2u * i + 1u]);
                if (low == 0) {
                    best = v;
                } else if (v > best) {
                    best = v;
                    odd |= (uint64_t)1 << t;
                }
            }
            next[t] = best;
        }
        memcpy(metric, next, sizeof metric);
        from_odd[i] = odd;
    }
    const uint32_t body_len = slot + BODY_EXTRA;
    uint8_t body[MAX_COMPACT_BODY];
    memset(body, 0, sizeof body);
    uint32_t state = 0; /* the tail bits return the coder here */
    for (uint32_t i = steps; i-- > 0;) {
        if (i < 8u * body_len) {
            const uint32_t bit = (state >> 5) ^ packed_bit(k_compact_scrambler, i);
            body[i / 8u] |= (uint8_t)(bit << (7u - i % 8u));
        }
        state = ((state << 1) & (STATES - 1u)) | (uint32_t)((from_odd[i] >> state) & 1u);
    }

    const uint32_t crc_at = 2u + slot;
    const uint32_t crc = (uint32_t)body[crc_at] | ((uint32_t)body[crc_at + 1u] << 8) |
                         ((uint32_t)body[crc_at + 2u] << 16) | ((uint32_t)body[crc_at + 3u] << 24);
    if (cyrinx_bulk_crc32(body, crc_at) != crc || body[0] != MESSAGE_TYPE || body[1] > slot) {
        return false;
    }
    for (uint32_t i = 2u + body[1]; i < crc_at; ++i) {
        if (body[i] != 0) {
            return false;
        }
    }
    *payload_len = body[1];
    memcpy(payload, body + 2, body[1]);
    return true;
}
