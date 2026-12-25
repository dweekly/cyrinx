/* Fault injection for the streaming receiver, through the library's internal
 * header, which is read by relative path because it is not installed. Only a
 * test in this repository can reach it. */
#include "stream_rx_diagnostics.h"

#include <stdlib.h>

#include "../../Sources/CCyrinx/cyrinx_batch_internal.h"
#include "../../Sources/CCyrinx/cyrinx_bulk_choice.h"
#include "../../Sources/CCyrinx/cyrinx_bulk_internal.h"
#include "../../Sources/CCyrinx/cyrinx_profiles_internal.h"
#include "../../Sources/CCyrinx/cyrinx_stream_rx_internal.h"

_Static_assert(CYRINX_TEST_STREAM_RX_FAULT_ALLOCATE == CYRINX_STREAM_RX_FAULT_ALLOCATE_IN_PUSH, "fault flag");
_Static_assert(CYRINX_TEST_STREAM_RX_FAULT_CORRELATE == CYRINX_STREAM_RX_FAULT_CORRELATE_IN_PUSH,
               "fault flag");
_Static_assert(CYRINX_TEST_STREAM_RX_FAULT_FFT == CYRINX_STREAM_RX_FAULT_FFT_IN_PUSH, "fault flag");

void cyrinx_test_stream_rx_set_faults(cyrinx_stream_rx_t *rx, uint32_t flags) {
    cyrinx_internal_stream_rx_set_faults(rx, flags);
}

cyrinx_abi_status_t cyrinx_test_stream_rx_create_shapes(const cyrinx_profile_v2_t *profiles, uint32_t count,
                                                        uint32_t follow,
                                                        const cyrinx_stream_rx_config_t *config,
                                                        cyrinx_stream_rx_t **out_rx) {
    const cyrinx_profile_v2_t *each[CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES + 1] = {0};
    for (uint32_t i = 0; i < count && i <= CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES; ++i) {
        each[i] = &profiles[i];
    }
    return cyrinx_internal_stream_rx_create_shapes(each, count, follow, config, NULL, out_rx);
}

void cyrinx_test_bulk_choice(const double *heard_db, const double *share_ok, uint32_t count, bool *dense) {
    cyrinx_bulk_choice_t choice = {0};
    for (uint32_t i = 0; i < count; i++) {
        cyrinx_bulk_choice_heard(&choice, heard_db[i]);
        dense[i] = cyrinx_bulk_choice_dense(&choice);
        const uint32_t total = dense[i] ? 47u : 11u;
        const double share = dense[i] ? share_ok[i] : 1.0;
        cyrinx_bulk_choice_received(&choice, dense[i] ? 16u : 14u, (uint32_t)(share * total), total);
    }
}

uint32_t cyrinx_test_bulk_choice_profile(bool dense, uint32_t blocks, uint32_t frames) {
    return cyrinx_bulk_choice_profile(dense, blocks, frames);
}

int cyrinx_test_echo_solves(const cyrinx_profile_v2_t *profile, const float *samples, size_t count,
                            bool live) {
    cyrinx_profile_t view;
    cyrinx_bulk_config config;
    cyrinx_bulk_geometry geometry;
    cyrinx_internal_profile_v1_view(profile, &view);
    if (cyrinx_internal_profile_to_bulk_config(&view, &config) != CYRINX_STATUS_OK ||
        cyrinx_bulk_compute_geometry(&config, &geometry) != 0) {
        return 0;
    }
    uint8_t *payload = calloc((size_t)geometry.n_blocks, CYRINX_BULK_CRC_BLOCK);
    uint8_t *valid = calloc((size_t)geometry.n_blocks, 1);
    cyrinx_echo_report report = {0};
    if (payload != NULL && valid != NULL) {
        cyrinx_internal_bulk_follow_echoes(&config, profile->payload_scrambler, samples, count, NULL, 0,
                                           payload, valid, 0, live ? CYRINX_ECHO_LIVE_WORK : 0.0, &report);
    }
    free(payload);
    free(valid);
    return report.solves;
}

void *cyrinx_test_stream_rx_add_copies(cyrinx_stream_rx_t *rx) {
    cyrinx_combine_store *store = malloc(sizeof *store);
    cyrinx_internal_stream_rx_set_store(rx, store);
    return store;
}

static bool count_cut(void *context, uint64_t start, bool located, uint64_t *out_resume) {
    (void)start;
    (void)located;
    (void)out_resume;
    *(uint32_t *)context += 1;
    return false;
}

void cyrinx_test_stream_rx_count_cuts(cyrinx_stream_rx_t *rx, uint32_t *cuts) {
    cyrinx_internal_stream_rx_on_cut(rx, count_cut, cuts);
}
