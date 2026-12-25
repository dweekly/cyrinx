/* The echo-following receiver (CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL).
 *
 * The clock-corrected receiver measures the channel once, from the two training symbols, and holds it for
 * the frame. When a device or anything near it moves, echoes change length by a good part of a wavelength
 * within the frame, and that channel goes stale. This receiver runs only when the other leaves a frame
 * unfinished, and estimates a channel for every symbol:
 *
 * - The capture is read so that the direct sound stands still ("steady"), because all of it moves together.
 *   A second view reads the capture as it is, for when there is no direct sound to follow.
 * - Every delay (tap) of the channel is a random number whose size comes from the training symbols, and which
 *   changes from symbol to symbol as fast as a speed in metres a second allows. Taps by the direct sound are
 *   mostly fixed. The most likely channel given what was heard is a linear problem, solved by conjugate
 *   gradients.
 * - Pilots alone say too little: they are eight bins apart, so echoes 21 ms apart look alike. So the
 * decoder's guess at each data bit, and how sure it is, feeds back into the channel estimate, in rounds.
 * Blocks whose CRC matches are kept, and their bits are known from then on.
 *
 * Two microphones each have a channel of their own and share the bits. scratch/moving/README.md has the
 * reasons, the experiments and the results. All memory belongs to the call. */
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_fft.h"
#include "cyrinx_bulk_internal.h"

#define ECHO_PI 3.14159265358979323846264338327950288
#define ECHO_SOUND 343.0  /* metres a second */
#define ECHO_STILL 0.97   /* share of the direct sound's power that does not change */
#define ECHO_CLOSE 1e-3   /* solver: stop at this share of the first residual */
#define ECHO_ITERATIONS 6 /* solver: at most; more changed no result worth having */
#define ECHO_RANKING 4    /* the same, when only ranking speeds */
#define ECHO_SURE 60.0    /* log-likelihood ratio of a bit that is known */
enum {
    ECHO_SYMBOLS = 64, /* training and data symbols in a frame, at most */
    ECHO_GROUP = 16,   /* bins that share one correlation between symbols */
    /* When to stop. Of the 246 simulated frames to which 24 rounds a start added blocks, 235 got their first
     * new one within four rounds. A further limit of 64 solutions of the channel for each microphone cost 10
     * of 471 whole frames on 618 recordings. */
    ECHO_ROUNDS = 20, /* of all starts together, without a quick start that failed */
    ECHO_QUICK = 3,   /* of the quick start, without any valid block */
    ECHO_FIRST = 6,   /* of the others, without any valid block */
    ECHO_STALE = 4,   /* without a new one, once settled: another start may still find it */
    ECHO_STARTS = 5,
    ECHO_SPEEDS = 8,
    ECHO_NOISES = 3,
    ECHO_NEAR = 10,   /* taps either side of the direct sound that count as it */
    ECHO_REACH = 32,  /* the furthest the direct sound is followed, samples */
    ECHO_STEP = 4,    /* steps to a sample while following it */
    ECHO_ALWAYS = -2, /* owner of a coded bit that no payload changes */
    ECHO_NOBODY = -1  /* owner of a coded bit that depends on two blocks */
};
static const double echo_speeds[ECHO_SPEEDS] = {0.0, .001, .003, .006, .01, .02, .04, .1};
static const double echo_noises[ECHO_NOISES] = {.1, .02, .004};
/* Less sure than this after a round, with no valid block, the quick start is dropped. In 45 simulated rooms
 * it would nearly always have failed, except on phones moving at 10 cm/s. */
#define ECHO_ASTRAY 0.3
#define ECHO_SETTLED 0.02 /* data points surer than this on average: 0 is certain, 1 unknown */

/* ---- Memory ---- */

typedef struct {
    void *block[128];
    int count, failed;
} echo_arena;

static void *echo_bytes(echo_arena *a, size_t n) {
    void *p = a->count < 128 ? calloc(n, 1) : NULL;
    if (p == NULL)
        a->failed = 1;
    else
        a->block[a->count++] = p;
    return p;
}

static double *echo_new(echo_arena *a, size_t n) {
    return n <= SIZE_MAX / sizeof(double) ? (double *)echo_bytes(a, n * sizeof(double)) : NULL;
}

static float *echo_new_float(echo_arena *a, size_t n) {
    return n <= SIZE_MAX / sizeof(float) ? (float *)echo_bytes(a, n * sizeof(float)) : NULL;
}

typedef struct {
    double *re, *im;
} echo_complex;

static echo_complex echo_new_complex(echo_arena *a, size_t n) {
    echo_complex z = {echo_new(a, n), echo_new(a, n)};
    return z;
}

/* ---- Small tools ---- */

/* Running mean over an odd window, the ends repeated. `sum` holds n + w + 1. */
static void echo_box(const double *x, int n, int w, double *out, double *sum) {
    int h = w / 2;
    sum[0] = 0.0;
    for (int i = 0; i < n + 2 * h; ++i)
        sum[i + 1] = sum[i] + x[i < h ? 0 : i - h >= n ? n - 1 : i - h];
    for (int i = 0; i < n; ++i)
        out[i] = (sum[i + w] - sum[i]) / w;
}

