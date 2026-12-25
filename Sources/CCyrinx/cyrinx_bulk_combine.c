/* Adding up the copies of a block.
 *
 * A block that fails its CRC is sent again with the same bytes, and a frame with room to spare holds several
 * copies of its own blocks. The place in the frame differs, and with it the scrambler. But the code is
 * linear: the coded bits of a block are those of its bytes XOR those of the scrambler at its place. So
 * flipping the soft bits where the coded scrambler is 1 gives the same coded bits at any place, but for the
 * first six steps, which depend on the block before; those are left out. Nothing says which block is a copy
 * of which. It shows in the soft bits, which agree over thousands of positions.
 *
 * Two blocks with nearly equal bytes, such as two of a run of zeros, agree as well. Their CRCs do not, so
 * that part is looked at separately, but in much noise it does not settle it. The sum of two different blocks
 * mostly reads as neither, or as the one heard better: a block that was sent, with its own header and CRC,
 * found at the place of the other. So a caller has to go by what a block says it is, not by its place, and a
 * block that was read this way is marked. */
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx_bulk_internal.h"

#define COMBINE_SCALE 8.0 /* stored steps for one unit of log-likelihood ratio */
#define COMBINE_FIRST 12  /* coded bits that depend on the block before */
/* How far above chance two blocks must agree to be copies, in standard deviations. */
#define COMBINE_ALIKE 7.0
/* Of two that agree, the better one is chosen with this extra weight on the coded bits of a block's first 16
 * bytes and its CRC, where nearly equal blocks differ. */
#define COMBINE_NAMES 8
#define COMBINE_CRC (CYRINX_COMBINE_BITS - 2 * 8 * 4) /* first coded bit of a block's CRC */
/* How likely the CRC part must make it that they are copies, as the logarithm of the ratio: to add them, and
 * to forget what was kept because the block has arrived. */
#define COMBINE_ADD (-1.0)
#define COMBINE_FORGET 1.0
/* What is older than this belongs to something that was given up. The link sends lost blocks again within
 * seconds, but a noisy link takes many rounds. */
#define COMBINE_SECONDS 60
/* After this many sounds that did not make it readable, a sum may be of different blocks: start again. */
#define COMBINE_SOUNDS 12

/* Whether two blocks are copies as far as one can hear. *out_choice says which of several is the most alike.
 */
static int combine_alike(const int8_t *a, const int8_t *b, double least, double *out_choice) {
    int64_t sum = 0, square = 0, names = 0, crc = 0, crc_square = 0;
    for (int i = COMBINE_FIRST; i < CYRINX_COMBINE_BITS; ++i) {
        const int32_t p = (int32_t)a[i] * b[i];
        sum += p, square += (int64_t)p * p;
        if (i < 2 * 8 * 16 || i >= COMBINE_CRC)
            names += p;
        if (i >= COMBINE_CRC)
            crc += p, crc_square += (int64_t)p * p;
    }
    const double root = sqrt((double)square + 1.0), alike = (double)sum / root;
    *out_choice = alike + COMBINE_NAMES * (double)names / root;
    if (!(alike > COMBINE_ALIKE))
        return 0;
    /* The CRC parts of copies agree as the rest does, and those of others do not agree at all. */
    const double expected = (double)sum * (double)crc_square / ((double)square + 1.0);
    /* The 1 is for a CRC of which nothing was heard: enough to add, but not to forget. */
    return expected * ((double)crc - expected / 2.0) >= least * ((double)crc_square + 1.0);
}

/* Whether the slot holds something that may still be of use to a sound that starts at `at`. */
static int combine_live(const cyrinx_combine_store *store, int s, uint64_t at, int sr) {
    const cyrinx_combine_slot *slot = &store->slot[s];
    return slot->used && (at <= slot->end || at - slot->end <= (uint64_t)COMBINE_SECONDS * (uint64_t)sr);
}

/* Forget what was kept of a block that has arrived. */
static void combine_forget(cyrinx_combine_store *store, const uint8_t *block) {
    enum { BITS = CYRINX_COMBINE_BITS };
    uint8_t bits[BITS / 2], coded[BITS + 12];
    int8_t sent[BITS];
    const uint32_t crc = cyrinx_bulk_crc32(block, CYRINX_BULK_CRC_BLOCK);
    for (int i = 0; i < 8 * CYRINX_BULK_CRC_BLOCK; ++i)
        bits[i] = (uint8_t)(block[i / 8] >> (7 - i % 8) & 1);
    for (int i = 0; i < 32; ++i)
        bits[8 * CYRINX_BULK_CRC_BLOCK + i] = (uint8_t)(crc >> (31 - i) & 1);
    cyrinx_conv_encode(bits, BITS / 2, coded);
    for (int i = 0; i < BITS; ++i)
        sent[i] = coded[i] ? -64 : 64;
    double choice;
    for (int s = 0; s < CYRINX_COMBINE_SLOTS; ++s)
        if (store->slot[s].used && combine_alike(sent, store->slot[s].soft, COMBINE_FORGET, &choice))
            store->slot[s].used = 0;
}

/* Whether the slot may already hold the sound that starts at `at`: it began before the last one there ended.
 */
static int combine_again(const cyrinx_combine_slot *slot, uint64_t at) {
    return at < slot->end;
}

static int8_t combine_clip(int v) {
    return (int8_t)(v > 127 ? 127 : v < -127 ? -127 : v);
}

