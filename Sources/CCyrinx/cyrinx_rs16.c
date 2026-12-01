/* Reed-Solomon over GF(16), errors and erasures. See cyrinx/cyrinx_rs16.h.
 *
 * Decoder method. With syndromes S_i = r(alpha^i), i = 0..3, an error pattern
 * confined to a position set P (|P| <= 4) satisfies
 *     S_i = sum over p in P of Y_p * X_p^i,   X_p = alpha^(n-1-p),
 * a Vandermonde system in the error values Y_p. The decoder takes P as the
 * erasures plus every set of e candidate error positions, e = 0, 1, ... while
 * 2e + f <= 4, solves the first |P| equations, and accepts the first P whose
 * solution also satisfies the remaining equations and gives every candidate
 * error position a nonzero value. Since 2e + f <= 4 < d = 5, at most one
 * codeword lies in that budget, so the search order cannot change the result;
 * it only makes the smallest e win. At n = 15 that is at most 1 + 15 + 105
 * solves of a system of at most four unknowns: small, bounded and simple to
 * check, which is why it is used here instead of Berlekamp-Massey.
 */
#include "cyrinx/cyrinx_rs16.h"

#include <string.h>

/* alpha^i for i = 0..29 (doubled so a sum of two logs indexes directly). */
static const uint8_t k_exp[30] = {1, 2, 4, 8, 3, 6, 12, 11, 5, 10, 7, 14, 15, 13, 9,
                                  1, 2, 4, 8, 3, 6, 12, 11, 5, 10, 7, 14, 15, 13, 9};
/* log_alpha(x) for x = 1..15; entry 0 is unused. */
static const uint8_t k_log[16] = {0, 0, 1, 4, 2, 8, 5, 10, 3, 14, 9, 7, 6, 13, 11, 12};

static uint8_t gf_mul(uint8_t a, uint8_t b) {
    if (a == 0 || b == 0) {
        return 0;
    }
    return k_exp[k_log[a] + k_log[b]];
}

static uint8_t gf_inv(uint8_t a) {
    /* a != 0 by every caller's construction */
    return k_exp[(15u - k_log[a]) % 15u];
}

/* alpha^e for any e >= 0 */
static uint8_t gf_alpha_pow(unsigned e) {
    return k_exp[e % 15u];
}

static bool valid_len(size_t n) {
    return n > CYRINX_RS16_PARITY && n <= CYRINX_RS16_MAX_N;
}

static bool nibbles_valid(const uint8_t *v, size_t n) {
    for (size_t i = 0; i < n; ++i) {
        if (v[i] > 15u) {
            return false;
        }
    }
    return true;
}

