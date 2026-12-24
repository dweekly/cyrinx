/* Fault injection for the streaming receiver, through the library's internal
 * header, which is read by relative path because it is not installed. Only a
 * test in this repository can reach it. */
#include "stream_rx_diagnostics.h"

#include "../../Sources/CCyrinx/cyrinx_bulk_choice.h"
#include "../../Sources/CCyrinx/cyrinx_stream_rx_internal.h"

_Static_assert(CYRINX_TEST_STREAM_RX_FAULT_ALLOCATE == CYRINX_STREAM_RX_FAULT_ALLOCATE_IN_PUSH, "fault flag");
_Static_assert(CYRINX_TEST_STREAM_RX_FAULT_CORRELATE == CYRINX_STREAM_RX_FAULT_CORRELATE_IN_PUSH, "fault flag");
_Static_assert(CYRINX_TEST_STREAM_RX_FAULT_FFT == CYRINX_STREAM_RX_FAULT_FFT_IN_PUSH, "fault flag");

void cyrinx_test_stream_rx_set_faults(cyrinx_stream_rx_t *rx, uint32_t flags) {
    cyrinx_internal_stream_rx_set_faults(rx, flags);
}

cyrinx_abi_status_t cyrinx_test_stream_rx_create_shapes(const cyrinx_profile_v2_t *profiles, uint32_t count,
                                                        const cyrinx_stream_rx_config_t *config,
                                                        cyrinx_stream_rx_t **out_rx) {
    const cyrinx_profile_v2_t *each[CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES + 1] = {0};
    for (uint32_t i = 0; i < count && i <= CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES; ++i) {
        each[i] = &profiles[i];
    }
    return cyrinx_internal_stream_rx_create_shapes(each, count, config, NULL, out_rx);
}

void cyrinx_test_bulk_choice(const double *heard_db, const double *share_ok, uint32_t count,
                             uint32_t *profiles) {
    cyrinx_bulk_choice_t choice = {0};
    for (uint32_t i = 0; i < count; i++) {
        cyrinx_bulk_choice_heard(&choice, heard_db[i]);
        profiles[i] = cyrinx_bulk_choice_profile(&choice);
        const uint32_t total = profiles[i] == CYRINX_BULK_CHOICE_DENSE ? 23u : 11u;
        const double share = profiles[i] == CYRINX_BULK_CHOICE_DENSE ? share_ok[i] : 1.0;
        cyrinx_bulk_choice_received(&choice, profiles[i], (uint32_t)(share * total), total);
    }
}
