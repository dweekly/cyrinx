// As in memory.c: the build renames the allocation calls of every source file, so that the core's
// requests come here. The names below are the C library's again.
#undef malloc
#undef calloc
#undef realloc
#include <cyrinx/cyrinx_link.h>
#include <cyrinx/cyrinx_session.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// memory-link create
// memory-link talk FIRST EVERY
//
// create: make a live link once for each request for memory that this takes, with that request
// refused. It must fail each time and hand out no link.
//
// talk: two links, joined by perfect and silent air, find each other and pass one message. Repeat
// that with one of the requests refused that they make meanwhile: number FIRST, and every EVERY-th
// after it. The message may be lost, but its sender must hear one outcome, and "confirmed" only if
// it arrived unharmed.
//
// The sanitizers this is built with end the run at any use of memory that was not granted, and
// report memory that a failure left behind.

enum { STEP = 480, MESSAGE_BYTES = 600, LIMIT = 18000 }; // 10 ms of sound; bytes; three minutes in steps

static long requests;     // made since start()
static long refused = -1; // the request to refuse, or -1

static int refuse(void) {
    return requests++ == refused;
}

void *cyrinx_test_malloc(size_t size) {
    return refuse() ? NULL : malloc(size);
}

void *cyrinx_test_calloc(size_t count, size_t size) {
    return refuse() ? NULL : calloc(count, size);
}

void *cyrinx_test_realloc(void *old, size_t size) {
    return refuse() ? NULL : realloc(old, size);
}

static void start(long request) {
    requests = 0;
    refused = request;
}

static cyrinx_abi_status_t make(uint32_t sends, uint32_t other, uint64_t seed, cyrinx_link_t **link) {
    cyrinx_link_config_t config;
    cyrinx_link_config_init(&config);
    config.tx_profile_id = sends;
    config.rx_profile_id = other;
    config.second_rx_profile_id = sends;
    config.random_seed = seed;
    config.max_message_bytes = MESSAGE_BYTES;
    return cyrinx_link_create(&config, link);
}

static int create(void) {
    cyrinx_link_t *link = NULL;
    start(-1);
    if (make(14, 12, 5, &link) != CYRINX_STATUS_OK)
        return 2;
    const long made = requests;
    cyrinx_link_destroy(link);
    int faults = 0;
    for (long request = 0; request < made; ++request) {
        start(request);
        link = NULL;
        const cyrinx_abi_status_t status = make(14, 12, 5, &link);
        if (status == CYRINX_STATUS_OK || link != NULL) {
            printf("link create, request %ld refused: status %d\n", request, (int)status);
            faults++;
        }
        if (status == CYRINX_STATUS_OK)
            cyrinx_link_destroy(link);
    }
    printf("live link: %ld requests to create it refused in turn, %d fault(s)\n", made, faults);
    return faults != 0;
}

// One conversation. Returns the number of requests it made, or -1 after a fault.
static long talk(long request) {
    cyrinx_link_t *links[2] = {NULL, NULL};
    start(-1);
    if (make(14, 12, 5, &links[0]) != CYRINX_STATUS_OK || make(12, 14, 6, &links[1]) != CYRINX_STATUS_OK)
        exit(2);
    uint8_t message[MESSAGE_BYTES], received[MESSAGE_BYTES];
    for (size_t i = 0; i < sizeof(message); ++i)
        message[i] = (uint8_t)(i * 7);
    int sent = 0, outcomes = 0, confirmed = 0, arrived = 0, damaged = 0, failed = 0;
    uint64_t command = 0;
    start(request);
    for (int i = 0; i < 2; ++i)
        cyrinx_link_start(links[i], NULL);
    for (int step = 0; step < LIMIT && outcomes == 0 && !failed; ++step) {
        float played[2][STEP] = {{0}};
        for (int i = 0; i < 2; ++i)
            cyrinx_link_render(links[i], played[i], STEP);
        for (int i = 0; i < 2; ++i) {
            cyrinx_link_push_capture(links[i], played[1 - i], STEP);
            (void)cyrinx_link_service(links[i]); // may say that memory was refused; the link goes on
            cyrinx_link_event_t e = {.struct_size = CYRINX_LINK_EVENT_V1_SIZE,
                                     .abi_version = CYRINX_LINK_ABI_VERSION};
            while (cyrinx_link_poll_event(links[i], &e) == CYRINX_STATUS_OK) {
                if (e.kind == CYRINX_LINK_EVENT_LIFECYCLE && e.state == CYRINX_SESSION_LIFECYCLE_FAILED)
                    failed = 1;
                if (i == 0 && !sent && e.kind == CYRINX_LINK_EVENT_CONNECTION &&
                    e.state == CYRINX_LINK_CONNECTION_ACTIVE)
                    sent =
                        cyrinx_link_send(links[0], message, sizeof(message), 0, &command) == CYRINX_STATUS_OK;
                if (e.kind != CYRINX_LINK_EVENT_TRANSFER || e.state != CYRINX_LINK_TRANSFER_TERMINAL)
                    continue;
                if (i == 0 && e.command == command) {
                    outcomes++;
                    confirmed = e.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED;
                } else if (i == 1 && e.outcome == CYRINX_LINK_OUTCOME_RECEIVED) {
                    size_t length = 0;
                    arrived++;
                    damaged |= cyrinx_link_claim(links[1], e.transfer, received, sizeof(received), &length) !=
                                   CYRINX_STATUS_OK ||
                               length != sizeof(message) || memcmp(received, message, sizeof(message)) != 0;
                }
            }
        }
    }
    const long made = requests;
    for (int i = 0; i < 2; ++i)
        cyrinx_link_destroy(links[i]);
    // With nothing refused, the message must arrive.
    const int good = !damaged && arrived <= 1 && (outcomes == 1 || failed) && (!confirmed || arrived == 1) &&
                     (request >= 0 || confirmed);
    if (!good)
        printf("conversation, request %ld refused: %d outcome(s), confirmed %d, arrived %d, damaged %d, "
               "failed %d\n",
               request, outcomes, confirmed, arrived, damaged, failed);
    return good ? made : -1;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "create") == 0)
        return create();
    if (argc != 4 || strcmp(argv[1], "talk") != 0 || atol(argv[3]) < 1)
        return 2;
    const long made = talk(-1);
    int tried = 0, faults = made < 0;
    for (long request = atol(argv[2]); request < made; request += atol(argv[3]), ++tried)
        faults += talk(request) < 0;
    printf("live link: %d of %ld requests in a conversation refused in turn, %d fault(s)\n", tried, made,
           faults);
    return faults != 0;
}
