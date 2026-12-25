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
#include <stdlib.h>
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

/* For the second attempt at a frame. Delays are in samples after the located start; echoes are looked for
 * from RESCUE_EARLY before it to RESCUE_LATE after, and noise where little sound can arrive. */
enum {
    RESCUE_EARLY = 400, /* 8.3 ms: the start can be timed by an echo louder than the direct sound */
    RESCUE_LATE = 3584,
    /* Noise is measured from RESCUE_NOISE to RESCUE_QUIET before the start. An early direct sound falls in
     * there on few delays, and the median passes over them. */
    RESCUE_NOISE = 500,
    RESCUE_QUIET = 64,
    RESCUE_SMOOTH = 129 /* carriers averaged for the smooth response */
};
#define MEDIAN_OF_TWO 0.839 /* median over mean of the average of two noise powers */
#define SOUND_SPEED 343.0
#define SAMPLE_RATE 48000.0
/* Spread of the clocks' difference that the prediction allows for. */
#define CLOCK_SPREAD 35e-6
/* How far a hand at 10 cm/s has moved by each data symbol since the second training symbol, metres RMS. */
static const double k_moved[COMPACT_MAX_DATA_SYMBOLS] = {0.015, 0.022, 0.028, 0.032};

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

/* ---------------- The second attempt ---------------- */

/* compact_soft_bits takes the channel from the training symbols and lets it change by one delay and one
 * phase. When a device moves at 10 cm/s every echo changes at a rate of its own, and by the last symbols
 * little of that channel is left. How much sound arrives at each delay stays much the same, though. That
 * pattern says how alike the channel is on neighbouring carriers, and so how to fill in the carriers between
 * a symbol's own pilots (a Wiener filter). What the second training symbol still says about the channel is
 * the starting point, trusted less at higher frequencies and in later symbols. */

static int by_value(const void *a, const void *b) {
    const double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

/* Undo what reading COMPACT_BACKOFF early does to carrier k's phase, and the smooth response. */
static void level_carrier(const compact_rescue_t *r, uint32_t k, double *re, double *im) {
    const double a = COMPACT_TWO_PI * (double)(((COMPACT_FIRST_BIN + k) * COMPACT_BACKOFF) % COMPACT_FFT) /
                     (double)COMPACT_FFT;
    const double c = cos(a) / r->gain[k], d = sin(a) / r->gain[k];
    const double x = *re, y = *im;
    *re = x * c - y * d;
    *im = x * d + y * c;
}

/* From both training estimates: the smooth response, and the power at each delay with its noise removed,
 * adding up to 1. Returns the noise on a carrier against the signal's mean power, or 0 when there is no
 * signal. */
static double delay_profile(compact_work_t *w, cyrinx_rfft_plan *plan) {
    compact_rescue_t *r = &w->rescue;
    double power[COMPACT_CARRIERS], mean = 0.0;
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        power[k] = 0.5 * (w->first_re[k] * w->first_re[k] + w->first_im[k] * w->first_im[k] +
                          w->channel_re[k] * w->channel_re[k] + w->channel_im[k] * w->channel_im[k]);
        mean += power[k] / (double)COMPACT_CARRIERS;
    }
    if (!(mean > 1e-30) || !isfinite(mean)) {
        return 0.0;
    }
    for (int k = 0; k < COMPACT_CARRIERS; ++k) {
        double sum = 0.0;
        for (int j = k - RESCUE_SMOOTH / 2; j <= k + RESCUE_SMOOTH / 2; ++j) {
            sum += power[j < 0 ? 0 : (j < COMPACT_CARRIERS ? j : COMPACT_CARRIERS - 1)];
        }
        r->gain[k] = sqrt(fmax(0.03 * mean, sum / (double)RESCUE_SMOOTH));
    }
    memset(r->profile, 0, sizeof r->profile);
    for (uint32_t s = 0; s < COMPACT_TRAINING; ++s) {
        double *hr = s == 0 ? w->first_re : w->channel_re;
        double *hi = s == 0 ? w->first_im : w->channel_im;
        for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
            level_carrier(r, k, &hr[k], &hi[k]);
        }
        /* The response at delay d is the inverse transform of the carriers, a + ib. With A and B the
         * transforms of a and b, it is conj(A[d] - i B[d]) / N, and A and B come from real transforms. */
        for (uint32_t part = 0; part < 2; ++part) {
            memset(w->time, 0, sizeof w->time);
            memcpy(w->time, part == 0 ? hr : hi, COMPACT_CARRIERS * sizeof(double));
            if (part == 0) {
                cyrinx_rfft(plan, w->time, w->re, w->im);
            } else {
                cyrinx_rfft(plan, w->time, r->spare_re, r->spare_im);
            }
        }
        for (uint32_t d = 0; d < COMPACT_FFT; ++d) {
            const uint32_t at = d <= COMPACT_FFT / 2 ? d : COMPACT_FFT - d;
            const double sign = d <= COMPACT_FFT / 2 ? 1.0 : -1.0;
            const double re = w->re[at] + sign * r->spare_im[at];
            const double im = sign * w->im[at] - r->spare_re[at];
            r->profile[d] += (re * re + im * im) / (2.0 * (double)COMPACT_FFT * (double)COMPACT_CARRIERS);
        }
    }
    double quiet[RESCUE_NOISE - RESCUE_QUIET];
    const uint32_t count = RESCUE_NOISE - RESCUE_QUIET;
    memcpy(quiet, r->profile + COMPACT_FFT - RESCUE_NOISE, sizeof quiet);
    qsort(quiet, count, sizeof quiet[0], by_value);
    const double noise = 0.5 * (quiet[count / 2 - 1] + quiet[count / 2]) / MEDIAN_OF_TWO;
    double sum = 0.0;
    for (uint32_t d = 0; d < COMPACT_FFT; ++d) {
        const bool used = d <= RESCUE_LATE || d >= COMPACT_FFT - RESCUE_EARLY;
        r->profile[d] = used ? fmax(r->profile[d] - noise, 0.0) : 0.0;
        sum += r->profile[d];
    }
    if (!(sum > 1e-6)) {
        return 0.0;
    }
    for (uint32_t d = 0; d < COMPACT_FFT; ++d) {
        r->profile[d] /= sum;
    }
    return fmin(fmax((double)COMPACT_FFT * noise, 0.02), 0.35);
}

