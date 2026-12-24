/* The bulk demodulator when an allocation of its last stage fails. A clean frame must then come back as
 * a resource failure, which the stream receiver retries, never as a decoded frame whose blocks are all bad.
 * Compiled with the demodulator itself, whose malloc and calloc are replaced. Run by test_decode_memory.py. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int calls, fail_at;

static void *test_malloc(size_t size) {
    return ++calls == fail_at ? NULL : malloc(size);
}

static void *test_calloc(size_t count, size_t size) {
    return ++calls == fail_at ? NULL : calloc(count, size);
}

#define malloc test_malloc
#define calloc test_calloc
#include "cyrinx_bulk.c"
#undef malloc
#undef calloc

/* Deinterleaving, depuncturing, the two code bit streams, the decoded bits and the traceback. */
#define LAST_STAGE 7

static float wave[1 << 20];
static uint8_t sent[1 << 16], received[1 << 16];

int main(void) {
    cyrinx_bulk_config cfg = {1000, 16000, 8, 2, "1/2", 4, 4096, 1024, 48000, 0.5, 3.0, 0, 0};
    cyrinx_bulk_geometry geometry;
    if (cyrinx_bulk_compute_geometry(&cfg, &geometry) != 0)
        return 2;
    for (int i = 0; i < geometry.payload_bytes; ++i)
        sent[i] = (uint8_t)(i * 7 + 3);
    long samples =
        cyrinx_bulk_modulate(&cfg, sent, (size_t)geometry.payload_bytes, wave, sizeof(wave) / sizeof(*wave), NULL);
    if (samples <= 0)
        return 2;
    int total = 0, failed = 0;
    for (int back = 0; back <= LAST_STAGE; ++back) { /* 0: nothing fails, which counts the allocations */
        int ok = -1, blocks = -1;
        cyrinx_bulk_diversity_diagnostics diagnostics;
        memset(&diagnostics, 0, sizeof(diagnostics));
        calls = 0;
        fail_at = back == 0 ? 0 : total + 1 - back;
        long length = cyrinx_bulk_demodulate2_auto_v1_with_block_validity(
            &cfg, wave, (size_t)samples, NULL, 0, received, sizeof(received), &ok, &blocks, NULL, NULL, 0,
            &diagnostics);
        int right = back == 0
                        ? length == geometry.payload_bytes && ok == blocks && memcmp(sent, received, length) == 0
                        : length < 0 && diagnostics.selection_reason == CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE;
        total = back == 0 ? calls : total;
        if (!right) {
            printf("allocation %d of %d: length %ld, %d of %d blocks, reason %d\n", fail_at, total, length, ok,
                   blocks, diagnostics.selection_reason);
            failed = 1;
        }
    }
    return failed;
}
