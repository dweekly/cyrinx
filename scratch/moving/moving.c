/* receiver.py in C: follow echoes that change length during a frame. README.md explains the method,
 * and the names here follow receiver.py. Research only. Everything lives in memory this call owns. */
#include "core_entry.c"

enum { MV_SYMBOLS = 64, MV_GROUP = 16, MV_ROUNDS = 24, MV_SPEEDS = 8, MV_NOISES = 3, MV_STARTS = 4 };
#define MV_ITERATIONS 6 /* of the solver, at most: more changed no result worth having */
#define MV_RANKING 4    /* when only ranking speeds */
#define MV_CLOSE 1e-3
#define MV_SOUND 343.0
#define MV_STILL 0.97
static const double mv_speeds[MV_SPEEDS] = {0.0, .001, .003, .006, .01, .02, .04, .1};
static const double mv_noises[MV_NOISES] = {.1, .02, .004};

/* What one decode did, for the research scripts. */
typedef struct {
    int found, rounds, solves, shipped, starts; /* shipped: blocks the shipped receiver verified */
    double speed, ppm;
} mv_report;

typedef struct {
    double *block[96];
    int count, failed;
} mv_arena;

static double *mv_new(mv_arena *a, size_t n) {
    double *p = a->count < 96 ? (double *)calloc(n, sizeof(double)) : NULL;
    if (p == NULL)
        a->failed = 1;
    else
        a->block[a->count++] = p;
    return p;
}

typedef struct {
    double *re, *im;
} mv_complex;

static mv_complex mv_new_complex(mv_arena *a, size_t n) {
    mv_complex z = {mv_new(a, n), mv_new(a, n)};
    return z;
}

/* Running mean over an odd window, the ends repeated. `sum` holds n + w + 1. */
static void mv_box(const double *x, int n, int w, double *out, double *sum) {
    int h = w / 2;
    sum[0] = 0.0;
    for (int i = 0; i < n + 2 * h; ++i)
        sum[i + 1] = sum[i] + x[i < h ? 0 : i - h >= n ? n - 1 : i - h];
    for (int i = 0; i < n; ++i)
        out[i] = (sum[i + w] - sum[i]) / w;
}

