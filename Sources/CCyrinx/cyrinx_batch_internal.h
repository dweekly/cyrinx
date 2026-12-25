/* What the streaming receiver uses of cyrinx_batch.c beside its public functions. Not installed. */
#ifndef CYRINX_BATCH_INTERNAL_H
#define CYRINX_BATCH_INTERNAL_H

#include "cyrinx/cyrinx_batch.h"
#include "cyrinx/cyrinx_profiles.h"

/* The `work` of cyrinx_internal_bulk_demodulate_echo_following during a live link, whose audio waits
 * meanwhile: 55 estimates of a frame of profile 14, for both microphones together. */
#define CYRINX_ECHO_LIVE_WORK (55.0 * 12 * 8192)

/* cyrinx_batch_decode_v2 with that receiver instead of the profile's own, within CYRINX_ECHO_LIVE_WORK. The
 * result names the profile as given. */
cyrinx_abi_status_t cyrinx_internal_batch_decode_following(const cyrinx_profile_v2_t *profile,
                                                           const cyrinx_batch_input_t *input,
                                                           uint8_t *out_payload, size_t out_payload_cap,
                                                           uint8_t *block_validity, size_t block_validity_cap,
                                                           cyrinx_batch_result_t *out_result);

#endif /* CYRINX_BATCH_INTERNAL_H */
