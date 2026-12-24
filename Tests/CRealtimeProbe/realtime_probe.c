/* Test-only allocator probe. See include/realtime_probe.h. */
#include "realtime_probe.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdlib.h>

#if defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
#define PROBE_SANITIZER 1
#endif
#endif

#ifdef PROBE_SANITIZER
#include <sanitizer/allocator_interface.h>
#elif defined(__linux__)
/* glibc's own names for its allocator, which the replacements below call. */
extern void *__libc_malloc(size_t size);
extern void *__libc_calloc(size_t count, size_t size);
extern void *__libc_realloc(void *pointer, size_t size);
extern void *__libc_memalign(size_t alignment, size_t size);
extern void __libc_free(void *pointer);
#include <errno.h>
#else
/* libmalloc's logging hook. Declared in libmalloc's own headers, not the SDK's
 * public ones; exported by libsystem_malloc on every macOS release. */
typedef void(probe_malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3,
                                    uintptr_t result, uint32_t num_hot_frames_to_skip);
extern probe_malloc_logger_t *malloc_logger;
#define PROBE_LOG_TYPE_ALLOCATE 2u
#define PROBE_LOG_TYPE_DEALLOCATE 4u
#endif

#define PROBE_SLOTS 64

/* A slot is owned by one thread between begin and end. The hook runs inside
 * the allocator, so it uses only atomics and pthread_self, never TLS (first
 * use of a thread-local can itself allocate). */
static _Atomic(uintptr_t) slot_thread[PROBE_SLOTS];
static _Atomic uint64_t slot_allocations[PROBE_SLOTS];
static _Atomic uint64_t slot_deallocations[PROBE_SLOTS];
static _Atomic uint64_t slot_bytes[PROBE_SLOTS];
static _Atomic int armed_slots;
/* One more than the highest slot ever used, so the hook need not read them all. */
static _Atomic int used_slots;
/* The slot the calling thread owns, or -1, and the one it owned last. Tests open a window per
 * rendered sample, and under ThreadSanitizer reading every slot each time was most of their cost.
 * Only begin and end use these; begin touches them before its window opens. */
static _Thread_local int owned_slot = -1;
static _Thread_local int last_slot = 0;
static pthread_once_t install_once = PTHREAD_ONCE_INIT;

static void note(bool allocation, bool deallocation, uint64_t bytes) {
    if (atomic_load_explicit(&armed_slots, memory_order_acquire) == 0) {
        return;
    }
    uintptr_t self = (uintptr_t)pthread_self();
    int used = atomic_load_explicit(&used_slots, memory_order_acquire);
    for (int i = 0; i < used; ++i) {
        if (atomic_load_explicit(&slot_thread[i], memory_order_acquire) == self) {
            if (allocation) {
                atomic_fetch_add_explicit(&slot_allocations[i], 1, memory_order_relaxed);
                atomic_fetch_add_explicit(&slot_bytes[i], bytes, memory_order_relaxed);
            }
            if (deallocation) {
                atomic_fetch_add_explicit(&slot_deallocations[i], 1, memory_order_relaxed);
            }
            return;
        }
    }
}

#ifdef PROBE_SANITIZER
static void on_malloc(const volatile void *pointer, size_t size) {
    (void)pointer;
    note(true, false, size);
}
static void on_free(const volatile void *pointer) {
    (void)pointer;
    note(false, true, 0);
}
static void install(void) {
    (void)__sanitizer_install_malloc_and_free_hooks(on_malloc, on_free);
}
const char *cyrinx_rt_probe_mechanism(void) {
    return "sanitizer_hooks";
}
#elif defined(__linux__)
/* glibc has no hook, but a program may define these functions itself, and then every library in
 * the process calls the program's. The obsolete valloc and pvalloc are left out. */
