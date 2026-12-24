#include "cyrinx_bulk_choice.h"

#include <math.h>

/* In 400 simulated rooms any switch between 14 and 16 dB sent 5 to 33 KB about equally fast. Two still
 * phones in a garage lost nothing on the dense signal at 16 dB with one microphone, nor at 12 dB on each
 * of two, which together read about 15. */
#define DENSE_FROM_DB 15.0
/* Once dense, it stays so down to here: a measurement that hovers around the threshold is no news. A frame
 * that mostly fails is, and then the threshold is the one above again. */
#define DENSE_DOWN_TO_DB 14.0
/* A measurement above this counts as this: beyond it the dense signal has all it needs. */
#define MOST_PATH_DB 20.0
/* A dense frame beats a sturdy one with only a quarter of its blocks, but the rest then takes another
 * turn: in the same rooms stepping down below half was faster than below a third or a quarter. The step
 * down is large, because a failed frame costs more than a slow one; the way back is slow. */
#define STEP_DOWN_DB 4.0
#define STEP_UP_DB 0.5
#define MOST_CORRECTION_DB 12.0
/* So many dense frames in a row that mostly fail lead back to the sturdy signal, whatever was measured and
 * whatever arrived before them. */
#define FAILURES_THAT_SETTLE_IT 2u

#define STURDY_LONG 14u
#define STURDY_SHORT 17u
#define DENSE_LONG 16u
#define DENSE_SHORT 18u
#define STURDY_SHORT_BLOCKS 3u
#define DENSE_SHORT_BLOCKS 12u
/* Two short frames (1.4 or 1.7 s each) and the silence between them take less time than one long one (4.2 or
 * 4.5 s); three do not. */
#define SHORTS_WORTH_A_LONG 2u

static double path_db(const cyrinx_bulk_choice_t *choice) {
    return fmin(choice->path_db, MOST_PATH_DB);
}

static void decide(cyrinx_bulk_choice_t *choice) {
    const double from = choice->dense ? DENSE_DOWN_TO_DB : DENSE_FROM_DB;
    choice->dense = choice->measured && path_db(choice) + choice->correction_db >= from;
}

void cyrinx_bulk_choice_heard(cyrinx_bulk_choice_t *choice, double effective_snr_db) {
    if (isfinite(effective_snr_db)) {
        choice->path_db = effective_snr_db;
        choice->measured = true;
        decide(choice);
    }
}

bool cyrinx_bulk_choice_dense(const cyrinx_bulk_choice_t *choice) {
    return choice->dense;
}

void cyrinx_bulk_choice_received(cyrinx_bulk_choice_t *choice, uint32_t profile_id, uint32_t ok,
                                 uint32_t total) {
    if (total == 0 || ok > total) {
        return;
    }
    double step = 0.0;
    if (profile_id == DENSE_LONG || profile_id == DENSE_SHORT) {
        const bool failed = 2u * (uint64_t)ok < total;
        step = ok == total ? STEP_UP_DB : failed ? -STEP_DOWN_DB : 0.0;
        choice->failures = failed ? choice->failures + 1u : 0u;
        choice->dense = choice->dense && !failed;
    } else if ((profile_id == STURDY_LONG || profile_id == STURDY_SHORT) && ok == total) {
        step = STEP_UP_DB; /* so that a bad moment does not rule the dense signal out for good */
    }
    choice->correction_db = fmin(fmax(choice->correction_db + step, -MOST_CORRECTION_DB), MOST_CORRECTION_DB);
    if (choice->failures >= FAILURES_THAT_SETTLE_IT) {
        choice->failures = 0;
        choice->correction_db = fmin(choice->correction_db, DENSE_FROM_DB - STEP_DOWN_DB - path_db(choice));
    }
    decide(choice);
}

uint32_t cyrinx_bulk_choice_profile(bool dense, uint32_t blocks, uint32_t frames) {
    const uint32_t in_short = dense ? DENSE_SHORT_BLOCKS : STURDY_SHORT_BLOCKS;
    const uint32_t shorts = frames < SHORTS_WORTH_A_LONG ? frames : SHORTS_WORTH_A_LONG;
    if (blocks <= shorts * in_short) {
        return dense ? DENSE_SHORT : STURDY_SHORT;
    }
    return dense ? DENSE_LONG : STURDY_LONG;
}
