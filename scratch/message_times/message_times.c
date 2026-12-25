// How long a message takes between two live links in one program, in simulated time.
//
//   message_times BYTES SENDER RUNS SEED BEARER DELAY_MS
//
// SENDER is mac (sends profile 12) or phone (sends profile 14); the other end is the other kind.
// BEARER is default (the short control sound) or frame (the default until 2026-12-24).
// Each end hears the other's samples directly, DELAY_MS late: no echo, noise or loss, so a real room
// can only be slower. The sender starts first, the other end up to 10 s later, and the message is
// sent as soon as the sender is connected.
//
// Prints a CSV line for each run: seconds from the second start to connected, from connected to
// arrived, and from connected to confirmed. README.md says how to build it.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx.h"
#include "cyrinx/cyrinx_link.h"

enum { STEP = 480, STEPS_PER_SECOND = 100, MAX_SECONDS = 600, MAX_MESSAGE = 32768 };

// SplitMix64: the runs are repeatable from SEED.
static uint64_t next_random(uint64_t *state) {
    uint64_t z = (*state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

static void check(int32_t status, const char *what) {
    if (status != CYRINX_STATUS_OK) {
        fprintf(stderr, "%s failed with status %d\n", what, (int)status);
        exit(1);
    }
}

// The formats SoundMessenger uses: a Mac sends 12 and a phone 14, and each hears both.
static cyrinx_link_t *make_link(int phone, uint64_t seed, int frame_bearer) {
    cyrinx_link_config_t config;
    cyrinx_link_config_init(&config);
    config.tx_profile_id = phone ? 14 : 12;
    config.rx_profile_id = phone ? 12 : 14;
    config.second_rx_profile_id = config.tx_profile_id;
    config.random_seed = seed | 1;
    config.max_message_bytes = MAX_MESSAGE;
    if (frame_bearer)
        config.bearer = CYRINX_LINK_BEARER_FRAME;
    cyrinx_link_t *link = NULL;
    check(cyrinx_link_create(&config, &link), "create");
    return link;
}

int main(int argc, char **argv) {
    if (argc != 7) {
        fprintf(stderr, "usage: message_times BYTES mac|phone RUNS SEED default|frame DELAY_MS\n");
        return 2;
    }
    const int bytes = atoi(argv[1]), runs = atoi(argv[3]), delay = atoi(argv[6]) / 10;
    const int from_phone = strcmp(argv[2], "phone") == 0, frame_bearer = strcmp(argv[5], "frame") == 0;
    uint64_t random = strtoull(argv[4], NULL, 10);
    if (bytes < 1 || bytes > MAX_MESSAGE || delay < 0)
        return 2;
    uint8_t *message = malloc((size_t)bytes);
    const int slots = delay + 1;
    int failures = 0;

    for (int run = 0; run < runs; run++) {
        // Link 0 sends the message.
        cyrinx_link_t *links[2];
        links[0] = make_link(from_phone, next_random(&random), frame_bearer);
        links[1] = make_link(!from_phone, next_random(&random), frame_bearer);
        for (int i = 0; i < bytes; i++)
            message[i] = (uint8_t)next_random(&random);
        const int second_start = (int)(next_random(&random) % (10 * STEPS_PER_SECOND));
        float *air[2] = {calloc((size_t)(STEP * slots), sizeof(float)),
                         calloc((size_t)(STEP * slots), sizeof(float))};
        uint64_t command;
        int connected = -1, arrived = -1, confirmed = -1, failed = 0;
        check(cyrinx_link_start(links[0], &command), "start");

        for (int t = 0; t < MAX_SECONDS * STEPS_PER_SECOND && confirmed < 0 && !failed; t++) {
            if (t == second_start)
                check(cyrinx_link_start(links[1], &command), "start");
            for (int e = 0; e < 2; e++)
                check(cyrinx_link_render(links[e], air[e] + STEP * (t % slots), STEP), "render");
            for (int e = 0; e < 2; e++)
                check(cyrinx_link_push_capture(links[e], air[!e] + STEP * ((t + 1) % slots), STEP),
                      "capture");
            for (int e = 0; e < 2; e++) {
                check(cyrinx_link_service(links[e]), "service");
                for (;;) {
                    cyrinx_link_event_t event;
                    memset(&event, 0, sizeof event);
                    event.struct_size = sizeof event;
                    event.abi_version = CYRINX_LINK_ABI_VERSION;
                    if (cyrinx_link_poll_event(links[e], &event) != CYRINX_STATUS_OK)
                        break;
                    if (event.kind == CYRINX_LINK_EVENT_CONNECTION &&
                        event.state == CYRINX_LINK_CONNECTION_ACTIVE && e == 0 && connected < 0) {
                        connected = t;
                        check(cyrinx_link_send(links[0], message, (size_t)bytes, 0, &command), "send");
                    }
                    if (event.kind != CYRINX_LINK_EVENT_TRANSFER ||
                        event.state != CYRINX_LINK_TRANSFER_TERMINAL)
                        continue;
                    if (e == 1 && event.outcome == CYRINX_LINK_OUTCOME_RECEIVED)
                        arrived = t;
                    if (e == 0 && event.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)
                        confirmed = t;
                    if (e == 0 && event.outcome != CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)
                        failed = 1;
                }
            }
        }

        printf("%d,%s,%s,%d,%d,", bytes, argv[2], argv[5], delay * 10, run);
        if (confirmed >= 0 && arrived >= 0)
            printf("%.2f,%.2f,%.2f\n", (double)(connected - second_start) / STEPS_PER_SECOND,
                   (double)(arrived - connected) / STEPS_PER_SECOND,
                   (double)(confirmed - connected) / STEPS_PER_SECOND);
        else
            printf("failed,failed,failed\n"), failures++;
        fflush(stdout);
        for (int e = 0; e < 2; e++) {
            cyrinx_link_destroy(links[e]);
            free(air[e]);
        }
    }
    free(message);
    return failures ? 1 : 0;
}
