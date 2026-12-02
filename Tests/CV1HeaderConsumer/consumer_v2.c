/* A consumer compiled against the profile header as it was before receivers were
 * named, linked against the present library.
 *
 * snapshot-v2/cyrinx holds cyrinx_profiles.h and cyrinx_base.h exactly as they
 * were at commit c98671b, the last one before the desk profiles, when the v2
 * structure's last field was `reserved0` and had to be zero. This file includes
 * only those. It shows that code built then still enumerates the ten profiles
 * of the v2 view, with the same contents, and does not find a desk profile.
 */
#include "v2_header_consumer.h"

#include "snapshot-v2/cyrinx/cyrinx_profiles.h"

#include <string.h>

size_t cyrinx_v2_header_consumer_count(void) {
    return cyrinx_profile_v2_get_count();
}

int32_t cyrinx_v2_header_consumer_profile_at(size_t index, uint32_t *out_id, uint32_t *out_reserved0,
                                             uint8_t *out_identity32) {
    cyrinx_profile_v2_t profile;
    memset(&profile, 0, sizeof(profile));
    profile.struct_size = CYRINX_PROFILE_V2_SIZE;
    profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    cyrinx_abi_status_t status = cyrinx_profile_v2_get_by_index(index, &profile);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    status = cyrinx_profile_v2_validate(&profile);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    *out_id = profile.id;
    *out_reserved0 = profile.reserved0;
    memcpy(out_identity32, profile.identity_sha256, 32);
    return CYRINX_STATUS_OK;
}

int32_t cyrinx_v2_header_consumer_lookup(uint32_t id) {
    cyrinx_profile_v2_t profile;
    memset(&profile, 0, sizeof(profile));
    profile.struct_size = CYRINX_PROFILE_V2_SIZE;
    profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    return cyrinx_profile_v2_get_by_id(id, &profile);
}
