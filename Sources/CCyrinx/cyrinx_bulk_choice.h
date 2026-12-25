/* Which bulk signal to use, among desk profiles 14, 16, 17 and 18. Experimental; nothing calls it yet.
 *
 * There are two decisions, made by different devices. The one that will receive decides between a sturdy
 * signal (QPSK, 14 and 17) and a dense one (16-QAM, 16 and 18), because only it hears that direction. It
 * starts from the effective_snr_db of the last control burst it heard, and corrects itself from what then
 * arrives: where rooms and devices differ from the simulated ones the thresholds came from, the
 * correction takes over. Two dense frames in a row that mostly fail always lead back to the sturdy signal,
 * whatever sturdy ones came between, and whole frames after that earn the dense one another try, unless the
 * path measures below 3 dB. A measurement that swings by more than a decibel around 15 dB can still switch
 * the wish each time. The one
 * that sends then picks the length, from what it has left to send. Plain arithmetic on a caller-owned struct;
 * not thread-safe. */
#ifndef CYRINX_BULK_CHOICE_H
#define CYRINX_BULK_CHOICE_H

#include <stdbool.h>
#include <stdint.h>

typedef struct cyrinx_bulk_choice {
    double path_db;       /* the last measurement */
    double correction_db; /* learned from the frames that arrived */
    uint32_t failures;    /* dense frames in a row that mostly failed */
    bool measured;
    bool dense;         /* the present wish */
} cyrinx_bulk_choice_t; /* zero-initialize for each peer */

/* A control burst from the peer was read; NaN and infinities are ignored. */
void cyrinx_bulk_choice_heard(cyrinx_bulk_choice_t *choice, double effective_snr_db);

/* Whether to ask the peer for the dense signal. Without a measurement, no. The answer changes only in the
 * two calls above and below. */
bool cyrinx_bulk_choice_dense(const cyrinx_bulk_choice_t *choice);

/* A bulk frame from the peer ended: `ok` of its `total` blocks passed their check. Other profiles than
 * the four are ignored. */
void cyrinx_bulk_choice_received(cyrinx_bulk_choice_t *choice, uint32_t profile_id, uint32_t ok,
                                 uint32_t total);

/* Sender. The profile for the next frame when the peer asked for `dense` or not, `blocks` blocks are left
 * to send and this turn has room for `frames` more frames, this one included. */
uint32_t cyrinx_bulk_choice_profile(bool dense, uint32_t blocks, uint32_t frames);

#endif
