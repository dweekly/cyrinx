# Test JNI binding of the batch PHY

## In plain English

This is a small Kotlin library that lets Kotlin code, on a desktop Java runtime or on an Android phone, ask the C decoder to encode one frame or decode one recording, and get back the same answer the C decoder gives when called directly. It exists so that the answers can be compared. It is test plumbing: it is not the Android app's audio path, it does not touch a microphone or speaker, and nothing here is a production interface.

## What it offers

`CyrinxBatch.kt` (package `cyrinx.batch`) over `binding.c`:

- `BatchProfile.registered()` lists every registered profile, desk profiles 11 to 15 included (the whole registry, `cyrinx_profile_v2_get_count_all`); `BatchProfile.byId(id)` finds one. Each carries every field of the C profile, its identity digest, frame length and payload capacity. Integer codes are the C values, unchanged.
- `BatchSession(profile)` opens a profile for use. It validates the profile through the C core, so a stale identity digest is refused here (`profile.withIdentity(...)` makes one for that test).
- `session.encode(payload)` makes one frame; a short payload is followed by zero bytes, as in C.
- `session.decode(...)` decodes one channel or two, from float arrays or from direct buffers, interleaved or planar, and returns a `BatchResult` holding every field of the C result, the ordered block-validity bytes and the payload.

## Ownership and lifetime

- A `BatchSession` owns one native allocation: the validated profile and the payload and validity storage its decodes need, sized once from the C capacity query. `close()` frees it. `close()` may be called any number of times; every other call after it throws `IllegalStateException`. Sessions are `AutoCloseable`; use `use { }`.
- Calls on one session are serialized, so a session may be shared between threads.
- Each call crosses JNI once. A float array is copied into native memory once per call. A direct buffer is read in place for the length of the call and never retained. Every array in a result is a fresh copy the caller owns.

## Errors

| Condition | Raised |
|---|---|
| A C status other than OK or decode failure, including an unregistered ID (-11), a stale identity or rejected profile (-1), and an input layout the C core refuses (-1) | `CyrinxStatusException`, whose `status` is the unmodified C value |
| The decoder read the capture and produced no ordered result (-10) | `DecodeFailedException`, carrying the retained evidence as a `BatchResult` |
| A heap buffer, a buffer not in native byte order, a buffer that is not whole floats or not float-aligned, or an interleaved pair given two buffers | `IllegalArgumentException`, before the C core is called |
| A result whose version this binding does not read | `UnsupportedOperationException`; no field of it is returned |
| The binding's own allocation fails | `OutOfMemoryError`; a session that fails to open frees what it had allocated and gives the caller no handle, and an open session stays usable after a failed call |
| Any call on a closed session | `IllegalStateException` |

A decode that completes with no valid block is not an error: it is a `BatchResult` with status 0 and an all-zero validity mask, the partial-block-recovery contract of the C core.

## Tests

`BindingTests.kt` runs on a host JVM with `-Xcheck:jni`, and under ART on each phone the batch replay is given: the registry, a round trip of every registered profile from arrays and from direct buffers, the stale identity, invalid direct buffers, layouts the C core refuses, closed and twice-closed sessions, allocation failure at each of the binding's allocations, a result version it does not know, and one session shared by four threads. The last two use test hooks compiled into this test-only library (`Native.setTestHooks`), which report a different result version and fail the binding's own allocations after a count.

`BindingReplay.kt` is the binding's lane in the batch replay (`scripts/check-batch-replay.py`, binding `Kotlin binding`): it decodes every replay fixture through the public surface alone and is held to the same expectations as direct C, its decisions and payload byte for byte and its metrics within each fixture's declared tolerance. The binding sets each C structure's size and version itself and sizes its own outputs, so the replay's wrong-ABI, undersized-prefix and short-capacity faults cannot be expressed through it; the replay list sets those three cells aside with that reason. The replay's own probe, `Tests/BatchReplay/jni.c`, still sends those faults through JNI.

Run both from the repository root:

```sh
.venv/bin/python scripts/check-batch-replay.py --digital-only
```