static int mv_compare(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

/* Eigenvalues (in d) and vectors (columns of v) of a symmetric matrix, by Jacobi rotations. */
static void mv_eigen(double *a, int n, double *d, double *v) {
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

/* ---- Room: the channel in every symbol ----
 *
 * Every symbol goes through the same arithmetic, so the solver keeps them side by side: a value for
 * tap t or bin k is a row of `lanes` floats, lane 0 for the fixed taps and lane s + 1 for symbol s.
 * Compilers turn the short loops over lanes into vector instructions. */

typedef struct {
    int S, n, N, lo, groups, solves, lanes;
    double seconds, sr;     /* from one symbol to the next; samples a second */
    double *fixed, *moving; /* square roots of tap powers */
    float *amp;             /* the same, as lanes */
    float *root[MV_SPEEDS]; /* per group of bins: S rows by column j, then S rows by symbol s */
    cyrinx_rfft_plan *forward;
    cyrinx_irfft_plan *inverse;
    double *tap, *fre, *fim;      /* one transform's worth, for the callers below */
    float *turn;                  /* cos and -sin of 2 pi k / N, k < N */
    float *zr, *zi, *qr, *qi;     /* transform buffers */
    float *hr, *hi, *wr, *wi, *w; /* n rows: channel, weighted data, weights */
    float *r, *y, *d, *a;         /* N rows */
} mv_room;

static float *mv_new_float(mv_arena *a, size_t n) {
    return (float *)mv_new(a, (n + 1) / 2);
}

static int mv_root(mv_room *m, mv_arena *arena, int speed) {
    if (m->root[speed] != NULL)
        return 0;
    const int S = m->S, L = m->lanes;
    float *out = m->root[speed] = mv_new_float(arena, (size_t)m->groups * 2 * S * L);
    if (out == NULL)
        return -1;
    double R[MV_SYMBOLS * MV_SYMBOLS];
    for (int g = 0; g < m->groups; ++g, out += 2 * S * L) {
        int bin = g * MV_GROUP + MV_GROUP / 2 < m->n ? g * MV_GROUP + MV_GROUP / 2 : m->n - 1;
        double turn =
            2.0 * CYRINX_PI * (m->lo + bin) * m->sr / m->N * mv_speeds[speed] * m->seconds / MV_SOUND;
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
static void mv_transform(const mv_room *m, float *restrict zr, float *restrict zi, float *restrict qr,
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
static void mv_channel_rows(mv_room *m, int speed, const float *u) {
    const int S = m->S, L = m->lanes, half = m->N / 2;
    for (int t = 0; t < half; ++t)
        for (int l = 0; l < L; ++l) {
            size_t i = (size_t)2 * t * L + l;
            m->zr[(size_t)t * L + l] = m->amp[i] * u[i];
            m->zi[(size_t)t * L + l] = m->amp[i + L] * u[i + L];
        }
    mv_transform(m, m->zr, m->zi, m->qr, m->qi);
    for (int k = 0; k < m->n; ++k) {
        /* bin b of the real transform, from bins b and N / 2 - b of the packed one */
        const int b = m->lo + k;
        const float c = 0.5f * m->turn[2 * b], s = 0.5f * m->turn[2 * b + 1];
        const float *pr = m->zr + (size_t)b * L, *pi = m->zi + (size_t)b * L;
        const float *or_ = m->zr + (size_t)(half - b) * L, *oi = m->zi + (size_t)(half - b) * L;
        float br[MV_SYMBOLS + 8], bi[MV_SYMBOLS + 8];
        for (int l = 0; l < L; ++l) {
            float er = pr[l] + or_[l], ei = pi[l] - oi[l], dr = pi[l] + oi[l], di = or_[l] - pr[l];
            br[l] = 0.5f * er + c * dr - s * di, bi[l] = 0.5f * ei + c * di + s * dr;
        }
        float *hr = m->hr + (size_t)k * L, *hi = m->hi + (size_t)k * L;
        const float *R = m->root[speed] + (size_t)(k / MV_GROUP) * 2 * S * L;
        for (int l = 0; l < L; ++l)
            hr[l] = br[0], hi[l] = bi[0];
        for (int j = 0; j < S; ++j)
            for (int l = 0; l < L; ++l)
                hr[l] += R[j * L + l] * br[j + 1], hi[l] += R[j * L + l] * bi[j + 1];
    }
}

/* The transpose of mv_channel_rows, applied to weights times (vr, vi). */
static void mv_back(mv_room *m, int speed, const float *vr, const float *vi, float *out) {
    const int S = m->S, L = m->lanes, half = m->N / 2;
    const size_t rows = (size_t)half * L;
    for (int k = 0; k < m->n; ++k) {
        const float *R = m->root[speed] + ((size_t)(k / MV_GROUP) * 2 + 1) * S * L;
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
    mv_transform(m, m->zr, m->zi, m->qr, m->qi);
    for (int t = 0; t < half; ++t)
        for (int l = 0; l < L; ++l) {
            size_t i = (size_t)2 * t * L + l;
            out[i] = m->amp[i] * m->zr[(size_t)t * L + l];
            out[i + L] = -m->amp[i + L] * m->zi[(size_t)t * L + l];
        }
}

static double mv_dot(const float *a, const float *b, size_t n) {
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

static void mv_channel_out(const mv_room *m, mv_complex H) {
    for (int k = 0; k < m->n; ++k)
        for (int s = 0; s < m->S; ++s) {
            H.re[(size_t)s * m->n + k] = m->hr[(size_t)k * m->lanes + s + 1];
            H.im[(size_t)s * m->n + k] = m->hi[(size_t)k * m->lanes + s + 1];
        }
}

static void mv_channel(mv_room *m, int speed, const float *u, mv_complex H) {
    mv_channel_rows(m, speed, u);
    mv_channel_out(m, H);
}

/* y = r times the inverse that would be exact if the bins seen were evenly spread, when each tap is
 * coupled only to itself in other symbols, and if fixed taps were apart from moving ones. */
static void mv_precondition(mv_room *m, const float *V, const float *lam, float all) {
    const int S = m->S, L = m->lanes;
    float largest = 0.0f;
    for (int e = 0; e < S; ++e)
        largest = fmaxf(largest, lam[e]);
    for (int t = 0; t < m->N; ++t) {
        const float *r = m->r + (size_t)t * L;
        float *y = m->y + (size_t)t * L, q[MV_SYMBOLS + 8] = {0.0f};
        const float power = (float)(m->moving[t] * m->moving[t]);
        if (power * largest < 0.1f) { /* a tap this weak would hardly change */
            memcpy(y, r, (size_t)L * sizeof *y);
            y[0] = r[0] / (1.0f + 2.0f * (float)(m->fixed[t] * m->fixed[t]) * all);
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
        y[0] = r[0] / (1.0f + 2.0f * (float)(m->fixed[t] * m->fixed[t]) * all);
    }
}

/* Most likely channel H, and its u, given it was `seen` with weights w. `warm`: start from u. */
static void mv_solve(mv_room *m, int speed, mv_complex seen, const double *w, float *u, int warm, int most,
                     mv_complex H) {
    const int S = m->S, L = m->lanes;
    const size_t size = (size_t)m->N * L;
    double M[MV_SYMBOLS * MV_SYMBOLS] = {0.0}, E[MV_SYMBOLS * MV_SYMBOLS], values[MV_SYMBOLS], all = 0.0;
    float V[2 * MV_SYMBOLS * (MV_SYMBOLS + 8)] = {0.0f}, lam[MV_SYMBOLS + 8] = {0.0f};
    memset(m->hr, 0, (size_t)m->n * L * sizeof(float));
    memset(m->hi, 0, (size_t)m->n * L * sizeof(float));
    for (int g = 0; g < m->groups; ++g) {
        const float *R = m->root[speed] + ((size_t)g * 2 + 1) * S * L;
        for (int s = 0; s < S; ++s) {
            double sum = 0.0;
            for (int k = g * MV_GROUP; k < (g + 1) * MV_GROUP && k < m->n; ++k) {
                size_t from = (size_t)s * m->n + k, to = (size_t)k * L + s + 1;
                sum += w[from];
                m->w[to] = (float)w[from];
                m->hr[to] = (float)seen.re[from], m->hi[to] = (float)seen.im[from];
            }
            all += sum;
            for (int i = 0; i <= s; ++i)
                for (int j = 0; j <= s; ++j)
                    M[i * S + j] += 2.0 * sum * R[s * L + i + 1] * R[s * L + j + 1];
        }
    }
    mv_eigen(M, S, values, E);
    for (int e = 0; e < S; ++e) {
        lam[e] = (float)fmax(values[e], 0.0);
        for (int s = 0; s < S; ++s)
            V[s * L + e] = V[(S + e) * L + s + 1] = (float)E[s * S + e];
    }
    ++m->solves;
    mv_back(m, speed, m->hr, m->hi, m->r);
    mv_precondition(m, V, lam, (float)all);
    double first = mv_dot(m->r, m->y, size), rho = first;
    if (warm) {
        mv_channel_rows(m, speed, u);
        mv_back(m, speed, m->hr, m->hi, m->a);
        for (size_t i = 0; i < size; ++i)
            m->r[i] -= u[i] + m->a[i];
        mv_precondition(m, V, lam, (float)all);
        rho = mv_dot(m->r, m->y, size);
    } else {
        memset(u, 0, size * sizeof *u);
    }
    memcpy(m->d, m->y, size * sizeof *u);
    for (int k = 0; k < most && rho > 0.0; ++k) {
        mv_channel_rows(m, speed, m->d);
        mv_back(m, speed, m->hr, m->hi, m->a);
        for (size_t i = 0; i < size; ++i)
            m->a[i] += m->d[i];
        float step = (float)(rho / mv_dot(m->d, m->a, size));
        for (size_t i = 0; i < size; ++i)
            u[i] += step * m->d[i], m->r[i] -= step * m->a[i];
        mv_precondition(m, V, lam, (float)all);
        double next = mv_dot(m->r, m->y, size);
        if (next < MV_CLOSE * first)
            break;
        float keep = (float)(next / rho);
        for (size_t i = 0; i < size; ++i)
            m->d[i] = m->y[i] + keep * m->d[i];
        rho = next;
    }
    mv_channel(m, speed, u, H);
}

/* ---- Steady: symbols re-timed so the direct sound stands still ---- */

/* A natural cubic through (i, y[i]), straight beyond the ends: second derivatives in c. */
static void mv_spline(const double *y, int n, double *c) {
    double u[MV_SYMBOLS] = {0.0}, w[MV_SYMBOLS] = {0.0};
    c[0] = c[n - 1] = 0.0;
    for (int i = 1; i < n - 1; ++i) {
        double p = 4.0 - w[i - 1];
        w[i] = 1.0 / p;
        u[i] = (6.0 * (y[i + 1] - 2.0 * y[i] + y[i - 1]) - u[i - 1]) / p;
    }
    for (int i = n - 2; i > 0; --i)
        c[i] = u[i] - w[i] * c[i + 1];
}

static double mv_curve(const double *y, const double *c, int n, double t) {
    if (t <= 0.0)
        return y[0] + t * (y[1] - y[0] - c[1] / 6.0);
    if (t >= n - 1)
        return y[n - 1] + (t - (n - 1)) * (y[n - 1] - y[n - 2] + c[n - 2] / 6.0);
    int i = (int)t;
    double b = t - i, a = 1.0 - b;
    return a * y[i] + b * y[i + 1] + ((a * a * a - a) * c[i] + (b * b * b - b) * c[i + 1]) / 6.0;
}

static double mv_read(const double *table, const float *x, long len, double t) {
    const int taps = CYRINX_CLOCK_TAPS;
    long base = (long)floor(t), first = base - taps / 2 + 1;
    double pos = (t - (double)base) * CYRINX_CLOCK_PHASES, sum0 = 0.0, sum1 = 0.0;
    int p = (int)pos < CYRINX_CLOCK_PHASES ? (int)pos : CYRINX_CLOCK_PHASES - 1;
    const double *r0 = table + (size_t)p * taps, *r1 = r0 + taps;
    double part0[8] = {0.0}, part1[8] = {0.0};
    if (first >= 0 && first + taps <= len) {
        for (int j = 0; j < taps; j += 8)
            for (int q = 0; q < 8; ++q)
                part0[q] += x[first + j + q] * r0[j + q], part1[q] += x[first + j + q] * r1[j + q];
        for (int q = 0; q < 8; ++q)
            sum0 += part0[q], sum1 += part1[q];
    } else {
        for (int j = 0; j < taps; ++j)
            if (first + j >= 0 && first + j < len)
                sum0 += x[first + j] * r0[j], sum1 += x[first + j] * r1[j];
    }
    return sum0 + (pos - p) * (sum1 - sum0);
}

/* How well a delay of `at` samples explains cross spectrum c: sound only shifts, so its real part. */
static double mv_shift_score(const double *cr, const double *ci, int n, int lo, int N, double at) {
    double step = 2.0 * CYRINX_PI * at / N, sr = 0.0, si = 0.0;
    cyrinx_sum_with_ramp(cr, ci, step * lo, step, n, &sr, &si);
    return sr;
}

/* Fill Y (S by n) from x with the direct sound held still, and near[t] for the taps it occupies. Without
 * `follow`, x is read as it is and no tap counts as direct. */
static void mv_steady(mv_room *m, const cyrinx_bulk_config *cfg, const double *table, const float *x,
                      long len, int base, double ppm, mv_complex sent, int follow, mv_complex Y,
                      uint8_t *near, double *scratch) {
    const int N = m->N, S = m->S, n = m->n, sym = N + cfg->cp, width = 10;
    double slide[MV_SYMBOLS] = {0.0}, curve[MV_SYMBOLS], *h = scratch, *cr = h + N, *ci = cr + n;
    double *dr = ci + n, *di = dr + n;
    int top = 0;
    for (int pass = follow ? 0 : 2; pass <= 2; ++pass) {
        mv_spline(slide, S, curve);
        for (int s = 0; s < S; ++s) {
            for (int i = 0; i < N; ++i) {
                double at = base + cfg->cp + (double)s * sym + i;
                double late = mv_curve(slide, curve, S, s + (i - N / 2.0) / sym);
                h[i] = mv_read(table, x, len, (at + late) * (1.0 + ppm * 1e-6));
            }
            cyrinx_rfft(m->forward, h, m->fre, m->fim);
            memcpy(Y.re + (size_t)s * n, m->fre + m->lo, (size_t)n * sizeof(double));
            memcpy(Y.im + (size_t)s * n, m->fim + m->lo, (size_t)n * sizeof(double));
        }
        if (pass == 2)
            return;
        memset(m->fre, 0, (size_t)(N / 2 + 1) * sizeof(double));
        memset(m->fim, 0, (size_t)(N / 2 + 1) * sizeof(double));
        for (int k = 0; k < n; ++k) {
            m->fre[m->lo + k] = Y.re[k] * sent.re[k] + Y.im[k] * sent.im[k];
            m->fim[m->lo + k] = Y.im[k] * sent.re[k] - Y.re[k] * sent.im[k];
        }
        cyrinx_irfft(m->inverse, m->fre, m->fim, h);
        if (pass == 0) { /* the first arrival at least half as strong as the strongest */
#define AT(i) fabs(h[((i) - 64 + N) % N])
            int peak = 0;
            for (int i = 1; i < N; ++i)
                peak = AT(i) > AT(peak) ? i : peak;
            int a = peak > 200 ? peak - 200 : 0;
            while (AT(a) <= 0.5 * AT(peak) && a < peak)
                ++a;
            top = a > 2 ? a - 2 : 0;
            for (int i = top; i < a + 2; ++i)
                top = AT(i) > AT(top) ? i : top;
#undef AT
            top = (top - 64 + N) % N;
        }
        for (int t = 0; t < N; ++t) {
            int gap = abs((t - top + N + N / 2) % N - N / 2);
            near[t] = gap <= width;
            h[t] *= near[t] ? 0.5 + 0.5 * cos(CYRINX_PI * gap / (width + 1)) : 0.0;
        }
        cyrinx_rfft(m->forward, h, m->fre, m->fim);
        memcpy(dr, m->fre + m->lo, (size_t)n * sizeof(double));
        memcpy(di, m->fim + m->lo, (size_t)n * sizeof(double));
        double move[MV_SYMBOLS] = {0.0};
        for (int s = 1; s < S; ++s) {
            for (int k = 0; k < n; ++k) {
                size_t i = (size_t)s * n + k;
                double zr = Y.re[i] * sent.re[i] + Y.im[i] * sent.im[i];
                double zi = Y.im[i] * sent.re[i] - Y.re[i] * sent.im[i];
                cr[k] = zr * dr[k] + zi * di[k];
                ci[k] = zi * dr[k] - zr * di[k];
            }
            int reach = pass == 0 ? 12 : 2;
            double guess = pass > 0 ? 0.0 : move[s - 1] + (s > 2 ? 0.5 * (move[s - 1] - move[s - 2]) : 0.0);
            double best = -INFINITY, at = guess;
            for (int i = -reach * 8; i <= reach * 8; ++i) { /* eighths of a sample, then finer */
                double score = mv_shift_score(cr, ci, n, m->lo, N, guess + i / 8.0);
                if (score > best)
                    best = score, at = guess + i / 8.0;
            }
            for (double fine = 1 / 16.0; fine > 1e-3; fine /= 2)
                for (int side = -1; side <= 1; side += 2) {
                    double score = mv_shift_score(cr, ci, n, m->lo, N, at + side * fine);
                    if (score > best) {
                        best = score, at += side * fine;
                        break;
                    }
                }
            move[s] = at;
        }
        for (int s = 0; s < S; ++s)
            slide[s] += move[s];
    }
}

/* ---- decode ---- */

static double mv_uniform(cyrinx_detrng *r) {
    return ((double)(cyrinx_detrng_u64(r) >> 11) + 0.5) / 9007199254740992.0;
}

static void mv_normals(cyrinx_detrng *r, double *out, size_t n) {
    for (size_t i = 0; i < n; i += 2) {
        double a = sqrt(-2.0 * log(mv_uniform(r))), b = 2.0 * CYRINX_PI * mv_uniform(r);
        out[i] = a * cos(b);
        if (i + 1 < n)
            out[i + 1] = a * sin(b);
    }
}

typedef struct {
    mv_room room;
    mv_complex Y, x, seen;             /* heard; mean of each point sent; heard / sent */
    double *spread, *noise, *gain, *w; /* its variance; noise and channel power; weights */
    uint8_t *hide;                     /* bins kept out of a fit, to test it */
    float *trial;                      /* u of such a fit */
    mv_complex H;
} mv_state;

static void mv_fit(mv_state *q, int speed, mv_complex heard, int hidden, float *u, int warm, mv_complex H) {
    size_t size = (size_t)q->room.S * q->room.n;
    for (size_t i = 0; i < size; ++i) {
        double p = q->x.re[i] * q->x.re[i] + q->x.im[i] * q->x.im[i];
        int use = p > 1e-3 && !(hidden && q->hide[i]);
        q->w[i] = use ? p / (q->noise[i] + q->gain[i] * q->spread[i]) : 0.0;
        q->seen.re[i] = use ? (heard.re[i] * q->x.re[i] + heard.im[i] * q->x.im[i]) / p : 0.0;
        q->seen.im[i] = use ? (heard.im[i] * q->x.re[i] - heard.re[i] * q->x.im[i]) / p : 0.0;
    }
    mv_solve(&q->room, speed, q->seen, q->w, u, warm, hidden ? MV_RANKING : MV_ITERATIONS, H);
}

static double mv_residual(const mv_state *q, mv_complex heard, mv_complex H, size_t i) {
    double a = heard.re[i] - H.re[i] * q->x.re[i] + H.im[i] * q->x.im[i];
    double b = heard.im[i] - H.re[i] * q->x.im[i] - H.im[i] * q->x.re[i];
    return a * a + b * b;
}

/* Error at the hidden bins when they are left out: it ranks speeds, no more (README.md). */
static double mv_unseen(mv_state *q, mv_arena *arena, int speed) {
    if (mv_root(&q->room, arena, speed) != 0)
        return INFINITY;
    mv_fit(q, speed, q->Y, 1, q->trial, 0, q->H);
    double sum = 0.0;
    size_t count = 0;
    for (size_t i = 0; i < (size_t)q->room.S * q->room.n; ++i)
        if (q->hide[i])
            sum += mv_residual(q, q->Y, q->H, i), ++count;
    return count ? sum / (double)count : INFINITY;
}

/* One axis of a point: its levels, and which of them carry a 1 in bit b. */
static int mv_levels(int bits, double *level, int (*one)[4]) {
    int per = bits / 2, count = 1 << per;
    for (int k = 0; k < count; ++k) {
        level[k] = (2 * k - (count - 1)) / sqrt(bits == 2 ? 2.0 : 10.0);
        for (int b = 0; b < per; ++b)
            one[b][k] = ((k ^ (k >> 1)) >> (per - 1 - b)) & 1;
    }
    return count;
}

/* Set each data point's mean and variance from its bits' log-likelihood ratios. Returns the mean
 * variance. */
static double mv_expect(mv_state *q, const double *sure, int every, int bits) {
    double points[4], unsure = 0.0;
    int ones[2][4];
    const int count = mv_levels(bits, points, ones), per = bits / 2, n = q->room.n;
    size_t at = 0, seen = 0;
    for (int s = 2; s < q->room.S; ++s)
        for (int k = 0; k < n; ++k) {
            if (k % every == 0)
                continue;
            size_t i = (size_t)s * n + k;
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
                    double e = exp(p[c] - top);
                    sum += e, first += e * points[c], second += e * points[c] * points[c];
                }
                centre[a] = first / sum;
                var += second / sum - centre[a] * centre[a];
            }
            q->x.re[i] = centre[0], q->x.im[i] = centre[1], q->spread[i] = fmax(var, 0.0);
            unsure += var, ++seen;
        }
    return unsure / (double)seen;
}

/* The capture as one way of reading it gives it, and what follows from its training symbols. */
typedef struct {
    mv_complex Y;
    double *fixed, *moving; /* square roots of tap powers */
    double *gain;           /* channel power by bin */
    double level;           /* mean received power */
    int speed;              /* the best start, its noise as a share of level, and its score */
    double share, score;
} mv_view;

/* Tap powers from the training symbols, less a floor of noise read where there is least. Returns -1
 * when there is nothing to work with. */
static int mv_look(mv_room *m, mv_view *v, mv_complex sent, const uint8_t *near, double *line, double *line2,
                   double *sums) {
    const int N = m->N, n = m->n;
    /* Speakers and microphones colour sound by tens of dB. Level that out first, so that one power per
     * tap describes all bins and a weak bin's channel is not taken for noise. */
    double most = 0.0;
    for (int k = 0; k < n; ++k)
        line[k] = 0.5 * (v->Y.re[k] * v->Y.re[k] + v->Y.im[k] * v->Y.im[k] + v->Y.re[n + k] * v->Y.re[n + k] +
                         v->Y.im[n + k] * v->Y.im[n + k]);
    mv_box(line, n, 129, line2, sums); /* about 750 Hz */
    for (int k = 0; k < n; ++k)
        most = fmax(most, line2[k]);
    if (!(most > 0.0) || !isfinite(most))
        return -1;
    for (int k = 0; k < n; ++k) {
        double scale = 1.0 / sqrt(fmax(line2[k], 1e-9 * most));
        for (int s = 0; s < m->S; ++s)
            v->Y.re[(size_t)s * n + k] *= scale, v->Y.im[(size_t)s * n + k] *= scale;
    }
    memset(line, 0, (size_t)N * sizeof(double));
    v->level = 0.0;
    for (int s = 0; s < 2; ++s) {
        memset(m->fre, 0, (size_t)(N / 2 + 1) * sizeof(double));
        memset(m->fim, 0, (size_t)(N / 2 + 1) * sizeof(double));
        for (int k = 0; k < n; ++k) {
            size_t i = (size_t)s * n + k;
            m->fre[m->lo + k] = v->Y.re[i] * sent.re[i] + v->Y.im[i] * sent.im[i];
            m->fim[m->lo + k] = v->Y.im[i] * sent.re[i] - v->Y.re[i] * sent.im[i];
            v->level += (v->Y.re[i] * v->Y.re[i] + v->Y.im[i] * v->Y.im[i]) / (2.0 * n);
        }
        cyrinx_irfft(m->inverse, m->fre, m->fim, m->tap);
        for (int t = 0; t < N; ++t)
            line[t] += 0.5 * m->tap[t] * m->tap[t];
    }
    mv_box(line, N, 257, line2, sums);
    qsort(line2, (size_t)N, sizeof(double), mv_compare);
    double floor_ = line2[N / 20];
    most = 0.0;
    mv_box(line, N, 13, line2, sums);
    for (int t = 0; t < N; ++t) {
        line2[t] = fmax(line2[t] - floor_, 0.0);
        most = fmax(most, line2[t]);
    }
    if (!(most > 0.0) || !isfinite(v->level))
        return -1;
    for (int t = 0; t < N; ++t) {
        double p = line2[t] + 1e-6 * most;
        v->fixed[t] = near[t] ? sqrt(MV_STILL * p) : 0.0;
        v->moving[t] = sqrt(near[t] ? (1.0 - MV_STILL) * p : p);
    }
    for (int k = 0; k < n; ++k)
        line[k] = 0.5 * (v->Y.re[k] * v->Y.re[k] + v->Y.im[k] * v->Y.im[k] + v->Y.re[n + k] * v->Y.re[n + k] +
                         v->Y.im[n + k] * v->Y.im[n + k]);
    mv_box(line, n, 33, v->gain, sums);
    return 0;
}

/* Work from this view, as if nothing were known yet but its tap powers. */
static void mv_take(mv_state *q, const mv_view *v) {
    mv_room *m = &q->room;
    q->Y = v->Y, m->fixed = v->fixed, m->moving = v->moving;
    for (int t = 0; t < m->N; ++t)
        for (int s = 0; s <= m->S; ++s)
            m->amp[(size_t)t * m->lanes + s] = (float)(s == 0 ? v->fixed[t] : v->moving[t]);
    for (int s = 0; s < m->S; ++s)
        memcpy(q->gain + (size_t)s * m->n, v->gain, (size_t)m->n * sizeof(double));
}

/* Decode one frame of a QPSK or 16-QAM profile. payload holds the frame's payload bytes and valid one
 * flag per block. The shipped receiver runs first, and what it verified is kept and helps the rest.
 * Returns blocks valid, or -1 on bad arguments or no memory. */
int mv_decode(const cyrinx_bulk_config *cfg, uint32_t scrambler, const float *x, size_t len, uint8_t *payload,
              uint8_t *valid, mv_report *report) {
    cyrinx_bulk_geometry g;
    memset(report, 0, sizeof *report);
    if (cyrinx_bulk_compute_geometry(cfg, &g) != 0 || cfg->n_sym + 2 > MV_SYMBOLS || cfg->nfft % 8 != 0 ||
        (cfg->bits_per_bin != 2 && cfg->bits_per_bin != 4) || len > INT_MAX)
        return -1;
    const int S = cfg->n_sym + 2, n = g.n_used, N = cfg->nfft, bits = cfg->bits_per_bin,
              every = cfg->pilot_every;
    const int np = g.n_pilots;
    const int lanes = (S + 8) / 8 * 8;
    const size_t size = (size_t)S * n, taps = (size_t)N * lanes, bins = (size_t)n * lanes;
    memset(valid, 0, (size_t)g.n_blocks);
    mv_arena arena = {.count = 0};
    mv_state q = {.room = {.S = S,
                           .n = n,
                           .N = N,
                           .lanes = lanes,
                           .lo = g.bin_lo,
                           .groups = (n + MV_GROUP - 1) / MV_GROUP,
                           .seconds = (double)(N + cfg->cp) / cfg->sr,
                           .sr = cfg->sr}};
    mv_room *m = &q.room;
    int result = -1;
    float *work = malloc(len * sizeof *work);
    double *table = cyrinx_clock_filters_create();
    uint8_t *bytes = calloc((size_t)g.cap * 3 + g.info_bits + size + N + g.payload_bytes + g.n_blocks, 1);
    int *owner = malloc((size_t)g.cap * sizeof *owner);
    m->forward = cyrinx_rfft_create(N), m->inverse = cyrinx_irfft_create(N);
    mv_view views[2]; /* the direct sound held still, and as heard */
    for (int i = 0; i < 2; ++i)
        views[i] = (mv_view){.Y = mv_new_complex(&arena, size),
                             .fixed = mv_new(&arena, N),
                             .moving = mv_new(&arena, N),
                             .gain = mv_new(&arena, n)};
    m->tap = mv_new(&arena, N), m->fre = mv_new(&arena, N / 2 + 1), m->fim = mv_new(&arena, N / 2 + 1);
    m->amp = mv_new_float(&arena, taps), m->turn = mv_new_float(&arena, 2 * (size_t)N);
    m->zr = mv_new_float(&arena, taps / 2), m->zi = mv_new_float(&arena, taps / 2);
    m->qr = mv_new_float(&arena, taps / 2), m->qi = mv_new_float(&arena, taps / 2);
    m->hr = mv_new_float(&arena, bins), m->hi = mv_new_float(&arena, bins);
    m->wr = mv_new_float(&arena, bins), m->wi = mv_new_float(&arena, bins), m->w = mv_new_float(&arena, bins);
    m->r = mv_new_float(&arena, taps), m->y = mv_new_float(&arena, taps);
    m->d = mv_new_float(&arena, taps), m->a = mv_new_float(&arena, taps);
    q.x = mv_new_complex(&arena, size), q.seen = mv_new_complex(&arena, size);
    q.H = mv_new_complex(&arena, size);
    q.spread = mv_new(&arena, size), q.noise = mv_new(&arena, size), q.gain = mv_new(&arena, size);
    q.w = mv_new(&arena, size), q.trial = mv_new_float(&arena, taps);
    float *ours = mv_new_float(&arena, taps), *theirs = mv_new_float(&arena, taps),
          *normal = mv_new_float(&arena, taps);
    double *steady = mv_new(&arena, (size_t)N + 4 * (size_t)n);
    mv_complex hiss = mv_new_complex(&arena, size), G = mv_new_complex(&arena, size),
               heard = mv_new_complex(&arena, size);
    mv_complex guess = mv_new_complex(&arena, size);
    double *llr = mv_new(&arena, g.cap), *sure = mv_new(&arena, g.cap), *line = mv_new(&arena, N + n),
           *line2 = mv_new(&arena, N + n);
    double *sums = mv_new(&arena, N + 1024), *miss = mv_new(&arena, size), *ratio = mv_new(&arena, np);
    if (work == NULL || table == NULL || bytes == NULL || owner == NULL || m->forward == NULL ||
        m->inverse == NULL || arena.failed)
        goto done;
    uint8_t *known = bytes, *value = known + g.cap, *again = value + g.cap, *info = again + g.cap;
    uint8_t *near = info + g.info_bits, *data = near + N;
    q.hide = data + g.payload_bytes;

    int total = 0, of = 0;
    double evm = 0.0;
    if (cyrinx_bulk_demod_clock_corrected(cfg, scrambler, x, len, NULL, 0, payload, g.payload_bytes, &total,
                                          &of, &evm, valid, (size_t)g.n_blocks, NULL) < 0) {
        total = 0;
        memset(valid, 0, (size_t)g.n_blocks);
    }
    report->shipped = total;
    if (total == g.n_blocks) {
        report->found = 1;
        result = total;
        goto done;
    }
    tr_owner(cfg, owner);
    if (total > 0 && tr_encode(cfg, scrambler, payload, value) != 0)
        goto done;
    for (int i = 0; i < g.cap; ++i) {
        known[i] = owner[i] >= 0 && valid[owner[i]];
        sure[i] = known[i] ? (value[i] ? -60.0 : 60.0) : 0.0;
    }

    int base = tr_front(cfg, x, len, work, &report->ppm);
    if (base < 0) {
        result = total;
        goto done;
    }
    report->found = 1;
    for (int s = 0; s < 2; ++s)
        cyrinx_phase_symbols(0x5EED + (uint64_t)s, n, q.x.re + (size_t)s * n, q.x.im + (size_t)s * n);
    cyrinx_phase_symbols(0xBEEF, np, line, line2);
    for (int s = 2; s < S; ++s)
        for (int k = 0; k < n; ++k) {
            size_t i = (size_t)s * n + k;
            if (k % every == 0)
                q.x.re[i] = line[k / every], q.x.im[i] = line2[k / every];
            else
                q.spread[i] = 1.0;
        }
    if (total > 0)
        mv_expect(&q, sure, every, bits);

    for (int t = 0; t < N; ++t) {
        m->turn[2 * t] = (float)cos(2.0 * CYRINX_PI * t / N);
        m->turn[2 * t + 1] = (float)-sin(2.0 * CYRINX_PI * t / N);
    }
    for (int i = 0; i < 2; ++i) {
        mv_steady(m, cfg, table, x, (long)len, base, report->ppm, q.x, i == 0, views[i].Y, near, steady);
        if (mv_look(m, &views[i], q.x, near, line, line2, sums) != 0) {
            result = total;
            goto done;
        }
    }

    cyrinx_detrng rng;
    cyrinx_detrng_init(&rng, 1);
    for (int t = 0; t < N; ++t) {
        double drawn[MV_SYMBOLS + 1];
        mv_normals(&rng, drawn, (size_t)S + 1);
        for (int s = 0; s <= S; ++s)
            normal[(size_t)t * lanes + s] = (float)drawn[s];
    }
    mv_normals(&rng, hiss.re, size);
    mv_normals(&rng, hiss.im, size);
    for (int s = 2; s < S; ++s)
        for (int k = 0; k < n; k += every)
            q.hide[(size_t)s * n + k] = mv_uniform(&rng) < 0.2;
    for (int i = 0; i < 2; ++i) {
        mv_view *view = &views[i];
        view->score = INFINITY;
        mv_take(&q, view);
        for (int a = 0; a < MV_NOISES; ++a) {
            for (size_t j = 0; j < size; ++j)
                q.noise[j] = mv_noises[a] * view->level;
            for (int v = 0; v < MV_SPEEDS; v += 2) {
                double score = mv_unseen(&q, &arena, v) / view->level;
                if (score < view->score)
                    view->score = score, view->speed = v, view->share = mv_noises[a];
            }
        }
    }
    /* A start from the wrong view or speed can settle on a wrong answer, so a frame left unfinished is
     * started again. Blocks once valid stay, and their bits are known from then on. */
    const int better = views[1].score < views[0].score, best = views[better].speed;
    const struct {
        int view, speed;
    } starts[MV_STARTS] = {{better, best},
                           {!better, views[!better].speed},
                           {better, best < 4 ? 5 : 2},
                           {better, best < 4 ? 7 : 4}};
    int speed = best;

    double points[4];
    int ones[2][4];
    const int count = mv_levels(bits, points, ones), per = bits / 2;
    for (int t = 0; t < MV_STARTS && total < g.n_blocks; ++t) {
        double doubt[MV_ROUNDS + 1] = {INFINITY};
        int warm = 0;
        report->starts = 10 * report->starts + 1 + starts[t].view;
        const mv_view *view = &views[starts[t].view];
        const double level = view->level;
        speed = starts[t].speed;
        mv_take(&q, view);
        for (size_t i = 0; i < size; ++i)
            q.noise[i] = view->share * level;
        for (int i = 0; i < g.cap; ++i)
            sure[i] = known[i] ? (value[i] ? -60.0 : 60.0) : 0.0;
        mv_expect(&q, sure, every, bits);
        for (int r = 0; r < MV_ROUNDS; ++r) {
            if (r == 1 || r == 3 || r == 7 || r == 13) { /* again, now that data bins can be predicted too */
                for (size_t i = 2 * (size_t)n; i < size; ++i)
                    q.hide[i] = q.spread[i] < 0.1 && mv_uniform(&rng) < 0.15;
                double score[MV_SPEEDS];
                for (int v = 0; v < MV_SPEEDS; ++v)
                    score[v] = -1.0;
                for (int before = -1; before != speed;) {
                    before = speed;
                    for (int v = before - 1; v <= before + 1; ++v)
                        if (v >= 0 && v < MV_SPEEDS && score[v] < 0.0)
                            score[v] = mv_unseen(&q, &arena, v);
                    for (int v = before - 1; v <= before + 1; ++v)
                        if (v >= 0 && v < MV_SPEEDS && score[v] < score[speed])
                            speed = v;
                }
            }
            if (mv_root(m, &arena, speed) != 0)
                goto done;
            for (int repeat = 0; repeat < (r == 0 ? 3 : 1); ++repeat) {
                mv_fit(&q, speed, q.Y, 0, ours, warm, q.H);
                /* The error to expect: hear a made-up channel the same way and estimate it the same way. */
                mv_channel(m, speed, normal, G);
                for (size_t i = 0; i < size; ++i) {
                    double a = sqrt(0.5 * (q.noise[i] + q.gain[i] * q.spread[i]));
                    heard.re[i] = G.re[i] * q.x.re[i] - G.im[i] * q.x.im[i] + a * hiss.re[i];
                    heard.im[i] = G.re[i] * q.x.im[i] + G.im[i] * q.x.re[i] + a * hiss.im[i];
                }
                mv_fit(&q, speed, heard, 0, theirs, warm, guess);
                warm = 1;
                double mean = 0.0;
                memset(line, 0, (size_t)n * sizeof(double));
                for (int s = 0; s < S; ++s)
                    for (int k = 0; k < n; ++k) {
                        size_t i = (size_t)s * n + k;
                        double a = guess.re[i] - G.re[i], b = guess.im[i] - G.im[i];
                        miss[i] = a * a + b * b;
                        line[k] += miss[i] / S;
                        mean += miss[i] / (double)size;
                    }
                mv_box(line, n, 129, line2, sums);
                for (int s = 0; s < S; ++s) {
                    double *row = miss + (size_t)s * n, own = 0.0;
                    for (int k = 0; k < n; ++k)
                        own += row[k] / n;
                    mv_box(row, n, 129, line, sums);
                    for (int k = 0; k < n; ++k)
                        row[k] = 0.5 * line[k] + 0.5 * line2[k] * own / (mean + 1e-300);
                }
                /* Scale the noise by what is left at the pilots over what this model says should be: by
                 * symbol first, so that a click in one says nothing about the others, then by frequency. */
                double by_symbol[MV_SYMBOLS] = {1.0, 1.0}, *above = line, *below = line + np;
                memset(line, 0, 2 * (size_t)np * sizeof(double));
                for (int s = 2; s < S; ++s) {
                    double left = 0.0, due = 1e-300;
                    for (int j = 0; j < np; ++j) {
                        size_t i = (size_t)s * n + (size_t)j * every;
                        left += mv_residual(&q, q.Y, q.H, i), due += mv_residual(&q, heard, guess, i);
                    }
                    by_symbol[s] = fmin(fmax(left / due, 0.1), 100.0);
                    for (int j = 0; j < np; ++j) {
                        size_t i = (size_t)s * n + (size_t)j * every;
                        above[j] += mv_residual(&q, q.Y, q.H, i) / (by_symbol[s] * due);
                        below[j] += mv_residual(&q, heard, guess, i) / due;
                    }
                }
                mv_box(above, np, 31, line2, sums);
                mv_box(below, np, 31, ratio, sums);
                for (int j = 0; j < np; ++j)
                    ratio[j] = fmin(fmax(line2[j] / (ratio[j] + 1e-300), 0.1), 10.0);
                for (int s = 0; s < S; ++s)
                    for (int k = 0; k < n; ++k) {
                        int j = k / every;
                        double part = (double)(k - j * every) / every;
                        double b = j + 1 < np ? ratio[j] + part * (ratio[j + 1] - ratio[j]) : ratio[np - 1];
                        size_t i = (size_t)s * n + k;
                        q.noise[i] = fmax(q.noise[i] * by_symbol[s] * b, 1e-6 * level);
                    }
            }
            size_t at = 0;
            for (int s = 2; s < S; ++s)
                for (int k = 0; k < n; ++k) {
                    if (k % every == 0)
                        continue;
                    size_t i = (size_t)s * n + k;
                    double hr = q.H.re[i], hi = q.H.im[i], p = hr * hr + hi * hi + 1e-15;
                    double axis[2] = {(q.Y.re[i] * hr + q.Y.im[i] * hi) / p,
                                      (q.Y.im[i] * hr - q.Y.re[i] * hi) / p};
                    double scale = p / (q.noise[i] + miss[i]);
                    for (int a = 0; a < 2; ++a)
                        for (int b = 0; b < per; ++b, ++at) {
                            double best[2] = {INFINITY, INFINITY};
                            for (int c = 0; c < count; ++c) {
                                double e = (axis[a] - points[c]) * (axis[a] - points[c]);
                                best[ones[b][c]] = fmin(best[ones[b][c]], e);
                            }
                            llr[at] = known[at] ? (value[at] ? -60.0 : 60.0) : (best[1] - best[0]) * scale;
                        }
                }
            uint8_t fresh[4096] = {0};
            if (g.n_blocks > (int)sizeof fresh)
                goto done;
            tr_decode(cfg, scrambler, llr, data, fresh, info, again);
            for (int b = 0; b < g.n_blocks; ++b)
                if (fresh[b] && !valid[b]) {
                    memcpy(payload + (size_t)b * CYRINX_BULK_CRC_BLOCK,
                           data + (size_t)b * CYRINX_BULK_CRC_BLOCK, CYRINX_BULK_CRC_BLOCK);
                    valid[b] = 1; /* and stays so */
                    ++total;
                }
            ++report->rounds;
            if (total == g.n_blocks)
                break;
            for (int i = 0; i < g.cap; ++i)
                if (owner[i] >= 0 && fresh[owner[i]])
                    value[i] = again[i], known[i] = 1;
            tr_soft(cfg, llr, sure);
            for (int i = 0; i < g.cap; ++i)
                sure[i] = known[i] ? (value[i] ? -60.0 : 60.0) : fmin(fmax(sure[i], -60.0), 60.0);
            double unsure = mv_expect(&q, sure, every, bits);
            for (int s = 0; s < S; ++s) {
                for (int k = 0; k < n; ++k) {
                    size_t i = (size_t)s * n + k;
                    line[k] = q.H.re[i] * q.H.re[i] + q.H.im[i] * q.H.im[i];
                }
                mv_box(line, n, 9, q.gain + (size_t)s * n, sums);
            }
            doubt[r + 1] = unsure;
            if (r >= 4 && doubt[r + 1] > 0.99 * doubt[r - 2])
                break; /* no longer getting surer */
        }
    }
    report->speed = mv_speeds[speed];
    result = total;
done:
    report->solves = m->solves;
    for (int i = 0; i < arena.count; ++i)
        free(arena.block[i]);
    if (m->forward != NULL)
        cyrinx_rfft_destroy(m->forward);
    if (m->inverse != NULL)
        cyrinx_irfft_destroy(m->inverse);
    free(work), free(table), free(bytes), free(owner);
    return result;
}