/* How alike the channel is on carriers k and j: the profile's transform at k - j. */
static void agreement(const compact_rescue_t *r, uint32_t k, uint32_t j, double *re, double *im) {
    *re = r->agree_re[k >= j ? k - j : j - k];
    *im = k >= j ? r->agree_im[k - j] : -r->agree_im[j - k];
}

/* Solve L y = b in place, for the factor L that factor_pilots left. */
static void solve_down(const compact_rescue_t *r, double *re, double *im) {
    for (uint32_t i = 0; i < COMPACT_PILOTS; ++i) {
        double x = re[i], y = im[i];
        for (uint32_t j = 0; j < i; ++j) {
            x -= r->factor_re[i][j] * re[j] - r->factor_im[i][j] * im[j];
            y -= r->factor_re[i][j] * im[j] + r->factor_im[i][j] * re[j];
        }
        re[i] = x / r->factor_re[i][i];
        im[i] = y / r->factor_re[i][i];
    }
}

/* Solve L* x = y in place, L* being the conjugate transpose. */
static void solve_up(const compact_rescue_t *r, double *re, double *im) {
    for (uint32_t i = COMPACT_PILOTS; i-- > 0;) {
        double x = re[i], y = im[i];
        for (uint32_t j = i + 1u; j < COMPACT_PILOTS; ++j) {
            x -= r->factor_re[j][i] * re[j] + r->factor_im[j][i] * im[j];
            y -= r->factor_re[j][i] * im[j] - r->factor_im[j][i] * re[j];
        }
        re[i] = x / r->factor_re[i][i];
        im[i] = y / r->factor_re[i][i];
    }
}

/* Cholesky factor of the pilots' agreement plus noise, and how unsure each carrier stays given them. */
static bool factor_pilots(compact_rescue_t *r, double noise) {
    for (uint32_t i = 0; i < COMPACT_PILOTS; ++i) {
        for (uint32_t j = 0; j <= i; ++j) {
            double x, y;
            agreement(r, i * COMPACT_PILOT_EVERY, j * COMPACT_PILOT_EVERY, &x, &y);
            x += i == j ? noise : 0.0;
            for (uint32_t m = 0; m < j; ++m) {
                x -= r->factor_re[i][m] * r->factor_re[j][m] + r->factor_im[i][m] * r->factor_im[j][m];
                y -= r->factor_im[i][m] * r->factor_re[j][m] - r->factor_re[i][m] * r->factor_im[j][m];
            }
            if (i == j) {
                if (!(x > 0.0)) {
                    return false;
                }
                r->factor_re[i][i] = sqrt(x);
                r->factor_im[i][i] = 0.0;
            } else {
                r->factor_re[i][j] = x / r->factor_re[j][j];
                r->factor_im[i][j] = y / r->factor_re[j][j];
            }
        }
    }
    for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
        double re[COMPACT_PILOTS], im[COMPACT_PILOTS], known = 0.0;
        for (uint32_t p = 0; p < COMPACT_PILOTS; ++p) {
            agreement(r, p * COMPACT_PILOT_EVERY, k, &re[p], &im[p]);
        }
        solve_down(r, re, im);
        for (uint32_t p = 0; p < COMPACT_PILOTS; ++p) {
            known += re[p] * re[p] + im[p] * im[p];
        }
        r->unsure[k] = fmax(1.0 - known, 0.0);
    }
    return true;
}