int cyrinx_internal_bulk_combine(cyrinx_combine_store *store, const cyrinx_bulk_config *cfg,
                                 uint32_t payload_scrambler, const double *soft, uint64_t at,
                                 uint8_t *payload, uint8_t *valid, int blocks_ok) {
    cyrinx_bulk_geometry g;
    if (cyrinx_bulk_compute_geometry(cfg, &g) != 0)
        return -1;
    int held = 0;
    for (int s = 0; s < CYRINX_COMBINE_SLOTS; ++s)
        held += store->slot[s].used != 0;
    if (held == 0 && blocks_ok == g.n_blocks)
        return blocks_ok; /* nothing to add and nothing to forget */
    int result = -1;
    const uint64_t end = at + (uint64_t)g.frame_samples;
    enum { BITS = CYRINX_COMBINE_BITS };
    const size_t info = (size_t)g.info_bits, coded = 2 * (info + 6), blocks = (size_t)g.n_blocks;
    uint8_t *bits = calloc(info, 1), *flip = malloc(coded), *bytes = malloc((size_t)g.payload_bytes);
    uint8_t *good = malloc(blocks);
    int8_t *own = malloc(blocks * BITS);           /* each block as heard now, without the scrambler */
    int *sum = calloc(blocks * BITS, sizeof(int)); /* the copies of a block, at the first of them */
    /* The first copy of each block in this frame. What the store has of it, or -1; -2 if that may be this
     * sound. */
    int *first = malloc(blocks * sizeof(int)), *slot = malloc(blocks * sizeof(int));
    double *full = malloc(coded * sizeof(double));
    if (bits == NULL || flip == NULL || bytes == NULL || good == NULL || own == NULL || sum == NULL ||
        first == NULL || slot == NULL || full == NULL)
        goto done;
    cyrinx_internal_scramble_framed_bits(payload_scrambler, bits, blocks * (BITS / 2));
    cyrinx_conv_encode(bits, info, flip);
    int added = 0;
    for (size_t b = 0; b < blocks; ++b) {
        int8_t *mine = own + b * BITS;
        for (size_t i = 0; i < BITS; ++i) {
            const double v = fmin(fmax(COMBINE_SCALE * soft[b * BITS + i], -127.0), 127.0);
            mine[i] = i < COMBINE_FIRST || !isfinite(v) ? 0 : (int8_t)lrint(flip[b * BITS + i] ? -v : v);
        }
        first[b] = (int)b, slot[b] = -1;
        double best = -INFINITY, choice;
        for (size_t c = 0; c < b; ++c)
            if (first[c] == (int)c && !valid[b] && !valid[c] &&
                combine_alike(mine, own + c * BITS, COMBINE_ADD, &choice) && choice > best)
                best = choice, first[b] = (int)c;
        for (size_t i = 0; i < BITS; ++i)
            sum[(size_t)first[b] * BITS + i] += mine[i];
        added += first[b] != (int)b;
        best = -INFINITY;
        for (int s = 0; s < CYRINX_COMBINE_SLOTS && first[b] == (int)b && !valid[b]; ++s) {
            if (!combine_live(store, s, at, cfg->sr) ||
                !combine_alike(mine, store->slot[s].soft, COMBINE_ADD, &choice))
                continue;
            if (combine_again(&store->slot[s], at))
                slot[b] = slot[b] < 0 ? -2 : slot[b];
            else if (choice > best)
                best = choice, slot[b] = s;
        }
        if (slot[b] < 0)
            continue;
        for (size_t i = 0; i < BITS; ++i)
            sum[b * BITS + i] += store->slot[slot[b]].soft[i];
        ++added;
    }
    if (added > 0) {
        memcpy(full, soft, coded * sizeof(double));
        for (size_t b = 0; b < blocks; ++b)
            for (size_t i = COMBINE_FIRST; i < BITS && !valid[b]; ++i) {
                const double v = sum[(size_t)first[b] * BITS + i] / COMBINE_SCALE;
                full[b * BITS + i] = flip[b * BITS + i] ? -v : v;
            }
        if (cyrinx_internal_bulk_decode_coded(cfg, payload_scrambler, full, bytes, good) < 0)
            goto done;
        for (size_t b = 0; b < blocks; ++b)
            if (good[b] && !valid[b]) {
                memcpy(payload + b * CYRINX_BULK_CRC_BLOCK, bytes + b * CYRINX_BULK_CRC_BLOCK,
                       CYRINX_BULK_CRC_BLOCK);
                valid[b] = CYRINX_COMBINE_ADDED, ++blocks_ok;
            }
    }
    /* What has arrived is no longer needed, also not at the place of another copy. */
    for (size_t b = 0; b < blocks; ++b)
        if (valid[b])
            good[first[b]] = 1;
        else if (first[b] == (int)b)
            good[b] = 0;
    ++store->clock;
    for (size_t b = 0; b < blocks; ++b) {
        if (first[b] != (int)b || good[b] || slot[b] == -2)
            continue;
        cyrinx_combine_slot *to = slot[b] < 0 ? &store->slot[0] : &store->slot[slot[b]];
        for (int s = 0; s < CYRINX_COMBINE_SLOTS && slot[b] < 0; ++s)
            if (store->slot[s].used < to->used)
                to = &store->slot[s];
        const int afresh = slot[b] < 0 || to->sounds >= COMBINE_SOUNDS;
        for (size_t i = 0; i < BITS; ++i)
            to->soft[i] = combine_clip(sum[b * BITS + i] - (afresh && slot[b] >= 0 ? to->soft[i] : 0));
        to->sounds = afresh ? 1 : to->sounds + 1;
        to->used = store->clock, to->end = end;
    }
    for (size_t b = 0; b < blocks; ++b)
        if (valid[b])
            combine_forget(store, payload + b * CYRINX_BULK_CRC_BLOCK);
    result = blocks_ok;
done:
    free(bits);
    free(flip);
    free(bytes);
    free(good);
    free(own);
    free(sum);
    free(first);
    free(slot);
    free(full);
    return result;
}
