#include "cyrinx_bulk_choice.h"

#include <math.h>

/* In 400 simulated rooms any switch between 14 and 16 dB sent 5 to 33 KB about equally fast. Two still
 * phones in a garage lost nothing on the dense signal at 16 dB with one microphone, nor at 12 dB on each
 * of two, which together read about 15. */
#define DENSE_FROM_DB 15.0
/* A dense frame beats a robust one with only a quarter of its blocks, but the rest then takes another
 * turn: in the same rooms stepping down below half was faster than below a third or a quarter. The step
 * down is large, because a failed frame costs more than a slow one; the way back is slow. */
#define STEP_DOWN_DB 4.0
#define STEP_UP_DB 0.5
#define MOST_CORRECTION_DB 12.0

void cyrinx_bulk_choice_heard(cyrinx_bulk_choice_t *choice, double effective_snr_db) {
    if (isfinite(effective_snr_db)) {
        choice->path_db = effective_snr_db;
        choice->measured = true;
    }
}

uint32_t cyrinx_bulk_choice_profile(const cyrinx_bulk_choice_t *choice) {
    return choice->measured && choice->path_db + choice->correction_db >= DENSE_FROM_DB
               ? CYRINX_BULK_CHOICE_DENSE
               : CYRINX_BULK_CHOICE_ROBUST;
}

void cyrinx_bulk_choice_received(cyrinx_bulk_choice_t *choice, uint32_t profile_id, uint32_t ok,
                                 uint32_t total) {
    if (total == 0 || ok > total) {
        return;
    }
    double step = 0.0;
    if (profile_id == CYRINX_BULK_CHOICE_DENSE) {
        step = ok == total ? STEP_UP_DB : 2u * (uint64_t)ok < total ? -STEP_DOWN_DB : 0.0;
    } else if (profile_id == CYRINX_BULK_CHOICE_ROBUST && ok == total) {
        step = STEP_UP_DB; /* so that a bad moment does not rule the dense signal out for good */
    }
    choice->correction_db = fmin(fmax(choice->correction_db + step, -MOST_CORRECTION_DB), MOST_CORRECTION_DB);
}