static int echo_compare(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

/* Eigenvalues (in d) and vectors (columns of v) of a symmetric matrix, by Jacobi rotations. */
static void echo_eigen(double *a, int n, double *d, double *v) {
    for (int i = 0; i < n * n; ++i)
        v[i] = i % (n + 1) == 0;
    for (int sweep = 0; sweep < 12; ++sweep) {
        double off = 0.0, all = 0.0;
        for (int i = 0; i < n; ++i)
            for (int j = 0; j < n; ++j) {
                all += a[i * n + j] * a[i * n + j];
                off += i == j ? 0.0 : a[i * n + j] * a[i * n + j];
            }
        if (off <= 1e-16 * all)
            break;
        for (int p = 0; p < n; ++p)
            for (int q = p + 1; q < n; ++q) {
                double apq = a[p * n + q];
                if (apq == 0.0)
                    continue;
                double theta = (a[q * n + q] - a[p * n + p]) / (2.0 * apq);
                double t = (theta >= 0.0 ? 1.0 : -1.0) / (fabs(theta) + sqrt(theta * theta + 1.0));
                double c = 1.0 / sqrt(t * t + 1.0), s = t * c;
                for (int k = 0; k < n; ++k) {
                    double x = a[k * n + p], y = a[k * n + q];
                    a[k * n + p] = c * x - s * y, a[k * n + q] = s * x + c * y;
                }
                for (int k = 0; k < n; ++k) {
                    double x = a[p * n + k], y = a[q * n + k];
                    a[p * n + k] = c * x - s * y, a[q * n + k] = s * x + c * y;
                    x = v[k * n + p], y = v[k * n + q];
                    v[k * n + p] = c * x - s * y, v[k * n + q] = s * x + c * y;
                }
            }
    }
    for (int i = 0; i < n; ++i)
        d[i] = a[i * n + i];
}

/* A natural cubic through (i, y[i]), straight beyond the ends: second derivatives in c. */
static void echo_spline(const double *y, int n, double *c) {
    double u[ECHO_SYMBOLS] = {0.0}, w[ECHO_SYMBOLS] = {0.0};
    c[0] = c[n - 1] = 0.0;
    for (int i = 1; i < n - 1; ++i) {
        double p = 4.0 - w[i - 1];
        w[i] = 1.0 / p;
        u[i] = (6.0 * (y[i + 1] - 2.0 * y[i] + y[i - 1]) - u[i - 1]) / p;
    }
    for (int i = n - 2; i > 0; --i)
        c[i] = u[i] - w[i] * c[i + 1];
}

static double echo_curve(const double *y, const double *c, int n, double t) {
    if (t <= 0.0)
        return y[0] + t * (y[1] - y[0] - c[1] / 6.0);
    if (t >= n - 1)
        return y[n - 1] + (t - (n - 1)) * (y[n - 1] - y[n - 2] + c[n - 2] / 6.0);
    int i = (int)t;
    double b = t - i, a = 1.0 - b;
    return a * y[i] + b * y[i + 1] + ((a * a * a - a) * c[i] + (b * b * b - b) * c[i + 1]) / 6.0;
}

/* ---- Room: the channel in every symbol ----
 *
 * Every symbol goes through the same arithmetic, so the solver keeps them side by side: a value for
 * tap t or bin k is a row of `lanes` floats, lane 0 for the fixed taps and lane s + 1 for symbol s.
 * Compilers turn the short loops over lanes into vector instructions. */

typedef struct {
    int S, n, N, lo, groups, solves, lanes;
    double seconds, sr;       /* from one symbol to the next; samples a second */
    const float *amp;         /* square roots of tap powers: lane 0 fixed, the rest moving */
    float *root[ECHO_SPEEDS]; /* per group of bins: S rows by column j, then S rows by symbol s */
    cyrinx_rfft_plan *forward;
    cyrinx_irfft_plan *inverse;
    double *tap, *fre, *fim;      /* one transform's worth, for the callers below */
    float *turn;                  /* cos and -sin of 2 pi k / N, k < N */
    float *zr, *zi, *qr, *qi;     /* transform buffers */
    float *hr, *hi, *wr, *wi, *w; /* n rows: channel, weighted data, weights */
    float *r, *y, *d, *a;         /* N rows */
} echo_room;

static int echo_root(echo_room *m, echo_arena *arena, int speed) {
    if (m->root[speed] != NULL)
        return 0;
    const int S = m->S, L = m->lanes;
    float *out = m->root[speed] = echo_new_float(arena, (size_t)m->groups * 2 * S * L);
    if (out == NULL)
        return -1;
    double R[ECHO_SYMBOLS * ECHO_SYMBOLS];
    for (int g = 0; g < m->groups; ++g, out += 2 * S * L) {
        int bin = g * ECHO_GROUP + ECHO_GROUP / 2 < m->n ? g * ECHO_GROUP + ECHO_GROUP / 2 : m->n - 1;
        double turn =
            2.0 * ECHO_PI * (m->lo + bin) * m->sr / m->N * echo_speeds[speed] * m->seconds / ECHO_SOUND;
        for (int i = 0; i < S; ++i)
            for (int j = 0; j <= i; ++j) { /* Cholesky */
                double z = turn * (i - j), k = z == 0.0 ? 1.0 : sin(z) / z;
                k += i == j ? 1e-6 : 0.0;
                for (int q = 0; q < j; ++q)
                    k -= R[i * S + q] * R[j * S + q];
                R[i * S + j] = i == j ? sqrt(k > 1e-9 ? k : 1e-9) : k / R[j * S + j];
                out[j * L + i + 1] = (float)R[i * S + j];
                out[(S + i) * L + j + 1] = (float)R[i * S + j];
            }
    }
    return 0;
}

/* Forward complex transform of N / 2 rows, in place of z; q is scratch. Stockham, radix 4 then 2. */
static void echo_transform(const echo_room *m, float *restrict zr, float *restrict zi, float *restrict qr,
                           float *restrict qi) {
    const int half = m->N / 2, L = m->lanes;
    float *xr = zr, *xi = zi, *yr = qr, *yi = qi;
    int len = half, stride = 1;
    for (; len >= 4; len /= 4, stride *= 4) {
        const int quarter = len / 4;
        for (int p = 0; p < quarter; ++p) {
            const float *t = m->turn + 2 * (size_t)(m->N / len) * p;
            const float *t2 = m->turn + 4 * (size_t)(m->N / len) * p,
                        *t3 = m->turn + 6 * (size_t)(m->N / len) * p;
            const float c1 = t[0], s1 = t[1], c2 = t2[0], s2 = t2[1], c3 = t3[0], s3 = t3[1];
            const size_t row = (size_t)stride * L, in = row * p, out = row * 4 * p, leg = row * quarter;
            for (size_t i = 0; i < row; i += 8)
                for (size_t l = i; l < i + 8; ++l) {
                    float ar = xr[in + l], ai = xi[in + l], br = xr[in + leg + l], bi = xi[in + leg + l];
                    float cr = xr[in + 2 * leg + l], ci = xi[in + 2 * leg + l];
                    float dr = xr[in + 3 * leg + l], di = xi[in + 3 * leg + l];
                    float er = ar + cr, ei = ai + ci, fr = ar - cr, fi = ai - ci;
                    float gr = br + dr, gi = bi + di, kr = bi - di, ki = dr - br; /* -j (b - d) */
                    float ur = fr + kr, ui = fi + ki, vr = er - gr, vi = ei - gi, wr = fr - kr, wi = fi - ki;
                    yr[out + l] = er + gr, yi[out + l] = ei + gi;
                    yr[out + row + l] = c1 * ur - s1 * ui, yi[out + row + l] = c1 * ui + s1 * ur;
                    yr[out + 2 * row + l] = c2 * vr - s2 * vi, yi[out + 2 * row + l] = c2 * vi + s2 * vr;
                    yr[out + 3 * row + l] = c3 * wr - s3 * wi, yi[out + 3 * row + l] = c3 * wi + s3 * wr;
                }
        }
        float *tr = xr, *ti = xi;
        xr = yr, xi = yi, yr = tr, yi = ti;
    }
    if (len == 2) {
        const size_t row = (size_t)stride * L;
        for (size_t l = 0; l < row; ++l) {
            float ar = xr[l], ai = xi[l], br = xr[row + l], bi = xi[row + l];
            yr[l] = ar + br, yi[l] = ai + bi, yr[row + l] = ar - br, yi[row + l] = ai - bi;
        }
        float *tr = xr, *ti = xi;
        xr = yr, xi = yi, yr = tr, yi = ti;
    }
    if (xr != zr) {
        memcpy(zr, xr, (size_t)half * L * sizeof *zr);
        memcpy(zi, xi, (size_t)half * L * sizeof *zi);
    }
}

/* u: N rows of unit normals. Leaves the channel in hr, hi (lane 0 holds the fixed part alone). */
static void echo_channel_rows(echo_room *m, int speed, const float *u) {
    const int S = m->S, L = m->lanes, half = m->N / 2;
    for (int t = 0; t < half; ++t)
        for (int l = 0; l < L; ++l) {
            size_t i = (size_t)2 * t * L + l;
            m->zr[(size_t)t * L + l] = m->amp[i] * u[i];
            m->zi[(size_t)t * L + l] = m->amp[i + L] * u[i + L];
        }
    echo_transform(m, m->zr, m->zi, m->qr, m->qi);
    for (int k = 0; k < m->n; ++k) {
        /* bin b of the real transform, from bins b and N / 2 - b of the packed one */
        const int b = m->lo + k;
        const float c = 0.5f * m->turn[2 * b], s = 0.5f * m->turn[2 * b + 1];
        const float *pr = m->zr + (size_t)b * L, *pi = m->zi + (size_t)b * L;
        const float *or_ = m->zr + (size_t)(half - b) * L, *oi = m->zi + (size_t)(half - b) * L;
        float br[ECHO_SYMBOLS + 8], bi[ECHO_SYMBOLS + 8];
        for (int l = 0; l < L; ++l) {
            float er = pr[l] + or_[l], ei = pi[l] - oi[l], dr = pi[l] + oi[l], di = or_[l] - pr[l];
            br[l] = 0.5f * er + c * dr - s * di, bi[l] = 0.5f * ei + c * di + s * dr;
        }
        float *hr = m->hr + (size_t)k * L, *hi = m->hi + (size_t)k * L;
        const float *R = m->root[speed] + (size_t)(k / ECHO_GROUP) * 2 * S * L;
        for (int l = 0; l < L; ++l)
            hr[l] = br[0], hi[l] = bi[0];
        for (int j = 0; j < S; ++j)
            for (int l = 0; l < L; ++l)
                hr[l] += R[j * L + l] * br[j + 1], hi[l] += R[j * L + l] * bi[j + 1];
    }
}

/* The transpose of echo_channel_rows, applied to weights times (vr, vi). */
static void echo_back(echo_room *m, int speed, const float *vr, const float *vi, float *out) {
    const int S = m->S, L = m->lanes, half = m->N / 2;
    const size_t rows = (size_t)half * L;
    for (int k = 0; k < m->n; ++k) {
        const float *R = m->root[speed] + ((size_t)(k / ECHO_GROUP) * 2 + 1) * S * L;
        float *gr = m->wr + (size_t)k * L, *gi = m->wi + (size_t)k * L;
        float sr = 0.0f, si = 0.0f;
        for (int l = 0; l < L; ++l)
            gr[l] = gi[l] = 0.0f;
        for (int s = 0; s < S; ++s) {
            size_t i = (size_t)k * L + s + 1;
            float a = m->w[i] * vr[i], b = m->w[i] * vi[i];
            sr += a, si += b;
            for (int l = 0; l < L; ++l)
                gr[l] += R[s * L + l] * a, gi[l] += R[s * L + l] * b;
        }
        gr[0] = sr, gi[0] = si;
    }
    /* Pack for a transform of half the length, conjugated so that the forward one serves. */
    memset(m->zr, 0, rows * sizeof(float));
    memset(m->zi, 0, rows * sizeof(float));
    for (int k = 0; k < m->n; ++k) {
        const int b = m->lo + k;
        const float c = m->turn[2 * b], s = -m->turn[2 * b + 1]; /* e^(+j 2 pi b / N) */
        const float *gr = m->wr + (size_t)k * L, *gi = m->wi + (size_t)k * L;
        float *pr = m->zr + (size_t)b * L, *pi = m->zi + (size_t)b * L;
        float *or_ = m->zr + (size_t)(half - b) * L, *oi = m->zi + (size_t)(half - b) * L;
        for (int l = 0; l < L; ++l) {
            /* z[b] += g (1 + j e), z[N/2 - b] += conj(g) (1 + j e'), with e' = -conj(e) */
            float ar = gr[l] * (1.0f - s) - gi[l] * c, ai = gi[l] * (1.0f - s) + gr[l] * c;
            float dr = gr[l] * (1.0f + s) + gi[l] * c, di = -gi[l] * (1.0f + s) + gr[l] * c;
            pr[l] += 0.5f * ar, pi[l] -= 0.5f * ai;
            or_[l] += 0.5f * dr, oi[l] -= 0.5f * di;
        }
    }
    echo_transform(m, m->zr, m->zi, m->qr, m->qi);
    for (int t = 0; t < half; ++t)
        for (int l = 0; l < L; ++l) {
            size_t i = (size_t)2 * t * L + l;
            out[i] = m->amp[i] * m->zr[(size_t)t * L + l];
            out[i + L] = -m->amp[i + L] * m->zi[(size_t)t * L + l];
        }
}

static double echo_dot(const float *a, const float *b, size_t n) {
    double all = 0.0;
    for (size_t i = 0; i < n; i += 512) {
        float sum[8] = {0.0f};
        for (size_t j = i; j < i + 512 && j < n; j += 8)
            for (int l = 0; l < 8; ++l)
                sum[l] += a[j + l] * b[j + l];
        for (int l = 0; l < 8; ++l)
            all += sum[l];
    }
    return all;
}

static void echo_channel_out(const echo_room *m, echo_complex H) {
    for (int k = 0; k < m->n; ++k)
        for (int s = 0; s < m->S; ++s) {
            H.re[(size_t)s * m->n + k] = m->hr[(size_t)k * m->lanes + s + 1];
            H.im[(size_t)s * m->n + k] = m->hi[(size_t)k * m->lanes + s + 1];
        }
}

static void echo_channel(echo_room *m, int speed, const float *u, echo_complex H) {
    echo_channel_rows(m, speed, u);
    echo_channel_out(m, H);
}

/* y = r times the inverse that would be exact if the bins seen were evenly spread, when each tap is
 * coupled only to itself in other symbols, and if fixed taps were apart from moving ones. */
static void echo_precondition(echo_room *m, const float *V, const float *lam, float all) {
    const int S = m->S, L = m->lanes;
    float largest = 0.0f;
    for (int e = 0; e < S; ++e)
        largest = fmaxf(largest, lam[e]);
    for (int t = 0; t < m->N; ++t) {
        const float *r = m->r + (size_t)t * L;
        float *y = m->y + (size_t)t * L, q[ECHO_SYMBOLS + 8] = {0.0f};
        const float *amp = m->amp + (size_t)t * L, power = amp[1] * amp[1], fixed = amp[0] * amp[0];
        if (power * largest < 0.1f) { /* a tap this weak would hardly change */
            memcpy(y, r, (size_t)L * sizeof *y);
            y[0] = r[0] / (1.0f + 2.0f * fixed * all);
            continue;
        }
        for (int s = 0; s < S; ++s)
            for (int l = 0; l < L; ++l)
                q[l] += V[s * L + l] * r[s + 1];
        for (int l = 0; l < L; ++l)
            q[l] /= 1.0f + power * lam[l], y[l] = 0.0f;
        for (int e = 0; e < S; ++e)
            for (int l = 0; l < L; ++l)
                y[l] += V[(S + e) * L + l] * q[e];
        y[0] = r[0] / (1.0f + 2.0f * fixed * all);
    }
}

/* Most likely channel H, and its u, given it was `seen` with weights w. `warm`: start from u. */
static void echo_solve(echo_room *m, int speed, echo_complex seen, const double *w, float *u, int warm,
                       int most, echo_complex H) {
    const int S = m->S, L = m->lanes;
    const size_t size = (size_t)m->N * L;
    double M[ECHO_SYMBOLS * ECHO_SYMBOLS] = {0.0}, E[ECHO_SYMBOLS * ECHO_SYMBOLS], values[ECHO_SYMBOLS],
                            all = 0.0;
    float V[2 * ECHO_SYMBOLS * (ECHO_SYMBOLS + 8)] = {0.0f}, lam[ECHO_SYMBOLS + 8] = {0.0f};
    memset(m->hr, 0, (size_t)m->n * L * sizeof(float));
    memset(m->hi, 0, (size_t)m->n * L * sizeof(float));
    for (int g = 0; g < m->groups; ++g) {
        const float *R = m->root[speed] + ((size_t)g * 2 + 1) * S * L;
        for (int s = 0; s < S; ++s) {
            double sum = 0.0;
            for (int k = g * ECHO_GROUP; k < (g + 1) * ECHO_GROUP && k < m->n; ++k) {
                size_t from = (size_t)s * m->n + k, to = (size_t)k * L + s + 1;
                sum += w[from];
                m->w[to] = (float)(2.0 * w[from]); /* of |error|^2, where the prior is half |u|^2 */
                m->hr[to] = (float)seen.re[from], m->hi[to] = (float)seen.im[from];
            }
            all += sum;
            for (int i = 0; i <= s; ++i)
                for (int j = 0; j <= s; ++j)
                    M[i * S + j] += 2.0 * sum * R[s * L + i + 1] * R[s * L + j + 1];
        }
    }
    echo_eigen(M, S, values, E);
    for (int e = 0; e < S; ++e) {
        lam[e] = (float)fmax(values[e], 0.0);
        for (int s = 0; s < S; ++s)
            V[s * L + e] = V[(S + e) * L + s + 1] = (float)E[s * S + e];
    }
    ++m->solves;
    echo_back(m, speed, m->hr, m->hi, m->r);
    echo_precondition(m, V, lam, (float)all);
    double first = echo_dot(m->r, m->y, size), rho = first;
    if (warm) {
        echo_channel_rows(m, speed, u);
        echo_back(m, speed, m->hr, m->hi, m->a);
        for (size_t i = 0; i < size; ++i)
            m->r[i] -= u[i] + m->a[i];
        echo_precondition(m, V, lam, (float)all);
        rho = echo_dot(m->r, m->y, size);
    } else {
        memset(u, 0, size * sizeof *u);
    }
    memcpy(m->d, m->y, size * sizeof *u);
    for (int k = 0; k < most && rho > 0.0; ++k) {
        echo_channel_rows(m, speed, m->d);
        echo_back(m, speed, m->hr, m->hi, m->a);
        for (size_t i = 0; i < size; ++i)
            m->a[i] += m->d[i];
        float step = (float)(rho / echo_dot(m->d, m->a, size));
        for (size_t i = 0; i < size; ++i)
            u[i] += step * m->d[i], m->r[i] -= step * m->a[i];
        echo_precondition(m, V, lam, (float)all);
        double next = echo_dot(m->r, m->y, size);
        if (next < ECHO_CLOSE * first)
            break;
        float keep = (float)(next / rho);
        for (size_t i = 0; i < size; ++i)
            m->d[i] = m->y[i] + keep * m->d[i];
        rho = next;
    }
    echo_channel(m, speed, u, H);
}

/* ---- The code: bits sent, and how sure each one is ---- */

typedef struct {
    const cyrinx_bulk_config *cfg;
    const cyrinx_bulk_geometry *g;
    uint32_t scrambler;
    int steps;                     /* of the encoder */
    int *place;                    /* where output i of the encoder is sent, or -1 if it is not */
    int *owner;                    /* by place: the block that alone fixes this bit, or ECHO_... */
    int out[32];                   /* the two outputs from state 2k with input 0, as a number */
    float *in, *post, (*past)[64]; /* the soft decoder's: two values a step; states' probabilities */
    uint8_t *info, *coded;
} echo_code;

static int echo_parity(unsigned v) {
    v ^= v >> 4, v ^= v >> 2, v ^= v >> 1;
    return (int)(v & 1u);
}

enum { ECHO_BLOCK_BITS = (CYRINX_BULK_CRC_BLOCK + 4) * 8 };

static int echo_code_init(echo_code *c, echo_arena *a, const cyrinx_bulk_config *cfg,
                          const cyrinx_bulk_geometry *g, uint32_t scrambler) {
    const size_t cap = (size_t)g->cap, steps = (size_t)g->info_bits + 6;
    *c = (echo_code){.cfg = cfg, .g = g, .scrambler = scrambler, .steps = (int)steps};
    c->place = echo_bytes(a, 2 * steps * sizeof *c->place), c->owner = echo_bytes(a, cap * sizeof *c->owner);
    c->in = echo_new_float(a, 2 * steps), c->post = echo_new_float(a, 2 * steps);
    c->past = echo_bytes(a, (steps + 1) * sizeof *c->past);
    c->info = echo_bytes(a, steps), c->coded = echo_bytes(a, 2 * steps);
    int64_t *order = echo_bytes(a, cap * sizeof *order);
    if (a->failed)
        return -1;
    cyrinx_detrng_permutation(0x1EAF, order, cap);
    const uint8_t *pattern;
    const size_t length = cyrinx_puncture_pattern(cfg->rate, &pattern);
    size_t sent = 0;
    for (size_t i = 0; i < 2 * steps; ++i) {
        c->place[i] = pattern[i % length] && sent < cap ? (int)order[sent++] : -1;
        if (c->place[i] < 0)
            continue;
        /* The encoder remembers six bits, so the first six steps of a block also depend on what is
         * before it. After the last block comes filler that is the same in every frame. */
        const int step = (int)(i / 2), block = step / ECHO_BLOCK_BITS;
        c->owner[c->place[i]] = step - block * ECHO_BLOCK_BITS < 6 && step >= 6 ? ECHO_NOBODY
                                : block < g->n_blocks                           ? block
                                                                                : ECHO_ALWAYS;
    }
    for (; sent < cap; ++sent)
        c->owner[order[sent]] = ECHO_NOBODY;
    for (unsigned k = 0; k < 32; ++k)
        c->out[k] = 2 * echo_parity(2 * k & CYRINX_CONV_G0) + echo_parity(2 * k & CYRINX_CONV_G1);
    return 0;
}

/* The bits sent for the frame whose information bits are in c->info. */
static void echo_send(echo_code *c, uint8_t *value) {
    cyrinx_conv_encode(c->info, (size_t)c->g->info_bits, c->coded);
    for (int i = 0; i < 2 * c->steps; ++i)
        if (c->place[i] >= 0)
            value[c->place[i]] = c->coded[i];
}

/* The bits sent for a payload. */
static void echo_encode(echo_code *c, const uint8_t *payload, uint8_t *value) {
    const size_t framed = (size_t)c->g->n_blocks * ECHO_BLOCK_BITS;
    for (int b = 0; b < c->g->n_blocks; ++b) {
        const uint8_t *from = payload + (size_t)b * CYRINX_BULK_CRC_BLOCK;
        const uint32_t crc = cyrinx_bulk_crc32(from, CYRINX_BULK_CRC_BLOCK);
        uint8_t *to = c->info + (size_t)b * ECHO_BLOCK_BITS;
        for (int i = 0; i < ECHO_BLOCK_BITS; ++i)
            to[i] = i < CYRINX_BULK_CRC_BLOCK * 8 ? from[i / 8] >> (7 - i % 8) & 1
                                                  : (uint8_t)(crc >> (ECHO_BLOCK_BITS - 1 - i) & 1);
    }
    cyrinx_internal_scramble_framed_bits(c->scrambler, c->info, framed);
    cyrinx_prbs_bits(c->info + framed, (size_t)c->g->info_bits - framed, 7);
    echo_send(c, value);
}

/* Weigh the four pairs of outputs of one step by how well they fit what was heard. */
static inline void echo_weigh(const float *in, float *w) {
    const float a = in[0] / 2, b = in[1] / 2, m = fabsf(a) + fabsf(b);
    w[0] = expf(a + b - m), w[1] = expf(a - b - m), w[2] = expf(b - a - m), w[3] = expf(-a - b - m);
}

/* Forward-backward decoding. llr: log-likelihood ratios in the order sent, positive for 0. Leaves each
 * coded bit's ratio given the whole code word in sure, and each information bit's likelier value in
 * c->info. */
static void echo_soften(echo_code *c, const double *llr, double *sure) {
    const int n = c->steps;
    for (int i = 0; i < 2 * n; ++i)
        c->in[i] = c->place[i] < 0 ? 0.0f : (float)fmax(-ECHO_SURE, fmin(ECHO_SURE, llr[c->place[i]]));
    /* State 2k with input 0 emits out[k] and goes to k. Flipping the input, or the oldest bit (2k + 1),
     * flips both outputs. */
    float w[4], straight[32], flipped[32], next[64] = {1.0f}, now[64];
    memset(c->past[0], 0, sizeof c->past[0]);
    c->past[0][0] = 1.0f;
    for (int i = 0; i < n; ++i) {
        const float *from = c->past[i];
        float *to = c->past[i + 1], sum = 0.0f;
        echo_weigh(c->in + 2 * i, w);
        for (int k = 0; k < 32; ++k)
            straight[k] = w[c->out[k]], flipped[k] = w[3 - c->out[k]];
        for (int k = 0; k < 32; ++k) {
            to[k] = from[2 * k] * straight[k] + from[2 * k + 1] * flipped[k];
            to[k + 32] = from[2 * k] * flipped[k] + from[2 * k + 1] * straight[k];
        }
        for (int s = 0; s < 64; ++s)
            sum += to[s];
        for (int s = 0; s < 64; ++s)
            to[s] = to[s] / sum + 1e-30f; /* never quite impossible */
    }
    for (int i = n - 1; i >= 0; --i) {
        const float *from = c->past[i];
        double pair[4] = {0.0}, one = 0.0, zero = 0.0;
        float sum = 0.0f;
        echo_weigh(c->in + 2 * i, w);
        for (int k = 0; k < 32; ++k) {
            const float t = w[c->out[k]], f = w[3 - c->out[k]], z = next[k], u = next[k + 32];
            const float ez = from[2 * k] * z * t, dz = from[2 * k + 1] * z * f;
            const float eu = from[2 * k] * u * f, du = from[2 * k + 1] * u * t;
            pair[c->out[k]] += ez + du, pair[3 - c->out[k]] += dz + eu;
            zero += ez + dz, one += eu + du;
            now[2 * k] = t * z + f * u, now[2 * k + 1] = f * z + t * u;
        }
        for (int s = 0; s < 64; ++s)
            sum += now[s];
        for (int s = 0; s < 64; ++s)
            next[s] = now[s] / sum + 1e-30f;
        if (i < c->g->info_bits)
            c->info[i] = one > zero;
        c->post[2 * i] = (float)log((pair[0] + pair[1] + 1e-30) / (pair[2] + pair[3] + 1e-30));
        c->post[2 * i + 1] = (float)log((pair[0] + pair[2] + 1e-30) / (pair[1] + pair[3] + 1e-30));
    }
    memset(sure, 0, (size_t)c->g->cap * sizeof *sure);
    for (int i = 0; i < 2 * n; ++i)
        if (c->place[i] >= 0)
            sure[c->place[i]] = c->post[i];
}

/* Check the blocks in c->info and copy those newly verified. Returns how many. */
static int echo_check(echo_code *c, uint8_t *plain, uint8_t *payload, uint8_t *valid) {
    int fresh = 0;
    memcpy(plain, c->info, (size_t)c->g->info_bits);
    cyrinx_internal_scramble_framed_bits(c->scrambler, plain, (size_t)c->g->n_blocks * ECHO_BLOCK_BITS);
    for (int b = 0; b < c->g->n_blocks; ++b) {
        uint8_t frame[CYRINX_BULK_CRC_BLOCK + 4] = {0};
        const uint8_t *bits = plain + (size_t)b * ECHO_BLOCK_BITS, *tail = frame + CYRINX_BULK_CRC_BLOCK;
        if (valid[b])
            continue;
        for (int i = 0; i < ECHO_BLOCK_BITS; ++i)
            frame[i / 8] = (uint8_t)(frame[i / 8] << 1 | bits[i]);
        if (cyrinx_bulk_crc32(frame, CYRINX_BULK_CRC_BLOCK) !=
            ((uint32_t)tail[0] << 24 | (uint32_t)tail[1] << 16 | (uint32_t)tail[2] << 8 | tail[3]))
            continue;
        memcpy(payload + (size_t)b * CYRINX_BULK_CRC_BLOCK, frame, CYRINX_BULK_CRC_BLOCK);
        valid[b] = 1, ++fresh;
    }
    return fresh;
}

/* ---- What one microphone heard ---- */

/* The capture as one way of reading it gives it, and what follows from its training symbols. */
typedef struct {
    echo_complex Y; /* S by n */
    float *amp;     /* square roots of tap powers, for echo_room */
    double *gain;   /* channel power by bin */
    double level;   /* mean received power */
    int speed;      /* the best start, its noise as a share of level, and its score */
    double share, score;
} echo_view;

typedef struct {
    const float *x;
    long len;
    echo_view view[2]; /* the direct sound held still, and as heard */
    int better;        /* view */
    int top;           /* the direct sound's tap */
    const echo_view *use;
    int speed, warm;
    echo_complex H;              /* the channel, S by n */
    double *noise, *gain, *miss; /* noise power, channel power, and error to expect in H */
    float *u, *trial;            /* H and a made-up channel's estimate, as unit normals */
} echo_ear;

static double echo_sample(const double *table, const echo_ear *e, double t) {
    const int taps = CYRINX_CLOCK_TAPS;
    if (!(t > -taps && t < (double)e->len + taps))
        return 0.0;
    const long base = (long)floor(t), first = base - taps / 2 + 1;
    const double pos = (t - (double)base) * CYRINX_CLOCK_PHASES;
    const int p = (int)pos < CYRINX_CLOCK_PHASES ? (int)pos : CYRINX_CLOCK_PHASES - 1;
    const double *r0 = table + (size_t)p * taps, *r1 = r0 + taps;
    double sum0 = 0.0, sum1 = 0.0, part0[8] = {0.0}, part1[8] = {0.0};
    if (first >= 0 && first + taps <= e->len) {
        for (int j = 0; j < taps; j += 8)
            for (int q = 0; q < 8; ++q)
                part0[q] += e->x[first + j + q] * r0[j + q], part1[q] += e->x[first + j + q] * r1[j + q];
        for (int q = 0; q < 8; ++q)
            sum0 += part0[q], sum1 += part1[q];
    } else {
        for (int j = 0; j < taps; ++j)
            if (first + j >= 0 && first + j < e->len)
                sum0 += e->x[first + j] * r0[j], sum1 += e->x[first + j] * r1[j];
    }
    return sum0 + (pos - p) * (sum1 - sum0);
}

typedef struct {
    const cyrinx_bulk_config *cfg;
    echo_room room;
    echo_arena arena;
    echo_complex x, seen; /* the mean of each point sent; heard / sent */
    double *spread, *w;   /* the variance of each point sent; weights */
    uint8_t *hide;        /* points kept out of a fit, to test it */
    const double *table;  /* the resampler's */
    int base;             /* where the first training symbol starts, in resampled time */
    double ppm;
    float *normal, *scrap; /* a made-up channel, and an estimate not kept */
    echo_complex hiss, made, heard, guess,
        trial; /* unit noise; the made-up channel, and as heard and guessed */
    double *line, *line2, *sums, *ratio;
    double *track; /* for echo_follow */
    int *back;
} echo_work;

/* Every symbol's spectrum, read `slide` samples later (by symbol, and smoothly in between). */
static void echo_hear(echo_work *q, const echo_ear *e, const double *slide, echo_complex Y) {
    echo_room *m = &q->room;
    const int N = m->N, S = m->S, sym = N + q->cfg->cp;
    const double rate = 1.0 + q->ppm * 1e-6;
    double curve[ECHO_SYMBOLS];
    echo_spline(slide, S, curve);
    for (int s = 0; s < S; ++s) {
        for (int i = 0; i < N; ++i) {
            const double at = q->base + q->cfg->cp + (double)s * sym + i;
            const double late = echo_curve(slide, curve, S, s + (i - N / 2.0) / sym);
            m->tap[i] = echo_sample(q->table, e, (at + late) * rate);
        }
        cyrinx_rfft(m->forward, m->tap, m->fre, m->fim);
        memcpy(Y.re + (size_t)s * m->n, m->fre + m->lo, (size_t)m->n * sizeof(double));
        memcpy(Y.im + (size_t)s * m->n, m->fim + m->lo, (size_t)m->n * sizeof(double));
    }
}

/* The impulse response seen by symbol s at the bins known in it, in m->tap; its spectrum stays in m->fre
 * and m->fim. */
static void echo_response(echo_work *q, echo_complex Y, int s) {
    echo_room *m = &q->room;
    const int step = s < 2 ? 1 : q->cfg->pilot_every;
    memset(m->fre, 0, (size_t)(m->N / 2 + 1) * sizeof(double));
    memset(m->fim, 0, (size_t)(m->N / 2 + 1) * sizeof(double));
    for (int k = 0; k < m->n; k += step) {
        const size_t i = (size_t)s * m->n + k;
        m->fre[m->lo + k] = Y.re[i] * q->x.re[i] + Y.im[i] * q->x.im[i];
        m->fim[m->lo + k] = Y.im[i] * q->x.re[i] - Y.re[i] * q->x.im[i];
    }
    cyrinx_irfft(m->inverse, m->fre, m->fim, m->tap);
}

/* The first arrival at least half as strong as the strongest, in the first training symbol. */
static int echo_direct(echo_work *q, echo_complex Y) {
    const int N = q->room.N;
    const double *h = q->room.tap;
    echo_response(q, Y, 0);
#define AT(i) fabs(h[((i) - 64 + N) % N])
    int peak = 0;
    for (int i = 1; i < N; ++i)
        peak = AT(i) > AT(peak) ? i : peak;
    int a = peak > 200 ? peak - 200 : 0;
    while (AT(a) <= 0.5 * AT(peak) && a < peak)
        ++a;
    int top = a > 2 ? a - 2 : 0;
    for (int i = top; i < a + 2; ++i)
        top = AT(i) > AT(top) ? i : top;
#undef AT
    return (top - 64 + N) % N;
}

/* How far the direct sound (the taps around `top`) has moved in each symbol since the first, in samples.
 * With `wide`, anywhere within ECHO_REACH, to a step; otherwise within two samples, finely.
 *
 * An echo can be stronger than the direct sound, so the size of the correlation proves nothing. What
 * counts is likeness: the correlation over the strength of both sides. The path through the symbols that
 * is most alike is found as a whole, at a small price for every sample it moves. */
static void echo_follow(echo_work *q, echo_complex Y, int top, int wide, double *move) {
    enum { WIDTH = 2 * ECHO_REACH * ECHO_STEP + 1, MIDDLE = WIDTH / 2, JUMP = 12 * ECHO_STEP };
    const double price = 0.01 / ECHO_STEP;
    echo_room *m = &q->room;
    const int N = m->N, S = m->S, n = m->n, every = q->cfg->pilot_every;
    double window[2 * ECHO_NEAR + 1], own = 0.0;
    double *dr = q->line, *di = q->line2, *cr = q->sums, *ci = q->sums + n, *score = q->track,
           *total = score + (size_t)S * WIDTH;
    echo_response(q, Y, 0);
    for (int t = 0; t < N; ++t) {
        const int gap = (t - top + N + N / 2) % N - N / 2;
        double w = 0.0;
        if (abs(gap) <= ECHO_NEAR)
            w = window[gap + ECHO_NEAR] = 0.5 + 0.5 * cos(ECHO_PI * gap / (ECHO_NEAR + 1));
        own += w * m->tap[t] * m->tap[t];
        m->tap[t] *= w;
    }
    cyrinx_rfft(m->forward, m->tap, m->fre, m->fim);
    memcpy(dr, m->fre + m->lo, (size_t)n * sizeof(double));
    memcpy(di, m->fim + m->lo, (size_t)n * sizeof(double));
    for (int k = 0; k < WIDTH; ++k)
        score[k] = total[k] = k == MIDDLE ? 0.0 : -1e9;
    move[0] = 0.0;
    for (int s = 1; s < S; ++s) {
        const int step = s < 2 ? 1 : every;
        const double turn = 2.0 * ECHO_PI / N;
        int count = 0;
        echo_response(q, Y, s);
        for (int k = 0; k < n; k += step, ++count) {
            const double a = m->fre[m->lo + k], b = m->fim[m->lo + k];
            cr[count] = a * dr[k] + b * di[k], ci[count] = b * dr[k] - a * di[k];
        }
        double none = 0.0;
        if (!wide) { /* eighths of a sample, then finer */
            double best = -INFINITY, at = 0.0;
            for (int i = -16; i <= 16; ++i) {
                double a = 0.0;
                cyrinx_internal_sum_with_ramp(cr, ci, turn * m->lo * i / 8.0, turn * step * i / 8.0, count,
                                              &a, &none);
                if (a > best)
                    best = a, at = i / 8.0;
            }
            for (double fine = 1 / 16.0; fine > 1e-3; fine /= 2)
                for (int side = -1; side <= 1; side += 2) {
                    const double t = at + side * fine;
                    double a = 0.0;
                    cyrinx_internal_sum_with_ramp(cr, ci, turn * m->lo * t, turn * step * t, count, &a,
                                                  &none);
                    if (a > best) {
                        best = a, at = t;
                        break;
                    }
                }
            move[s] = at;
            continue;
        }
        double *row = score + (size_t)s * WIDTH, *sum = total + (size_t)s * WIDTH, strength[2] = {0.0};
        int *from = q->back + (size_t)s * WIDTH;
        for (int k = 0; k < WIDTH; ++k) {
            const double at = (double)(k - MIDDLE) / ECHO_STEP;
            double a = 0.0;
            cyrinx_internal_sum_with_ramp(cr, ci, turn * m->lo * at, turn * step * at, count, &a, &none);
            for (int side = k == 0 ? 0 : 1; k % ECHO_STEP == 0 && side < 2; ++side) {
                strength[0] = strength[1], strength[1] = 0.0; /* at this whole sample and the next */
                for (int g = -ECHO_NEAR; g <= ECHO_NEAR; ++g) {
                    const double h = m->tap[(top + g + k / ECHO_STEP - ECHO_REACH + side + N) % N];
                    strength[1] += window[g + ECHO_NEAR] * h * h;
                }
            }
            const double part = (double)(k % ECHO_STEP) / ECHO_STEP;
            const double there = strength[0] + part * (strength[1] - strength[0]);
            row[k] = a * 2.0 / N / sqrt(own * there + 1e-300);
        }
        for (int k = 0; k < WIDTH; ++k) {
            sum[k] = -INFINITY, from[k] = k;
            for (int j = k > JUMP ? k - JUMP : 0; j <= k + JUMP && j < WIDTH; ++j) {
                const double v = sum[j - WIDTH] - price * abs(j - k);
                if (v > sum[k])
                    sum[k] = v, from[k] = j;
            }
            sum[k] += row[k];
        }
    }
    if (!wide)
        return;
    const double *last = total + (size_t)(S - 1) * WIDTH;
    int k = MIDDLE;
    for (int j = 0; j < WIDTH; ++j)
        k = last[j] > last[k] ? j : k;
    for (int s = S - 1; s > 0; --s) {
        move[s] = (double)(k - MIDDLE) / ECHO_STEP;
        k = q->back[(size_t)s * WIDTH + k];
    }
}

/* Level a view and work out its tap powers from the training symbols, less a floor of noise read where
 * there is least. top: the direct sound's tap, or -1 to count none as direct. Returns -1 when there is
 * nothing to work with. */
static int echo_look(echo_work *q, echo_view *v, int top) {
    echo_room *m = &q->room;
    const int N = m->N, n = m->n, S = m->S;
    double *line = q->line, *line2 = q->line2, *sums = q->sums, most = 0.0;
#define POWER(k)                                                                                             \
    (0.5 * (v->Y.re[k] * v->Y.re[k] + v->Y.im[k] * v->Y.im[k] + v->Y.re[n + (k)] * v->Y.re[n + (k)] +        \
            v->Y.im[n + (k)] * v->Y.im[n + (k)]))
    /* Speakers and microphones colour sound by tens of dB. Level that out first, so that one power per
     * tap describes all bins and a weak bin's channel is not taken for noise. */
    for (int k = 0; k < n; ++k)
        line[k] = POWER(k);
    echo_box(line, n, 129, line2, sums); /* about 750 Hz */
    for (int k = 0; k < n; ++k)
        most = fmax(most, line2[k]);
    if (!(most > 0.0) || !isfinite(most))
        return -1;
    v->level = 0.0;
    for (int k = 0; k < n; ++k) {
        const double scale = 1.0 / sqrt(fmax(line2[k], 1e-9 * most));
        for (int s = 0; s < S; ++s)
            v->Y.re[(size_t)s * n + k] *= scale, v->Y.im[(size_t)s * n + k] *= scale;
        line[k] = POWER(k);
        v->level += line[k] / n;
    }
#undef POWER
    echo_box(line, n, 33, v->gain, sums);
    memset(line, 0, (size_t)N * sizeof(double));
    for (int s = 0; s < 2; ++s) {
        echo_response(q, v->Y, s);
        for (int t = 0; t < N; ++t)
            line[t] += 0.5 * m->tap[t] * m->tap[t];
    }
    echo_box(line, N, 257, line2, sums);
    qsort(line2, (size_t)N, sizeof(double), echo_compare);
    const double least = line2[N / 20];
    most = 0.0;
    echo_box(line, N, 13, line2, sums);
    for (int t = 0; t < N; ++t) {
        line2[t] = fmax(line2[t] - least, 0.0);
        most = fmax(most, line2[t]);
    }
    if (!(most > 0.0) || !isfinite(v->level))
        return -1;
    for (int t = 0; t < N; ++t) {
        const double p = line2[t] + 1e-6 * most;
        const int direct = top >= 0 && abs((t - top + N + N / 2) % N - N / 2) <= ECHO_NEAR;
        float *amp = v->amp + (size_t)t * m->lanes;
        amp[0] = direct ? (float)sqrt(ECHO_STILL * p) : 0.0f;
        for (int s = 0; s < S; ++s)
            amp[s + 1] = (float)sqrt(direct ? (1.0 - ECHO_STILL) * p : p);
    }
    return 0;
}

/* Work from this view, as if nothing were known yet but its tap powers. */
static void echo_take(echo_work *q, echo_ear *e, int view, int speed) {
    const echo_room *m = &q->room;
    e->use = &e->view[view], e->speed = speed, e->warm = 0;
    for (int s = 0; s < m->S; ++s)
        memcpy(e->gain + (size_t)s * m->n, e->use->gain, (size_t)m->n * sizeof(double));
    for (size_t i = 0; i < (size_t)m->S * m->n; ++i)
        e->noise[i] = e->use->share * e->use->level;
}

/* One axis of a point: its levels, and which of them carry a 1 in bit b. */
static int echo_levels(int bits, double *level, int (*one)[4]) {
    int per = bits / 2, count = 1 << per;
    for (int k = 0; k < count; ++k) {
        level[k] = (2 * k - (count - 1)) / sqrt(bits == 2 ? 2.0 : 10.0);
        for (int b = 0; b < per; ++b)
            one[b][k] = ((k ^ (k >> 1)) >> (per - 1 - b)) & 1;
    }
    return count;
}

/* ---- Estimation ---- */

static double echo_uniform(cyrinx_detrng *r) {
    return ((double)(cyrinx_detrng_u64(r) >> 11) + 0.5) / 9007199254740992.0;
}

static double echo_normal(cyrinx_detrng *r) {
    const double a = sqrt(-2.0 * log(echo_uniform(r)));
    return a * cos(2.0 * ECHO_PI * echo_uniform(r));
}

/* The channel that best explains Y, given what is known of the points sent. */
static void echo_fit(echo_work *q, const echo_ear *e, echo_complex Y, int hidden, float *u, echo_complex H) {
    const size_t size = (size_t)q->room.S * q->room.n;
    for (size_t i = 0; i < size; ++i) {
        const double p = q->x.re[i] * q->x.re[i] + q->x.im[i] * q->x.im[i];
        const int use = p > 1e-3 && !(hidden && q->hide[i]);
        q->w[i] = use ? p / (e->noise[i] + e->gain[i] * q->spread[i]) : 0.0;
        q->seen.re[i] = use ? (Y.re[i] * q->x.re[i] + Y.im[i] * q->x.im[i]) / p : 0.0;
        q->seen.im[i] = use ? (Y.im[i] * q->x.re[i] - Y.re[i] * q->x.im[i]) / p : 0.0;
    }
    q->room.amp = e->use->amp;
    echo_solve(&q->room, e->speed, q->seen, q->w, u, !hidden && e->warm,
               hidden ? ECHO_RANKING : ECHO_ITERATIONS, H);
}

static double echo_residual(const echo_work *q, echo_complex Y, echo_complex H, size_t i) {
    const double a = Y.re[i] - H.re[i] * q->x.re[i] + H.im[i] * q->x.im[i];
    const double b = Y.im[i] - H.re[i] * q->x.im[i] - H.im[i] * q->x.re[i];
    return a * a + b * b;
}

/* Error at the hidden points when they are left out: it ranks speeds, no more (README.md). */
static double echo_unseen(echo_work *q, echo_ear *e, int speed) {
    double sum = 0.0;
    size_t count = 0;
    if (echo_root(&q->room, &q->arena, speed) != 0)
        return INFINITY;
    const int before = e->speed;
    e->speed = speed;
    echo_fit(q, e, e->use->Y, 1, q->scrap, q->trial);
    e->speed = before;
    for (size_t i = 0; i < (size_t)q->room.S * q->room.n; ++i)
        if (q->hide[i])
            sum += echo_residual(q, e->use->Y, q->trial, i), ++count;
    return count ? sum / (double)count : INFINITY;
}

/* Try this speed's neighbours, and theirs, for as long as they are better. */
static void echo_retune(echo_work *q, echo_ear *e) {
    double score[ECHO_SPEEDS];
    for (int v = 0; v < ECHO_SPEEDS; ++v)
        score[v] = -1.0;
    for (int before = -1; before != e->speed;) {
        before = e->speed;
        for (int v = before - 1; v <= before + 1; ++v)
            if (v >= 0 && v < ECHO_SPEEDS && score[v] < 0.0)
                score[v] = echo_unseen(q, e, v);
        for (int v = before - 1; v <= before + 1; ++v)
            if (v >= 0 && v < ECHO_SPEEDS && score[v] < score[e->speed])
                e->speed = v;
    }
}

/* Smooth `miss` along frequency, as one shape for all symbols times one size for each, and as it is. */
static void echo_smooth_miss(echo_work *q, double *miss) {
    const int S = q->room.S, n = q->room.n;
    double *line = q->line, *all = q->line2, mean = 1e-300;
    memset(line, 0, (size_t)n * sizeof(double));
    for (int s = 0; s < S; ++s)
        for (int k = 0; k < n; ++k)
            line[k] += miss[(size_t)s * n + k] / S;
    for (int k = 0; k < n; ++k)
        mean += line[k] / n;
    echo_box(line, n, 129, all, q->sums);
    for (int s = 0; s < S; ++s) {
        double *row = miss + (size_t)s * n, own = 0.0;
        for (int k = 0; k < n; ++k)
            own += row[k] / n;
        echo_box(row, n, 129, line, q->sums);
        for (int k = 0; k < n; ++k)
            row[k] = 0.5 * line[k] + 0.5 * all[k] * own / mean;
    }
}

/* Estimate e's channel, the error to expect in it, and the noise. The error comes from hearing a made-up
 * channel the same way and estimating it the same way. The noise is scaled by what is left at the pilots
 * over what this model says should be: by symbol first, so that a click in one says nothing about the
 * others, then by frequency. */
static void echo_estimate(echo_work *q, echo_ear *e) {
    echo_room *m = &q->room;
    const int S = m->S, n = m->n, every = q->cfg->pilot_every, np = (n + every - 1) / every;
    const size_t size = (size_t)S * n;
    const echo_complex Y = e->use->Y, G = q->made;
    echo_fit(q, e, Y, 0, e->u, e->H);
    m->amp = e->use->amp;
    echo_channel(m, e->speed, q->normal, G);
    for (size_t i = 0; i < size; ++i) {
        const double a = sqrt(0.5 * (e->noise[i] + e->gain[i] * q->spread[i]));
        q->heard.re[i] = G.re[i] * q->x.re[i] - G.im[i] * q->x.im[i] + a * q->hiss.re[i];
        q->heard.im[i] = G.re[i] * q->x.im[i] + G.im[i] * q->x.re[i] + a * q->hiss.im[i];
    }
    echo_fit(q, e, q->heard, 0, e->trial, q->guess);
    e->warm = 1;
    for (size_t i = 0; i < size; ++i) {
        const double a = q->guess.re[i] - G.re[i], b = q->guess.im[i] - G.im[i];
        e->miss[i] = a * a + b * b;
    }
    echo_smooth_miss(q, e->miss);
    double by_symbol[ECHO_SYMBOLS] = {1.0, 1.0}, *above = q->line, *below = q->line + np, *ratio = q->ratio;
    memset(q->line, 0, 2 * (size_t)np * sizeof(double));
    for (int s = 2; s < S; ++s) {
        double left = 0.0, due = 1e-300;
        for (int j = 0; j < np; ++j) {
            const size_t i = (size_t)s * n + (size_t)j * every;
            left += echo_residual(q, Y, e->H, i), due += echo_residual(q, q->heard, q->guess, i);
        }
        by_symbol[s] = fmin(fmax(left / due, 0.1), 100.0);
        for (int j = 0; j < np; ++j) {
            const size_t i = (size_t)s * n + (size_t)j * every;
            above[j] += echo_residual(q, Y, e->H, i) / (by_symbol[s] * due);
            below[j] += echo_residual(q, q->heard, q->guess, i) / due;
        }
    }
    echo_box(above, np, 31, q->line2, q->sums);
    echo_box(below, np, 31, ratio, q->sums);
    for (int j = 0; j < np; ++j)
        ratio[j] = fmin(fmax(q->line2[j] / (ratio[j] + 1e-300), 0.1), 10.0);
    for (int s = 0; s < S; ++s)
        for (int k = 0; k < n; ++k) {
            const int j = k / every;
            const double part = (double)(k - j * every) / every;
            const double b = j + 1 < np ? ratio[j] + part * (ratio[j + 1] - ratio[j]) : ratio[np - 1];
            const size_t i = (size_t)s * n + k;
            e->noise[i] = fmax(e->noise[i] * by_symbol[s] * b, 1e-6 * e->use->level);
        }
}

/* Set each data point's mean and variance from its bits' log-likelihood ratios. Returns the mean
 * variance. */
static double echo_expect(echo_work *q, const double *sure) {
    const int bits = q->cfg->bits_per_bin, per = bits / 2, n = q->room.n;
    double points[4], unsure = 0.0;
    int ones[2][4];
    const int count = echo_levels(bits, points, ones);
    size_t at = 0, seen = 0;
    for (int s = 2; s < q->room.S; ++s)
        for (int k = 0; k < n; ++k) {
            if (k % q->cfg->pilot_every == 0)
                continue;
            const size_t i = (size_t)s * n + k;
            double centre[2], var = 0.0;
            for (int a = 0; a < 2; ++a, at += (size_t)per) {
                double p[4], sum = 0.0, first = 0.0, second = 0.0, top = -INFINITY;
                for (int c = 0; c < count; ++c) {
                    p[c] = 0.0;
                    for (int b = 0; b < per; ++b)
                        p[c] += (ones[b][c] ? -0.5 : 0.5) * sure[at + (size_t)b];
                    top = fmax(top, p[c]);
                }
                for (int c = 0; c < count; ++c) {
                    const double e = exp(p[c] - top);
                    sum += e, first += e * points[c], second += e * points[c] * points[c];
                }
                centre[a] = first / sum;
                var += second / sum - centre[a] * centre[a];
            }
            q->x.re[i] = centre[0], q->x.im[i] = centre[1], q->spread[i] = fmax(var, 0.0);
            unsure += var, ++seen;
        }
    return seen ? unsure / (double)seen : 0.0;
}

/* Every coded bit's log-likelihood ratio, from all microphones together. An error in the channel matters
 * in proportion to the point's power. */
static void echo_demap(const echo_work *q, const echo_ear *ear, int ears, double *llr) {
    const int bits = q->cfg->bits_per_bin, per = bits / 2, n = q->room.n;
    double points[4];
    int ones[2][4];
    const int count = echo_levels(bits, points, ones);
    size_t at = 0;
    for (int s = 2; s < q->room.S; ++s)
        for (int k = 0; k < n; ++k) {
            if (k % q->cfg->pilot_every == 0)
                continue;
            const size_t i = (size_t)s * n + k;
            double cost[2][4] = {{0.0}};
            for (int m = 0; m < ears; ++m) {
                const echo_ear *e = &ear[m];
                const double yr = e->use->Y.re[i], yi = e->use->Y.im[i], hr = e->H.re[i], hi = e->H.im[i];
                const double p = hr * hr + hi * hi + 1e-15;
                const double axis[2] = {(yr * hr + yi * hi) / p, (yi * hr - yr * hi) / p};
                for (int c = 0; c < count; ++c) { /* the other axis has half the power, on average */
                    const double var = e->noise[i] + e->miss[i] * (points[c] * points[c] + 0.5);
                    const double size = log(var / (e->noise[i] + e->miss[i]));
                    for (int a = 0; a < 2; ++a)
                        cost[a][c] += (axis[a] - points[c]) * (axis[a] - points[c]) * p / var + size;
                }
            }
            for (int a = 0; a < 2; ++a)
                for (int b = 0; b < per; ++b, ++at) {
                    double best[2] = {INFINITY, INFINITY};
                    for (int c = 0; c < count; ++c)
                        best[ones[b][c]] = fmin(best[ones[b][c]], cost[a][c]);
                    llr[at] = best[1] - best[0];
                }
        }
}

/* ---- One frame ---- */

/* Open a capture as it is, for the start that usually serves: a phone held in a hand, whose echoes change at
 * about a centimetre a second. Returns -1 when there is nothing in it. */
static int echo_open(echo_work *q, echo_ear *e) {
    const size_t size = (size_t)q->room.S * q->room.n * sizeof(double);
    const double still[ECHO_SYMBOLS] = {0.0};
    echo_view *v = &e->view[1];
    echo_hear(q, e, still, v->Y);
    e->top = echo_direct(q, v->Y);
    memcpy(e->view[0].Y.re, v->Y.re, size); /* as heard: echo_look levels its own */
    memcpy(e->view[0].Y.im, v->Y.im, size);
    v->share = echo_noises[0], v->speed = 4, e->better = 1;
    return echo_look(q, v, -1);
}

/* The other view, with the direct sound held in place, and where each of the two does best to start. This
 * takes as long as ten rounds or more. With `like`, the first microphone's, a second one starts where that
 * does best instead: it hears the same movement. That is a little worse. */
static void echo_rank(echo_work *q, echo_ear *e, const echo_ear *like) {
    const echo_room *m = &q->room;
    double slide[ECHO_SYMBOLS] = {0.0}, move[ECHO_SYMBOLS];
    for (int wide = 1; wide >= 0; --wide) {
        echo_follow(q, e->view[0].Y, e->top, wide, move);
        for (int s = 0; s < m->S; ++s)
            slide[s] += move[s];
        echo_hear(q, e, slide, e->view[0].Y);
    }
    if (echo_look(q, &e->view[0], e->top) != 0)
        e->view[0] = e->view[1];
    if (like != NULL) {
        for (int i = 0; i < 2; ++i)
            e->view[i].share = like->view[i].share, e->view[i].speed = like->view[i].speed;
        e->better = like->better;
        return;
    }
    for (int i = 0; i < 2; ++i) {
        echo_view *v = &e->view[i];
        v->score = INFINITY;
        for (int a = 0; a < ECHO_NOISES; ++a) {
            v->share = echo_noises[a];
            echo_take(q, e, i, 0);
            for (int speed = 0; speed < ECHO_SPEEDS; speed += 2) {
                const double score = echo_unseen(q, e, speed) / v->level;
                if (score < v->score)
                    v->score = score, v->speed = 10 * a + speed;
            }
        }
        v->share = echo_noises[v->speed / 10], v->speed %= 10;
    }
    e->better = e->view[1].score < e->view[0].score;
}

/* Whether round r tries other speeds before it estimates the channel. */
static int echo_retunes(int r) {
    return r == 1 || r == 3 || r == 7 || r == 13;
}

/* The rounds. payload and valid hold what the first receiver verified. Does not begin
 * a search or a round that would take it past `most` solutions of the channel, except that trying speeds can
 * take a few more. Returns blocks valid. */
static int echo_frame(echo_work *q, echo_code *code, echo_ear *ear, int ears, uint8_t *payload,
                      uint8_t *valid, double most, cyrinx_echo_report *report) {
    echo_room *m = &q->room;
    const cyrinx_bulk_geometry *g = code->g;
    const int S = m->S, n = m->n, every = q->cfg->pilot_every, cap = g->cap;
    const size_t size = (size_t)S * n;
    int total = report->shipped;
    uint8_t *value = echo_bytes(&q->arena, (size_t)cap), *plain = echo_bytes(&q->arena, (size_t)g->info_bits);
    double *llr = echo_new(&q->arena, (size_t)cap), *sure = echo_new(&q->arena, (size_t)cap);
    if (q->arena.failed)
        return total;
    echo_encode(code, payload, value);
#define KNOWN(i) (code->owner[i] == ECHO_ALWAYS || (code->owner[i] >= 0 && valid[code->owner[i]]))
#define CERTAIN(i) (value[i] ? -ECHO_SURE : ECHO_SURE)
    for (int i = 0; i < cap; ++i)
        sure[i] = KNOWN(i) ? CERTAIN(i) : 0.0;

    cyrinx_internal_phase_symbols(0x5EED, n, q->x.re, q->x.im);
    cyrinx_internal_phase_symbols(0x5EEE, n, q->x.re + n, q->x.im + n);
    cyrinx_internal_phase_symbols(0xBEEF, g->n_pilots, q->line, q->line2);
    for (int s = 2; s < S; ++s)
        for (int j = 0; j < g->n_pilots; ++j) {
            const size_t i = (size_t)s * n + (size_t)j * every;
            q->x.re[i] = q->line[j], q->x.im[i] = q->line2[j];
        }
    echo_expect(q, sure);

    cyrinx_detrng rng;
    cyrinx_detrng_init(&rng, 1);
    for (int t = 0; t < m->N; ++t)
        for (int s = 0; s <= S; ++s)
            q->normal[(size_t)t * m->lanes + s] = (float)echo_normal(&rng);
    for (size_t i = 0; i < size; ++i)
        q->hiss.re[i] = echo_normal(&rng), q->hiss.im[i] = echo_normal(&rng);
    for (int i = 0; i < ears;) {
        if (echo_open(q, &ear[i]) == 0)
            ++i;
        else if (i < --ears) { /* nothing in this one */
            const echo_ear last = ear[ears];
            ear[ears] = ear[i], ear[i] = last;
        }
    }
    report->inputs = ears;

    /* A start from the wrong view or speed can settle on a wrong answer, so a frame left unfinished is
     * started again. Blocks once valid stay, and their bits are known from then on. */
    int stop = 0, failed = 0; /* rounds of a quick start that failed */
    for (int t = 0; t < ECHO_STARTS && ears > 0 && total < g->n_blocks && !stop; ++t) {
        if (t > 0 && m->solves + (t == 1 ? ECHO_NOISES * ECHO_SPEEDS : 0) + 6 * ears > most)
            break; /* no time for a search, or for the first round: three estimates, of two solutions each */
        double doubt[ECHO_ROUNDS + 1] = {INFINITY};
        int gained = 0; /* the round that brought the last new block */
        ++report->starts;
        for (int i = 0; i < cap; ++i)
            sure[i] = KNOWN(i) ? CERTAIN(i) : 0.0;
        echo_expect(q, sure);
        if (t == 1) { /* the quick start did not do */
            failed = total == 0 ? report->rounds : 0;
            memset(q->hide, 0, size);
            for (int s = 2; s < S; ++s)
                for (int k = 0; k < n; k += every)
                    q->hide[(size_t)s * n + k] = echo_uniform(&rng) < 0.2;
            for (int i = 0; i < ears; ++i)
                echo_rank(q, &ear[i], i > 0 && most < INFINITY ? &ear[0] : NULL);
        }
        for (int i = 0; i < ears; ++i) {
            const int view = t == 2 ? !ear[i].better : ear[i].better, best = ear[i].view[view].speed;
            echo_take(q, &ear[i], view, t < 3 ? best : t == 3 ? (best < 4 ? 5 : 2) : (best < 4 ? 7 : 4));
        }
        for (int r = 0;; ++r) {
            const int retune = echo_retunes(r);
            if (retune) /* now that data points can be predicted too */
                for (size_t i = 2 * (size_t)n; i < size; ++i)
                    q->hide[i] = q->spread[i] < 0.1 && echo_uniform(&rng) < 0.15;
            for (int i = 0; i < ears; ++i) {
                if (retune)
                    echo_retune(q, &ear[i]);
                if (echo_root(m, &q->arena, ear[i].speed) != 0)
                    return total;
                for (int repeat = 0; repeat < (r == 0 ? 3 : 1); ++repeat)
                    echo_estimate(q, &ear[i]);
            }
            echo_demap(q, ear, ears, llr);
            for (int i = 0; i < cap; ++i)
                if (KNOWN(i))
                    llr[i] = CERTAIN(i);
            echo_soften(code, llr, sure);
            ++report->rounds;
            const int fresh = echo_check(code, plain, payload, valid);
            total += fresh;
            const int spent = report->rounds - failed;
            stop = spent >= ECHO_ROUNDS || (total == 0 && spent >= ECHO_FIRST) ||
                   m->solves + (echo_retunes(r + 1) ? 5 : 2) * ears > most;
            if (total == g->n_blocks || stop || (t == 0 && total == 0 && r + 1 == ECHO_QUICK))
                break;
            if (fresh) {
                echo_encode(code, payload, value);
                gained = r;
            }
            for (int i = 0; i < cap; ++i)
                sure[i] = KNOWN(i) ? CERTAIN(i) : fmin(fmax(sure[i], -ECHO_SURE), ECHO_SURE);
            doubt[r + 1] = echo_expect(q, sure);
            if (t == 0 && total == 0 && doubt[r + 1] > ECHO_ASTRAY)
                break;
            for (int i = 0; i < ears; ++i)
                for (int s = 0; s < S; ++s) {
                    const size_t row = (size_t)s * n;
                    for (int k = 0; k < n; ++k)
                        q->line[k] = ear[i].H.re[row + k] * ear[i].H.re[row + k] +
                                     ear[i].H.im[row + k] * ear[i].H.im[row + k];
                    echo_box(q->line, n, 9, ear[i].gain + row, q->sums);
                }
            const int settled = doubt[r + 1] < ECHO_SETTLED && r - gained >= ECHO_STALE;
            if (settled || (r >= 4 && doubt[r + 1] > 0.99 * doubt[r - 2]))
                break; /* no longer getting surer */
        }
    }
#undef KNOWN
#undef CERTAIN
    for (int i = 0; i < ears; ++i)
        report->speed[i] = echo_speeds[ear[i].speed];
    return total;
}

/* A copy with samples that are not numbers read as silence. */
static float *echo_copy(echo_arena *a, const float *x, size_t len) {
    float *copy = echo_new_float(a, len);
    for (size_t i = 0; copy != NULL && i < len; ++i)
        copy[i] = isfinite(x[i]) ? x[i] : 0.0f;
    return copy;
}

static int echo_run(const cyrinx_bulk_config *cfg, const cyrinx_bulk_geometry *g, uint32_t scrambler,
                    const float *const rx[2], const size_t rx_len[2], uint8_t *payload, uint8_t *valid,
                    double work, cyrinx_echo_report *report) {
    const int S = cfg->n_sym + 2, n = g->n_used, N = cfg->nfft, lanes = (S + 8) / 8 * 8;
    const size_t size = (size_t)S * n, taps = (size_t)N * lanes, bins = (size_t)n * lanes;
    int total = report->shipped;
    echo_code code;
    echo_ear ear[2];
    echo_work q = {.cfg = cfg,
                   .room = {.S = S,
                            .n = n,
                            .N = N,
                            .lanes = lanes,
                            .lo = g->bin_lo,
                            .groups = (n + ECHO_GROUP - 1) / ECHO_GROUP,
                            .seconds = (double)(N + cfg->cp) / cfg->sr,
                            .sr = cfg->sr}};
    echo_room *m = &q.room;
    echo_arena *a = &q.arena;
    double *table = NULL;
    memset(ear, 0, sizeof ear);
    if (cyrinx_internal_clock_front(cfg, rx[0], rx_len[0], &table, &q.ppm, &q.base) != 0)
        goto done;
    q.table = table, report->ppm = q.ppm;
    m->forward = cyrinx_rfft_create(N), m->inverse = cyrinx_irfft_create(N);
    m->tap = echo_new(a, N), m->fre = echo_new(a, N / 2 + 1), m->fim = echo_new(a, N / 2 + 1);
    m->turn = echo_new_float(a, 2 * (size_t)N);
    m->zr = echo_new_float(a, taps / 2), m->zi = echo_new_float(a, taps / 2);
    m->qr = echo_new_float(a, taps / 2), m->qi = echo_new_float(a, taps / 2);
    m->hr = echo_new_float(a, bins), m->hi = echo_new_float(a, bins), m->w = echo_new_float(a, bins);
    m->wr = echo_new_float(a, bins), m->wi = echo_new_float(a, bins);
    m->r = echo_new_float(a, taps), m->y = echo_new_float(a, taps);
    m->d = echo_new_float(a, taps), m->a = echo_new_float(a, taps);
    q.x = echo_new_complex(a, size), q.seen = echo_new_complex(a, size), q.hiss = echo_new_complex(a, size);
    q.made = echo_new_complex(a, size), q.heard = echo_new_complex(a, size);
    q.guess = echo_new_complex(a, size), q.trial = echo_new_complex(a, size);
    q.spread = echo_new(a, size), q.w = echo_new(a, size), q.hide = echo_bytes(a, size);
    q.normal = echo_new_float(a, taps), q.scrap = echo_new_float(a, taps);
    q.line = echo_new(a, N + n), q.line2 = echo_new(a, N + n), q.sums = echo_new(a, 2 * (size_t)N + 1024);
    q.ratio = echo_new(a, g->n_pilots);
    q.track = echo_new(a, 2 * (size_t)S * (2 * ECHO_REACH * ECHO_STEP + 1));
    q.back = echo_bytes(a, (size_t)S * (2 * ECHO_REACH * ECHO_STEP + 1) * sizeof *q.back);
    const int ears = rx[1] != NULL ? 2 : 1;
    for (int i = 0; i < ears; ++i) {
        echo_ear *e = &ear[i];
        e->x = echo_copy(a, rx[i], rx_len[i]), e->len = (long)rx_len[i];
        for (int v = 0; v < 2; ++v)
            e->view[v] = (echo_view){
                .Y = echo_new_complex(a, size), .amp = echo_new_float(a, taps), .gain = echo_new(a, n)};
        e->H = echo_new_complex(a, size);
        e->noise = echo_new(a, size), e->gain = echo_new(a, size), e->miss = echo_new(a, size);
        e->u = echo_new_float(a, taps), e->trial = echo_new_float(a, taps);
    }
    if (m->forward == NULL || m->inverse == NULL || a->failed ||
        echo_code_init(&code, a, cfg, g, scrambler) != 0)
        goto done;
    for (int t = 0; t < N; ++t) {
        m->turn[2 * t] = (float)cos(2.0 * ECHO_PI * t / N);
        m->turn[2 * t + 1] = (float)-sin(2.0 * ECHO_PI * t / N);
    }
    for (size_t i = 2 * (size_t)n; i < size; ++i) /* nothing is known of a data point; pilots are below */
        q.spread[i] = (i % (size_t)n) % (size_t)cfg->pilot_every == 0 ? 0.0 : 1.0;
    const double most = work > 0.0 ? work / ((double)S * N) : INFINITY;
    total = echo_frame(&q, &code, ear, ears, payload, valid, most, report);
done:
    report->solves = m->solves;
    if (m->forward != NULL)
        cyrinx_rfft_destroy(m->forward);
    if (m->inverse != NULL)
        cyrinx_irfft_destroy(m->inverse);
    for (int i = 0; i < a->count; ++i)
        free(a->block[i]);
    free(table);
    return total;
}

int cyrinx_internal_bulk_follow_echoes(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                       const float *rx, size_t rx_len, const float *rx2, size_t rx2_len,
                                       uint8_t *payload, uint8_t *valid, int blocks_ok, double work,
                                       cyrinx_echo_report *report) {
    cyrinx_echo_report own;
    cyrinx_bulk_geometry g;
    if (report == NULL)
        report = &own;
    memset(report, 0, sizeof *report);
    report->shipped = blocks_ok;
    /* The transform needs a power of two, and the solver keeps every symbol in one row. */
    if (cyrinx_bulk_compute_geometry(cfg, &g) != 0 || blocks_ok >= g.n_blocks ||
        cfg->n_sym + 2 > ECHO_SYMBOLS || cfg->nfft < 1024 || (cfg->nfft & (cfg->nfft - 1)) != 0 ||
        (cfg->bits_per_bin != 2 && cfg->bits_per_bin != 4))
        return blocks_ok;
    return echo_run(cfg, &g, payload_scrambler, (const float *const[]){rx, rx2},
                    (const size_t[]){rx_len, rx2_len}, payload, valid, work, report);
}

long cyrinx_internal_bulk_demodulate_echo_following(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                                    const float *rx, size_t rx_len, const float *rx2,
                                                    size_t rx2_len, uint8_t *out_payload, size_t out_cap,
                                                    int *blocks_ok, int *blocks_total, double *evm_rms,
                                                    uint8_t *block_valid_out, size_t block_valid_cap,
                                                    cyrinx_bulk_diversity_diagnostics *diagnostics,
                                                    cyrinx_echo_report *report) {
    cyrinx_bulk_geometry g;
    int ok = 0, of = 0;
    if (report != NULL)
        memset(report, 0, sizeof *report);
    if (cyrinx_bulk_compute_geometry(cfg, &g) != 0 || g.n_blocks < 1 ||
        (block_valid_out == NULL) != (block_valid_cap == 0))
        return -1;
    uint8_t *valid = block_valid_out != NULL ? block_valid_out : malloc((size_t)g.n_blocks);
    if (valid == NULL)
        return -1;
    const long n = cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity(
        cfg, payload_scrambler, CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1, rx, rx_len, rx2, rx2_len,
        out_payload, out_cap, &ok, &of, evm_rms, valid,
        block_valid_out != NULL ? block_valid_cap : (size_t)g.n_blocks, diagnostics);
    if (n >= 0)
        ok = cyrinx_internal_bulk_follow_echoes(cfg, payload_scrambler, rx, rx_len, rx2, rx2_len, out_payload,
                                                valid, ok, 0.0, report);
    if (blocks_ok != NULL)
        *blocks_ok = ok;
    if (blocks_total != NULL)
        *blocks_total = of;
    if (valid != block_valid_out)
        free(valid);
    return n;
}
