/* Debug-build allocation counter for the gate evidence (docs/research/gate-evidence-2026-12-01.md).
 *
 * Compiled only when CMake option CYRINX_ALLOC_PROBE is ON, which the library's debug build type
 * sets. The link then wraps malloc, calloc, realloc, free and posix_memalign (-Wl,--wrap;
 * aligned_alloc is absent below API 28 and the core does not call it), so every allocator call
 * made by code inside libcyrinx_audio.so (the C core and this binding) passes through the
 * counters below before reaching libc. Calls made by the JVM, by other libraries or by libc
 * itself are not seen.
 *
 * Counts are kept per thread (by kernel thread id, with the thread's name) and logged with tag
 * CyrinxAllocProbe, then cleared and their slots released, whenever a receiver or transmitter
 * context is destroyed; the destroy calls are wrapped too. The counting path takes no lock and
 * allocates nothing. */
#include <android/log.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/prctl.h>
#include <unistd.h>

#include <cyrinx/cyrinx_stream_rx.h>
#include <cyrinx/cyrinx_stream_tx.h>

void *__real_malloc(size_t size);
void *__real_calloc(size_t count, size_t size);
void *__real_realloc(void *pointer, size_t size);
void __real_free(void *pointer);
int __real_posix_memalign(void **out, size_t alignment, size_t size);
void __real_cyrinx_stream_rx_destroy(cyrinx_stream_rx_t *rx);
void __real_cyrinx_stream_tx_destroy(cyrinx_stream_tx_t *tx);

#define SLOTS 64

typedef struct {
    _Atomic int32_t tid;
    char name[16];
    _Atomic uint64_t allocations;
    _Atomic uint64_t frees;
    _Atomic uint64_t bytes;
} slot_t;

static slot_t slots[SLOTS];
static _Atomic uint64_t unslotted;

static slot_t *slot_for_thread(void) {
    int32_t self = (int32_t)gettid();
    for (int i = 0; i < SLOTS; ++i) {
        int32_t owner = atomic_load_explicit(&slots[i].tid, memory_order_acquire);
        if (owner == self)
            return &slots[i];
        if (owner == 0) {
            int32_t expected = 0;
            if (atomic_compare_exchange_strong(&slots[i].tid, &expected, self)) {
                prctl(PR_GET_NAME, slots[i].name, 0, 0, 0);
                return &slots[i];
            }
            if (expected == self)
                return &slots[i];
        }
    }
    return NULL;
}

static void note(int allocation, int deallocation, uint64_t bytes) {
    slot_t *slot = slot_for_thread();
    if (!slot) {
        atomic_fetch_add_explicit(&unslotted, 1, memory_order_relaxed);
        return;
    }
    if (allocation) {
        atomic_fetch_add_explicit(&slot->allocations, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&slot->bytes, bytes, memory_order_relaxed);
    }
    if (deallocation)
        atomic_fetch_add_explicit(&slot->frees, 1, memory_order_relaxed);
}

void *__wrap_malloc(size_t size) {
    note(1, 0, size);
    return __real_malloc(size);
}

void *__wrap_calloc(size_t count, size_t size) {
    note(1, 0, (uint64_t)count * size);
    return __real_calloc(count, size);
}

void *__wrap_realloc(void *pointer, size_t size) {
    note(1, pointer != NULL, size);
    return __real_realloc(pointer, size);
}

void __wrap_free(void *pointer) {
    if (pointer)
        note(0, 1, 0);
    __real_free(pointer);
}

int __wrap_posix_memalign(void **out, size_t alignment, size_t size) {
    note(1, 0, size);
    return __real_posix_memalign(out, alignment, size);
}

/* Log every thread's counts since the last report, then clear them. The closing line gives the
 * number of thread lines before it, so a reader can tell a complete report from a truncated one. */
static void report(const char *context) {
    int rows = 0;
    for (int i = 0; i < SLOTS; ++i) {
        int32_t tid = atomic_load_explicit(&slots[i].tid, memory_order_acquire);
        if (tid == 0)
            continue;
        uint64_t allocations = atomic_exchange(&slots[i].allocations, 0);
        uint64_t frees = atomic_exchange(&slots[i].frees, 0);
        uint64_t bytes = atomic_exchange(&slots[i].bytes, 0);
        if (allocations == 0 && frees == 0)
            continue;
        __android_log_print(ANDROID_LOG_INFO, "CyrinxAllocProbe",
                            "alloc_probe: context=%s tid=%d thread=%s allocations=%llu frees=%llu bytes=%llu",
                            context, tid, slots[i].name, (unsigned long long)allocations,
                            (unsigned long long)frees, (unsigned long long)bytes);
        ++rows;
        /* Free the slot for a later thread. A thread counting at this moment may lose one
         * count; the gate runs destroy a context only after its threads have stopped. */
        atomic_store_explicit(&slots[i].tid, 0, memory_order_release);
    }
    __android_log_print(ANDROID_LOG_INFO, "CyrinxAllocProbe", "alloc_probe: context=%s end rows=%d unslotted=%llu",
                        context, rows, (unsigned long long)atomic_exchange(&unslotted, 0));
}

void __wrap_cyrinx_stream_rx_destroy(cyrinx_stream_rx_t *rx) {
    __real_cyrinx_stream_rx_destroy(rx);
    report("rx_destroy");
}

void __wrap_cyrinx_stream_tx_destroy(cyrinx_stream_tx_t *tx) {
    __real_cyrinx_stream_tx_destroy(tx);
    report("tx_destroy");
}