cyrinx_abi_status_t cyrinx_rs16_encode(const uint8_t *message, size_t codeword_len, uint8_t *codeword) {
    if (message == NULL || codeword == NULL || !valid_len(codeword_len)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const size_t k = codeword_len - CYRINX_RS16_PARITY;
    if (!nibbles_valid(message, k)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    /* generator g(x) = prod_{i=0..3} (x + alpha^i), descending, g[0] = 1 */
    uint8_t g[CYRINX_RS16_PARITY + 1] = {1, 0, 0, 0, 0};
    for (unsigned i = 0; i < CYRINX_RS16_PARITY; ++i) {
        const uint8_t root = gf_alpha_pow(i);
        /* multiply the degree-i polynomial g[0..i] by (x + root) */
        for (unsigned j = i + 1; j > 0; --j) {
            g[j] = (uint8_t)(g[j] ^ gf_mul(g[j - 1], root));
        }
    }
    /* remainder of message(x) * x^4 divided by g(x), by the usual LFSR */
    uint8_t parity[CYRINX_RS16_PARITY] = {0, 0, 0, 0};
    for (size_t i = 0; i < k; ++i) {
        const uint8_t feedback = (uint8_t)(message[i] ^ parity[0]);
        for (unsigned j = 0; j + 1 < CYRINX_RS16_PARITY; ++j) {
            parity[j] = (uint8_t)(parity[j + 1] ^ gf_mul(feedback, g[j + 1]));
        }
        parity[CYRINX_RS16_PARITY - 1] = gf_mul(feedback, g[CYRINX_RS16_PARITY]);
    }
    if (codeword != message) {
        memmove(codeword, message, k);
    }
    memcpy(codeword + k, parity, CYRINX_RS16_PARITY);
    return CYRINX_STATUS_OK;
}

/* Solve sum_{j<m} Y_j X_j^i = S_i for i < m (m <= 4, X_j distinct, nonzero),
 * then report whether the solution also satisfies the equations m..3. */
static bool solve_errata(const uint8_t *x, unsigned m, const uint8_t synd[CYRINX_RS16_PARITY],
                         uint8_t *y_out) {
    if (m == 0) {
        for (unsigned i = 0; i < CYRINX_RS16_PARITY; ++i) {
            if (synd[i] != 0) {
                return false;
            }
        }
        return true;
    }
    uint8_t a[CYRINX_RS16_PARITY][CYRINX_RS16_PARITY + 1];
    for (unsigned i = 0; i < m; ++i) {
        for (unsigned j = 0; j < m; ++j) {
            /* X_j^i */
            a[i][j] = (i == 0) ? 1u : gf_alpha_pow(k_log[x[j]] * i);
        }
        a[i][m] = synd[i];
    }
    /* Gauss-Jordan elimination; a Vandermonde matrix with distinct nonzero
     * nodes is nonsingular, but pivot defensively anyway. */
    for (unsigned col = 0; col < m; ++col) {
        unsigned pivot = col;
        while (pivot < m && a[pivot][col] == 0) {
            ++pivot;
        }
        if (pivot == m) {
            return false;
        }
        if (pivot != col) {
            for (unsigned j = 0; j <= m; ++j) {
                const uint8_t t = a[col][j];
                a[col][j] = a[pivot][j];
                a[pivot][j] = t;
            }
        }
        const uint8_t inv = gf_inv(a[col][col]);
        for (unsigned j = 0; j <= m; ++j) {
            a[col][j] = gf_mul(a[col][j], inv);
        }
        for (unsigned row = 0; row < m; ++row) {
            if (row != col && a[row][col] != 0) {
                const uint8_t f = a[row][col];
                for (unsigned j = 0; j <= m; ++j) {
                    a[row][j] = (uint8_t)(a[row][j] ^ gf_mul(f, a[col][j]));
                }
            }
        }
    }
    for (unsigned j = 0; j < m; ++j) {
        y_out[j] = a[j][m];
    }
    for (unsigned i = m; i < CYRINX_RS16_PARITY; ++i) {
        uint8_t s = 0;
        for (unsigned j = 0; j < m; ++j) {
            s = (uint8_t)(s ^ gf_mul(y_out[j], gf_alpha_pow(k_log[x[j]] * i)));
        }
        if (s != synd[i]) {
            return false;
        }
    }
    return true;
}

/* Try the errata set erasures + errors; on success apply it and return true. */
static bool try_errata(uint8_t *cw, size_t n, const uint8_t synd[CYRINX_RS16_PARITY], const uint8_t *pos,
                       unsigned erasure_count, unsigned m, uint32_t *out_corrected) {
    uint8_t x[CYRINX_RS16_PARITY];
    uint8_t y[CYRINX_RS16_PARITY];
    for (unsigned j = 0; j < m; ++j) {
        x[j] = gf_alpha_pow((unsigned)(n - 1u - pos[j]));
    }
    if (!solve_errata(x, m, synd, y)) {
        return false;
    }
    for (unsigned j = erasure_count; j < m; ++j) {
        if (y[j] == 0) {
            return false; /* a candidate error position that holds no error */
        }
    }
    uint32_t changed = 0;
    for (unsigned j = 0; j < m; ++j) {
        if (y[j] != 0) {
            cw[pos[j]] = (uint8_t)(cw[pos[j]] ^ y[j]);
            ++changed;
        }
    }
    if (out_corrected != NULL) {
        *out_corrected = changed;
    }
    return true;
}

cyrinx_abi_status_t cyrinx_rs16_decode(uint8_t *codeword, size_t codeword_len, const uint8_t *erasures,
                                       size_t erasure_count, uint32_t *out_corrected) {
    if (codeword == NULL || !valid_len(codeword_len) || erasure_count > CYRINX_RS16_PARITY ||
        (erasures == NULL && erasure_count != 0) || !nibbles_valid(codeword, codeword_len)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const size_t n = codeword_len;
    bool erased[CYRINX_RS16_MAX_N] = {false};
    uint8_t pos[CYRINX_RS16_PARITY];
    for (size_t i = 0; i < erasure_count; ++i) {
        if (erasures[i] >= n || erased[erasures[i]]) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
        erased[erasures[i]] = true;
        pos[i] = erasures[i];
    }
    uint8_t synd[CYRINX_RS16_PARITY];
    bool clean = true;
    for (unsigned i = 0; i < CYRINX_RS16_PARITY; ++i) {
        /* Horner evaluation of the descending-order polynomial at alpha^i */
        const uint8_t xi = gf_alpha_pow(i);
        uint8_t s = 0;
        for (size_t p = 0; p < n; ++p) {
            s = (uint8_t)(gf_mul(s, xi) ^ codeword[p]);
        }
        synd[i] = s;
        clean = clean && s == 0;
    }
    if (clean) {
        if (out_corrected != NULL) {
            *out_corrected = 0;
        }
        return CYRINX_STATUS_OK;
    }
    const unsigned f = (unsigned)erasure_count;
    const unsigned max_errors = (CYRINX_RS16_PARITY - f) / 2u;
    if (try_errata(codeword, n, synd, pos, f, f, out_corrected)) {
        return CYRINX_STATUS_OK;
    }
    if (max_errors >= 1u) {
        for (unsigned a = 0; a < n; ++a) {
            if (erased[a]) {
                continue;
            }
            pos[f] = (uint8_t)a;
            if (try_errata(codeword, n, synd, pos, f, f + 1u, out_corrected)) {
                return CYRINX_STATUS_OK;
            }
        }
    }
    if (max_errors >= 2u) {
        for (unsigned a = 0; a < n; ++a) {
            if (erased[a]) {
                continue;
            }
            for (unsigned b = a + 1u; b < n; ++b) {
                if (erased[b]) {
                    continue;
                }
                pos[f] = (uint8_t)a;
                pos[f + 1u] = (uint8_t)b;
                if (try_errata(codeword, n, synd, pos, f, f + 2u, out_corrected)) {
                    return CYRINX_STATUS_OK;
                }
            }
        }
    }
    return CYRINX_STATUS_ERR_DECODE;
}
