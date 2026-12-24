/* What listening costs: CPU time and memory of one live link (cyrinx_link.h) that hears frames of
 * one format, listening for one format or for two. No audio device: the frames are encoded here and
 * passed through a simulated room. Method and results: docs/LIVE_LINK.md, "What it costs".
 *
 *   link_rx_cost <frame profile> <rx profile> <second rx profile or 0> <channels> <frames> <echoes 0|1>
 *
 * The link is fed 10 ms at a time and serviced after each push, as the apps do. CPU time is this
 * thread's (CLOCK_THREAD_CPUTIME_ID) inside cyrinx_link_service only; real time is the length of the
 * audio. Prints one JSON object per frame heard, then one for the run.
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

#include "cyrinx/cyrinx_batch.h"
#include "cyrinx/cyrinx_link.h"
#include "cyrinx/cyrinx_profiles.h"

#define CHUNK 480u

static size_t allocated;

static void *count_allocate(void *context, size_t size) {
    (void)context;
    allocated += size;
    return malloc(size);
}

static void count_release(void *context, void *pointer) {
    (void)context;
    free(pointer);
}

static double cpu_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
    return (double)t.tv_sec * 1e3 + (double)t.tv_nsec / 1e6;
}

static uint32_t next_random(uint64_t *state) {
    *state = *state * 6364136223846793005ull + 1442695040888963407ull;
    return (uint32_t)(*state >> 33);
}

static float *encode(uint32_t profile_id, uint64_t seed, size_t *samples) {
    cyrinx_profile_v2_t profile;
    memset(&profile, 0, sizeof(profile));
    profile.struct_size = CYRINX_PROFILE_V2_SIZE;
    profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    cyrinx_batch_result_t result;
    memset(&result, 0, sizeof(result));
    result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE;
    result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
    uint8_t byte = 0;
    float sample = 0;
    if (cyrinx_profile_v2_get_by_id_all(profile_id, &profile) != CYRINX_STATUS_OK) {
        return NULL;
    }
    (void)cyrinx_batch_encode_v2(&profile, &byte, 0, &sample, 0, &result);
    size_t bytes = (size_t)result.payload_bytes_required;
    *samples = (size_t)result.logical_frame_samples;
    uint8_t *payload = malloc(bytes);
    float *pcm = malloc(*samples * sizeof(float));
    for (size_t i = 0; i < bytes; i++) {
        payload[i] = (uint8_t)next_random(&seed);
    }
    payload[0] = 0x19; /* an engine data block, not the control envelope */
    cyrinx_abi_status_t st = cyrinx_batch_encode_v2(&profile, payload, bytes, pcm, *samples, &result);
    free(payload);
    if (st != CYRINX_STATUS_OK) {
        free(pcm);
        return NULL;
    }
    return pcm;
}

