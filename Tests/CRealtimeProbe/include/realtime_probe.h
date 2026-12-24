/* Test-only allocator probe for the real-time render path (C3-10).
 *
 * A thread marks a window with cyrinx_rt_probe_begin and closes it with
 * cyrinx_rt_probe_end; every allocator call (allocation, deallocation or
 * reallocation, from any library) made by that thread inside the window is
 * counted. Other threads are not counted.
 *
 * Mechanism: in a build without a sanitizer, libmalloc's process-wide
 * malloc_logger hook, which libmalloc calls for every allocation and
 * deallocation in every zone (the hook Instruments and MallocStackLogging
 * use). On Linux, the probe's own malloc family, which passes on to glibc's. Under
 * AddressSanitizer or ThreadSanitizer, which replace the allocator,
 * the sanitizers' __sanitizer_install_malloc_and_free_hooks. Each mechanism is
 * proved by cyrinx_rt_probe_allocate_once, a negative control that allocates
 * and frees once inside a window and must be counted. */
#ifndef CYRINX_REALTIME_PROBE_H
#define CYRINX_REALTIME_PROBE_H

#include <stdint.h>

/* "malloc_logger", "malloc_replaced" or "sanitizer_hooks". */
const char *cyrinx_rt_probe_mechanism(void);

/* Open a counting window on the calling thread. Returns 0, or -1 if every
 * window slot is in use or the calling thread already has a window. */
int cyrinx_rt_probe_begin(void);

/* Close the calling thread's window and write the allocations and
 * deallocations it counted (a reallocation counts once in each). Returns 0, or
 * -1 if the thread had no window. */
int cyrinx_rt_probe_end(uint64_t *out_allocations, uint64_t *out_deallocations);

/* As cyrinx_rt_probe_end, and also write the bytes requested by the counted allocations
 * (a reallocation counts its new size). */
int cyrinx_rt_probe_end_bytes(uint64_t *out_allocations, uint64_t *out_deallocations, uint64_t *out_bytes);

/* Negative control: allocate and free one small block through malloc. */
void cyrinx_rt_probe_allocate_once(void);

#endif /* CYRINX_REALTIME_PROBE_H */
