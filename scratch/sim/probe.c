/* Entry points for scratch/sim/core.py. Compiled with the C core from this checkout, whose
 * synchronizer core.py instruments at build time (see core.INSTRUMENT). Not thread safe: the
 * instrumentation is process-global, so parallel studies use processes. */
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_batch.h"
#include "cyrinx/cyrinx_stream_rx.h"

double sim_fraction = 0.35;
int sim_force = -1;
int sim_log[SIM_LOG_ROWS][4];
int sim_log_count = 0;
int sim_reason = 0; /* the last batch decode's selection_reason */

/* One synchronizer decision: stage (0 chirp, 1 training symbol, 2 streaming window), the strongest
 * lag, the lag chosen, and 1 when the choice was forced. */
void sim_record(int stage, int strongest, int chosen, int forced) {
    if (sim_log_count < SIM_LOG_ROWS) {
        int *row = sim_log[sim_log_count++];
        row[0] = stage, row[1] = strongest, row[2] = chosen, row[3] = forced;
    }
}

/* The high half of `id`, when not 0, is a number of data symbols to cut the profile to.
 * `receiver` below 0 keeps the profile's own; otherwise the profile is restamped with it. */
static int sim_profile(uint32_t id, int receiver, cyrinx_profile_v2_t *p) {
    memset(p, 0, sizeof *p);
    p->struct_size = CYRINX_PROFILE_V2_SIZE;
    p->abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    int status = cyrinx_profile_v2_get_by_id_all(id & 0xffff, p);
    uint32_t symbols = id >> 16;
    if (status != CYRINX_STATUS_OK || (receiver < 0 && symbols == 0))
        return status;
    if (receiver >= 0)
        p->receiver = (uint32_t)receiver;
    if (symbols != 0) { /* as Tests/CyrinxTests/StreamRXSupport.swift does; the library checks the block count */
        p->symbol_count = symbols;
        p->classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE;
    }
    uint8_t digest[32];
    status = cyrinx_profile_v2_compute_identity(p, digest);
    memcpy(p->identity_sha256, digest, sizeof digest);
    if (status != CYRINX_STATUS_OK || symbols == 0)
        return status;
    for (p->block_count = 1; p->block_count <= 256; ++p->block_count)
        if ((status = cyrinx_profile_v2_validate(p)) == CYRINX_STATUS_OK)
            break;
    return status;
}

static void sim_result(cyrinx_batch_result_t *r) {
    memset(r, 0, sizeof *r);
    r->struct_size = CYRINX_BATCH_RESULT_V1_SIZE;
    r->abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
}

