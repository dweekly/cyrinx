/* Which bulk signal to ask the other device for: robust QPSK (desk profile 14, 11 blocks a frame) or
 * 16-QAM (desk profile 16, 47 blocks in about the same time). Experimental; nothing calls it yet.
 *
 * The device that will receive decides, because only it hears that direction. It starts from the
 * effective_snr_db of the last control burst it heard, and corrects itself from what then arrives:
 * where rooms and devices differ from the simulated ones the thresholds came from, the correction
 * takes over. Plain arithmetic on a caller-owned struct; not thread-safe. */
#ifndef CYRINX_BULK_CHOICE_H
#define CYRINX_BULK_CHOICE_H

#include <stdbool.h>
#include <stdint.h>

#define CYRINX_BULK_CHOICE_ROBUST 14u
#define CYRINX_BULK_CHOICE_DENSE 16u

typedef struct cyrinx_bulk_choice {
    double path_db;       /* the last measurement */
    double correction_db; /* learned from frames of the dense profile */
    bool measured;
} cyrinx_bulk_choice_t; /* zero-initialize for each peer */

/* A control burst from the peer was read; NaN and infinities are ignored. */
void cyrinx_bulk_choice_heard(cyrinx_bulk_choice_t *choice, double effective_snr_db);

/* The profile to ask for. Without a measurement, the robust one. */
uint32_t cyrinx_bulk_choice_profile(const cyrinx_bulk_choice_t *choice);

/* A bulk frame from the peer ended: `ok` of its `total` blocks passed their check. */
void cyrinx_bulk_choice_received(cyrinx_bulk_choice_t *choice, uint32_t profile_id, uint32_t ok,
                                 uint32_t total);

#endif
