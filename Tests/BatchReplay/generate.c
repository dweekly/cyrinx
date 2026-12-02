// Make one generated replay of a registered profile: a seeded payload encoded by the C batch
// encoder, then passed through a fixed synthetic channel. Nothing here is acoustic; see
// scripts/generate-conformance-replays.py, which builds and runs this.
//
// generate ID CAPTURE PAYLOAD
//
// writes the capture as 16-bit little-endian PCM and the transmitted payload as raw bytes.
#include "cyrinx/cyrinx_batch.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

// xorshift64*: a fixed sequence on every platform, so the payload and noise depend on the ID alone.
static uint64_t next(uint64_t *state) {
    *state ^= *state >> 12;
    *state ^= *state << 25;
    *state ^= *state >> 27;
    return *state * 0x2545F4914F6CDD1DULL;
}

// Uniform in [-0.5, 0.5), from the top 53 bits.
static double uniform(uint64_t *state) { return (double)(next(state) >> 11) / 9007199254740992.0 - 0.5; }

// The channel. Two echoes inside the shortest registered cyclic prefix (96 samples), a gain, and
// noise 35 dB below the scaled frame's power, then rounding to 16 bits as a recorder would.
enum { LEAD = 1000, TRAIL = 600, ECHO_1 = 11, ECHO_2 = 29 };
static const double GAIN = 0.7, ECHO_1_GAIN = 0.25, ECHO_2_GAIN = -0.1, NOISE_DB = -35.0;

int main(int argc, char **argv) {
    if (argc != 4)
        return 1;
    char *end = NULL;
    unsigned long id = strtoul(argv[1], &end, 10);
    cyrinx_profile_v2_t profile = {.struct_size = CYRINX_PROFILE_V2_SIZE,
                                   .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
    if (*end || cyrinx_profile_v2_get_by_id_all((uint32_t)id, &profile) != CYRINX_STATUS_OK)
        return 1;
    cyrinx_batch_result_t result = {.struct_size = sizeof(result),
                                    .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    uint8_t byte = 0;
    float sample = 0;
    if (cyrinx_batch_encode_v2(&profile, &byte, 0, &sample, 0, &result) != CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        return 1;
    size_t bytes = (size_t)result.payload_bytes_required, frame = (size_t)result.logical_frame_samples;
    uint64_t state = 0x9E3779B97F4A7C15ULL ^ (uint64_t)id;
    uint8_t *payload = malloc(bytes);
    float *wave = malloc(frame * sizeof(float));
    size_t total = LEAD + frame + TRAIL;
    double *channel = calloc(total, sizeof(double));
    int16_t *pcm = malloc(total * sizeof(int16_t));
    if (!payload || !wave || !channel || !pcm)
        return 1;
    for (size_t i = 0; i < bytes; i++)
        payload[i] = (uint8_t)(next(&state) >> 56);
    if (cyrinx_batch_encode_v2(&profile, payload, bytes, wave, frame, &result) != CYRINX_STATUS_OK)
        return 1;
    double power = 0;
    for (size_t n = 0; n < frame; n++) {
        double value = wave[n] + (n >= ECHO_1 ? ECHO_1_GAIN * wave[n - ECHO_1] : 0) +
                       (n >= ECHO_2 ? ECHO_2_GAIN * wave[n - ECHO_2] : 0);
        channel[LEAD + n] = GAIN * value;
        power += channel[LEAD + n] * channel[LEAD + n];
    }
    // A sum of four uniforms has variance 4/12; scale it to the wanted noise power.
    double sigma = sqrt(power / (double)frame * pow(10.0, NOISE_DB / 10.0)) / sqrt(4.0 / 12.0);
    for (size_t n = 0; n < total; n++) {
        double noise = uniform(&state) + uniform(&state) + uniform(&state) + uniform(&state);
        double value = channel[n] + sigma * noise;
        value = value > 1.0 ? 1.0 : value < -1.0 ? -1.0 : value;
        long level = lround(value * 32767.0);
        pcm[n] = (int16_t)level;
    }
    FILE *capture = fopen(argv[2], "wb"), *transmitted = fopen(argv[3], "wb");
    if (!capture || !transmitted)
        return 1;
    // Little-endian on every host this runs on; the runner refuses any other.
    bool ok = fwrite(pcm, sizeof(int16_t), total, capture) == total &&
              fwrite(payload, 1, bytes, transmitted) == bytes;
    ok = fclose(capture) == 0 && ok;
    ok = fclose(transmitted) == 0 && ok;
    free(pcm);
    free(channel);
    free(wave);
    free(payload);
    return ok ? 0 : 1;
}
