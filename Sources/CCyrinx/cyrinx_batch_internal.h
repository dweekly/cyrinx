/* What the streaming receiver uses of cyrinx_batch.c beside its public functions. Not installed. */
#ifndef CYRINX_BATCH_INTERNAL_H
#define CYRINX_BATCH_INTERNAL_H

#include "cyrinx/cyrinx_batch.h"
#include "cyrinx/cyrinx_profiles.h"
#include "cyrinx_bulk_internal.h"

/* The `work` of cyrinx_internal_bulk_follow_echoes during a live link, whose audio waits meanwhile: 55
 * estimates of a frame of profile 14, for both microphones together. On a Moto G each takes 0.03 s. */
#define CYRINX_ECHO_LIVE_WORK (55.0 * 12 * 8192)

/* cyrinx_batch_decode_v2, and then cyrinx_internal_bulk_combine with this store for a sound that starts at
 * sample `at`. Without a store it is the former alone. */
cyrinx_abi_status_t cyrinx_internal_batch_decode_combining(const cyrinx_profile_v2_t *profile,
                                                           cyrinx_combine_store *store, uint64_t at,
                                                           const cyrinx_batch_input_t *input,
                                                           uint8_t *out_payload, size_t out_payload_cap,
                                                           uint8_t *block_validity, size_t block_validity_cap,
                                                           cyrinx_batch_result_t *out_result);

/* Go on from a cyrinx_batch_decode_v2 of the same input that returned OK, with the echo-following receiver
 * and within that work. The other arguments hold what it gave. Blocks that become valid are added to
 * `payload`, `block_validity` and result->blocks_ok; the rest of the result stays. */
cyrinx_abi_status_t cyrinx_internal_batch_follow_echoes(const cyrinx_profile_v2_t *profile,
                                                        const cyrinx_batch_input_t *input, uint8_t *payload,
                                                        size_t payload_cap, uint8_t *block_validity,
                                                        size_t block_validity_cap,
                                                        cyrinx_batch_result_t *result);

#endif /* CYRINX_BATCH_INTERNAL_H */