int sim_sizes(uint32_t id, int *out) {
    cyrinx_profile_v2_t p;
    cyrinx_batch_result_t r;
    uint8_t byte = 0;
    float sample = 0;
    int status = sim_profile(id, -1, &p);
    if (status != CYRINX_STATUS_OK)
        return status;
    sim_result(&r);
    status = cyrinx_batch_encode_v2(&p, &byte, 0, &sample, 0, &r);
    if (status != CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        return status == CYRINX_STATUS_OK ? -1 : status;
    out[0] = (int)r.logical_frame_samples;
    out[1] = (int)r.payload_bytes_required;
    out[2] = (int)r.blocks_total;
    out[3] = (int)p.cyclic_prefix;
    out[4] = (int)p.receiver;
    return 0;
}

int sim_encode(uint32_t id, const uint8_t *payload, size_t n, float *out, size_t cap) {
    cyrinx_profile_v2_t p;
    cyrinx_batch_result_t r;
    int status = sim_profile(id, -1, &p);
    sim_result(&r);
    return status != CYRINX_STATUS_OK ? status : cyrinx_batch_encode_v2(&p, payload, n, out, cap, &r);
}

int sim_batch(uint32_t id, int receiver, double fraction, int force, const float *x, int channels, size_t n,
              uint8_t *payload, size_t payload_cap, uint8_t *mask, size_t mask_cap, double *evm) {
    cyrinx_profile_v2_t p;
    cyrinx_batch_result_t r;
    cyrinx_batch_input_t in;
    int status = sim_profile(id, receiver, &p);
    if (status != CYRINX_STATUS_OK)
        return status;
    sim_result(&r);
    memset(&in, 0, sizeof in);
    in.struct_size = CYRINX_BATCH_INPUT_V1_SIZE;
    in.abi_version = CYRINX_BATCH_INPUT_ABI_VERSION;
    in.channel_count = (uint32_t)channels;
    for (int c = 0; c < channels; ++c) { /* x holds one microphone after the other */
        in.channels[c].samples = x + (size_t)c * n;
        in.channels[c].sample_count = n;
        in.channels[c].stride = 1;
        in.channels[c].role = c == 0 ? CYRINX_BATCH_ROLE_PRIMARY : CYRINX_BATCH_ROLE_SECONDARY;
    }
    sim_fraction = fraction, sim_force = force, sim_log_count = 0;
    status = cyrinx_batch_decode_v2(&p, &in, payload, payload_cap, mask, mask_cap, &r);
    sim_force = -1;
    *evm = r.evm_rms;
    sim_reason = (int)r.selection_reason;
    return status;
}

/* Push the whole capture in audio-sized chunks. The payload and mask are those of the delivered
 * frame with the most CRC-valid blocks: a receiver may first deliver an empty frame for a faint
 * early arrival and then the real one. sim_stream_blocks holds the valid blocks of each frame, in
 * order. Returns the number of frames delivered, or a negative status. */
int sim_stream_blocks[64];

int sim_stream(uint32_t id, double fraction, const float *x, size_t n, uint8_t *payload, size_t payload_cap,
               uint8_t *mask, size_t mask_cap, double *evm, long long *start) {
    cyrinx_profile_v2_t p;
    cyrinx_stream_rx_config_t config;
    cyrinx_stream_rx_t *rx = NULL;
    int status = sim_profile(id, -1, &p), frames = 0;
    memset(&config, 0, sizeof config);
    config.struct_size = CYRINX_STREAM_RX_CONFIG_V1_SIZE;
    config.abi_version = CYRINX_STREAM_RX_CONFIG_ABI_VERSION;
    config.channel_count = 1;
    sim_fraction = fraction, sim_force = -1, sim_log_count = 0;
    if (status != CYRINX_STATUS_OK || cyrinx_stream_rx_create(&p, &config, NULL, &rx) != CYRINX_STATUS_OK)
        return -1000;
    uint8_t *spare = malloc(payload_cap + mask_cap);
    int best = -1;
    for (size_t at = 0; spare != NULL && at < n; at += 960) {
        size_t count = n - at < 960 ? n - at : 960;
        if (cyrinx_stream_rx_push(rx, x + at, count) != CYRINX_STATUS_OK ||
            cyrinx_stream_rx_process(rx) != CYRINX_STATUS_OK) {
            frames = -1001;
            break;
        }
        for (;;) {
            cyrinx_stream_rx_event_t event;
            memset(&event, 0, sizeof event);
            event.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE;
            event.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION;
            status = cyrinx_stream_rx_drain(rx, &event, spare, payload_cap, spare + payload_cap, mask_cap);
            if (status != CYRINX_STATUS_OK || event.kind != CYRINX_STREAM_RX_EVENT_FRAME)
                break;
            if (frames < 64)
                sim_stream_blocks[frames] = (int)event.blocks_ok;
            ++frames;
            if ((int)event.blocks_ok > best) {
                best = (int)event.blocks_ok;
                memcpy(payload, spare, payload_cap);
                memcpy(mask, spare + payload_cap, mask_cap);
                *evm = event.evm_rms;
                *start = (long long)event.frame_start_sample;
            }
        }
    }
    free(spare);
    cyrinx_stream_rx_destroy(rx);
    return frames;
}