void *malloc(size_t size) {
    note(true, false, size);
    return __libc_malloc(size);
}
void *calloc(size_t count, size_t size) {
    note(true, false, (uint64_t)count * size);
    return __libc_calloc(count, size);
}
void *realloc(void *pointer, size_t size) {
    note(true, pointer != NULL, size);
    return __libc_realloc(pointer, size);
}
void *memalign(size_t alignment, size_t size) {
    note(true, false, size);
    return __libc_memalign(alignment, size);
}
void *aligned_alloc(size_t alignment, size_t size) {
    if (alignment == 0 || (alignment & (alignment - 1)) != 0) {
        errno = EINVAL;
        return NULL;
    }
    return memalign(alignment, size);
}
int posix_memalign(void **out, size_t alignment, size_t size) {
    if (alignment % sizeof(void *) != 0 || alignment == 0 || (alignment & (alignment - 1)) != 0) {
        return EINVAL;
    }
    void *pointer = memalign(alignment, size);
    if (pointer == NULL) {
        return ENOMEM;
    }
    *out = pointer;
    return 0;
}
void free(void *pointer) {
    if (pointer != NULL) {
        note(false, true, 0);
    }
    __libc_free(pointer);
}
static void install(void) {}
const char *cyrinx_rt_probe_mechanism(void) {
    return "malloc_replaced";
}
#else
static void logger(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result,
                   uint32_t skip) {
    (void)arg1;
    (void)result;
    (void)skip;
    bool allocation = (type & PROBE_LOG_TYPE_ALLOCATE) != 0;
    bool deallocation = (type & PROBE_LOG_TYPE_DEALLOCATE) != 0;
    /* libmalloc passes the requested size in arg2 for malloc, calloc (count times size) and
     * memalign, and the new size in arg3 for realloc (arg2 is then the old pointer). */
    note(allocation, deallocation, allocation ? (uint64_t)(deallocation ? arg3 : arg2) : 0);
}
static void install(void) {
    malloc_logger = logger;
}
const char *cyrinx_rt_probe_mechanism(void) {
    return "malloc_logger";
}
#endif

int cyrinx_rt_probe_begin(void) {
    pthread_once(&install_once, install);
    if (owned_slot >= 0) {
        return -1;
    }
    uintptr_t self = (uintptr_t)pthread_self();
    int first = last_slot;
    for (int n = 0; n < PROBE_SLOTS; ++n) {
        int i = (first + n) % PROBE_SLOTS;
        int used = atomic_load_explicit(&used_slots, memory_order_relaxed);
        while (used <= i && !atomic_compare_exchange_weak_explicit(
                                &used_slots, &used, i + 1, memory_order_acq_rel, memory_order_relaxed)) {
        }
        uintptr_t expected = 0;
        if (atomic_compare_exchange_strong_explicit(&slot_thread[i], &expected, self, memory_order_acq_rel,
                                                    memory_order_acquire)) {
            atomic_store_explicit(&slot_allocations[i], 0, memory_order_relaxed);
            atomic_store_explicit(&slot_deallocations[i], 0, memory_order_relaxed);
            atomic_store_explicit(&slot_bytes[i], 0, memory_order_relaxed);
            owned_slot = i;
            last_slot = i;
            atomic_fetch_add_explicit(&armed_slots, 1, memory_order_acq_rel);
            return 0;
        }
    }
    return -1;
}

int cyrinx_rt_probe_end(uint64_t *out_allocations, uint64_t *out_deallocations) {
    return cyrinx_rt_probe_end_bytes(out_allocations, out_deallocations, NULL);
}

int cyrinx_rt_probe_end_bytes(uint64_t *out_allocations, uint64_t *out_deallocations, uint64_t *out_bytes) {
    int i = owned_slot;
    if (i < 0) {
        return -1;
    }
    uint64_t allocations = atomic_load_explicit(&slot_allocations[i], memory_order_relaxed);
    uint64_t deallocations = atomic_load_explicit(&slot_deallocations[i], memory_order_relaxed);
    uint64_t bytes = atomic_load_explicit(&slot_bytes[i], memory_order_relaxed);
    atomic_fetch_sub_explicit(&armed_slots, 1, memory_order_acq_rel);
    atomic_store_explicit(&slot_thread[i], 0, memory_order_release);
    owned_slot = -1;
    if (out_allocations != NULL) {
        *out_allocations = allocations;
    }
    if (out_deallocations != NULL) {
        *out_deallocations = deallocations;
    }
    if (out_bytes != NULL) {
        *out_bytes = bytes;
    }
    return 0;
}

void cyrinx_rt_probe_allocate_once(void) {
    void *volatile block = malloc(24);
    free(block);
}
