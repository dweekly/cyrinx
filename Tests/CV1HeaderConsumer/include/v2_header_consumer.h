/* Test support: what a consumer built against the profile header from before
 * receivers were named sees when it runs against the present library. See
 * consumer_v2.c. */
#ifndef CYRINX_V2_HEADER_CONSUMER_H
#define CYRINX_V2_HEADER_CONSUMER_H

#include <stddef.h>
#include <stdint.h>

/* cyrinx_profile_v2_get_count() as the old header declares it. */
size_t cyrinx_v2_header_consumer_count(void);

/* Look up and validate the v2-view profile at `index` through the old
 * declarations. Returns the library's status; on success writes the ID, the
 * field the old header calls reserved0, and the 32-byte identity digest. */
int32_t cyrinx_v2_header_consumer_profile_at(size_t index, uint32_t *out_id, uint32_t *out_reserved0,
                                             uint8_t *out_identity32);

/* Status of a v2 lookup by ID through the old declarations. */
int32_t cyrinx_v2_header_consumer_lookup(uint32_t id);

#endif /* CYRINX_V2_HEADER_CONSUMER_H */