int main(int argc, char **argv) {
    if (argc != 7) {
        fprintf(stderr, "usage: link_rx_cost FRAME_PROFILE RX SECOND_RX CHANNELS FRAMES ECHOES\n");
        return 2;
    }
    uint32_t frame_profile = (uint32_t)atoi(argv[1]);
    uint32_t channels = (uint32_t)atoi(argv[4]);
    int frames = atoi(argv[5]);
    int echoes = atoi(argv[6]);
    cyrinx_link_config_t config;
    cyrinx_link_config_init(&config);
    cyrinx_link_allocator_t allocator = {count_allocate, count_release, NULL};
    config.allocator = &allocator;
    config.random_seed = 3;
    config.tx_profile_id = 14;
    config.rx_profile_id = (uint32_t)atoi(argv[2]);
    config.second_rx_profile_id = (uint32_t)atoi(argv[3]);
    config.channel_count = channels;
    config.beacon_interval_ticks = 3600000; /* it never transmits */
    config.beacon_jitter_ticks = 3600000;
    config.peer_expiry_ticks = 14400000;
    cyrinx_link_t *link = NULL;
    if (channels < 1 || channels > 2 || cyrinx_link_create(&config, &link) != CYRINX_STATUS_OK) {
        fprintf(stderr, "link create failed\n");
        return 1;
    }
    size_t link_bytes = allocated;
    (void)cyrinx_link_start(link, NULL);
    (void)cyrinx_link_service(link);

    /* A room: the direct sound, then 24 echoes over 60 ms whose strength falls by 60 dB per 300 ms. */
    enum { TAPS = 25 };
    size_t delay[TAPS] = {0};
    float gain[TAPS] = {0.4f};
    uint64_t room = 77;
    for (int i = 1; i < TAPS; i++) {
        delay[i] = 60 + next_random(&room) % 2820u;
        float sign = (next_random(&room) & 1u) != 0 ? 1.0f : -1.0f;
        gain[i] = echoes ? sign * 0.2f * powf(10.0f, -3.0f * (float)delay[i] / 14400.0f) : 0.0f;
    }
    uint64_t noise = 9;
    double total_cpu = 0;
    double total_audio = 0;
    double worst = 0;
    float chunk[CHUNK * 2];
    for (int f = 0; f < frames; f++) {
        size_t samples = 0;
        float *pcm = encode(frame_profile, (uint64_t)f + 1, &samples);
        if (pcm == NULL) {
            fprintf(stderr, "encode failed\n");
            return 1;
        }
        size_t length = samples + 48000; /* one second between frames */
        double frame_cpu = 0;
        double longest = 0;
        int busy = 0; /* service calls long enough to hold a decode */
        for (size_t at = 0; at < length; at += CHUNK) {
            for (size_t k = 0; k < CHUNK; k++) {
                float v = ((float)(next_random(&noise) & 0xFFFFu) / 32768.0f - 1.0f) * 0.002f;
                for (int t = 0; t < TAPS; t++) {
                    size_t n = at + k;
                    if (gain[t] != 0 && n >= delay[t] && n - delay[t] < samples) {
                        v += gain[t] * pcm[n - delay[t]];
                    }
                }
                for (uint32_t c = 0; c < channels; c++) {
                    chunk[k * channels + c] = v;
                }
            }
            (void)cyrinx_link_push_capture(link, chunk, CHUNK);
            double before = cpu_ms();
            (void)cyrinx_link_service(link);
            double spent = cpu_ms() - before;
            frame_cpu += spent;
            longest = spent > longest ? spent : longest;
            busy += spent > 4.0 ? 1 : 0;
        }
        free(pcm);
        double audio = (double)length / 48.0;
        total_cpu += frame_cpu;
        total_audio += audio;
        worst = longest > worst ? longest : worst;
        printf("{\"frame\":%d,\"cpu_ms\":%.1f,\"longest_call_ms\":%.1f,\"calls_over_4ms\":%d,\"audio_ms\":%.0f}\n", f,
               frame_cpu, longest, busy, audio);
    }
    cyrinx_link_snapshot_t s;
    memset(&s, 0, sizeof(s));
    s.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE;
    s.abi_version = CYRINX_LINK_ABI_VERSION;
    (void)cyrinx_link_snapshot(link, &s);
    struct rusage usage;
    getrusage(RUSAGE_SELF, &usage);
#if defined(__APPLE__)
    long peak_kib = usage.ru_maxrss / 1024;
#else
    long peak_kib = usage.ru_maxrss;
#endif
    printf("{\"run\":\"frame %s, listens %s,%s, channels %s, echoes %s\",\"cpu_ms_per_frame\":%.1f,"
           "\"share_of_real_time\":%.4f,\"longest_call_ms\":%.1f,\"link_bytes\":%zu,\"peak_rss_kib\":%ld,"
           "\"frames\":%d,\"heard\":%llu,\"damaged\":%llu,\"unparsed\":%llu,\"overflows\":%llu}\n",
           argv[1], argv[2], argv[3], argv[4], argv[6], total_cpu / frames, total_cpu / total_audio, worst,
           link_bytes, peak_kib, frames, (unsigned long long)s.frames_received,
           (unsigned long long)s.fragments_damaged, (unsigned long long)s.frames_unparsed,
           (unsigned long long)s.receiver_overflows);
    cyrinx_link_destroy(link);
    return 0;
}