bool compact_rescue_bits(compact_work_t *w, cyrinx_rfft_plan *plan, const float *frame, uint32_t data_symbols,
                         double *llr) {
    compact_rescue_t *r = &w->rescue;
    /* As the samples came, without removing a slip: one measured early in the frame need not go on. */
    const float *symbols = frame + COMPACT_CHIRP + COMPACT_GAP - COMPACT_BACKOFF;
    training_estimates(w, plan, symbols);
    const double noise = delay_profile(w, plan);
    if (noise <= 0.0) {
        return false;
    }
    cyrinx_rfft(plan, r->profile, w->re, w->im);
    memcpy(r->agree_re, w->re, sizeof r->agree_re);
    memcpy(r->agree_im, w->im, sizeof r->agree_im);
    if (!factor_pilots(r, noise)) {
        return false;
    }
    for (uint32_t s = 0; s < data_symbols; ++s) {
        symbol_spectrum(w, plan, symbols, COMPACT_TRAINING + s);
        const double moved = k_moved[s] / SOUND_SPEED;
        const double drift = (double)((s + 1u) * COMPACT_SYMBOL) / SAMPLE_RATE * CLOCK_SPREAD;
        const double spread = moved * moved / 3.0 + drift * drift; /* of a path's delay, s^2 */
        double from_training[COMPACT_CARRIERS], open[COMPACT_CARRIERS];
        for (uint32_t k = 0; k < COMPACT_CARRIERS; ++k) {
            const double omega =
                COMPACT_TWO_PI * SAMPLE_RATE * (double)(COMPACT_FIRST_BIN + k) / (double)COMPACT_FFT;
            const double rho = exp(-0.5 * omega * omega * spread);
            from_training[k] = rho / (1.0 + noise);
            open[k] = sqrt(1.0 - rho * rho / (1.0 + noise));
            level_carrier(r, k, &w->re[COMPACT_FIRST_BIN + k], &w->im[COMPACT_FIRST_BIN + k]);
        }
        double ur[COMPACT_PILOTS], ui[COMPACT_PILOTS];
        for (uint32_t p = 0; p < COMPACT_PILOTS; ++p) {
            const uint32_t k = p * COMPACT_PILOT_EVERY;
            const double pr = sign_of(k_compact_pilots, 2u * p), pi = sign_of(k_compact_pilots, 2u * p + 1u);
            const double a = w->re[COMPACT_FIRST_BIN + k], b = w->im[COMPACT_FIRST_BIN + k];
            ur[p] = (a * pr + b * pi - from_training[k] * w->channel_re[k]) / open[k];
            ui[p] = (b * pr - a * pi - from_training[k] * w->channel_im[k]) / open[k];
        }
        solve_down(r, ur, ui);
        solve_up(r, ur, ui);
        for (uint32_t k = 0, data = 0; k < COMPACT_CARRIERS; ++k) {
            if (k % COMPACT_PILOT_EVERY == 0) {
                continue;
            }
            double hr = 0.0, hi = 0.0;
            for (uint32_t p = 0; p < COMPACT_PILOTS; ++p) {
                double x, y;
                agreement(r, k, p * COMPACT_PILOT_EVERY, &x, &y);
                hr += x * ur[p] - y * ui[p];
                hi += x * ui[p] + y * ur[p];
            }
            hr = from_training[k] * w->channel_re[k] + open[k] * hr;
            hi = from_training[k] * w->channel_im[k] + open[k] * hi;
            const double yr = w->re[COMPACT_FIRST_BIN + k], yi = w->im[COMPACT_FIRST_BIN + k];
            const double weight = 2.0 * sqrt(2.0) / (noise + open[k] * open[k] * r->unsure[k]);
            double *out = llr + 2u * (COMPACT_DATA * s + data);
            out[0] += (yr * hr + yi * hi) * weight;
            out[1] += (yi * hr - yr * hi) * weight;
            data++;
        }
    }
    return true;
}
