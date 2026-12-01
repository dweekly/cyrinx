# Queued streaming transmitter (C3-10)

## In plain English

The batch encoder turns one payload into one complete frame of audio. A sending app needs more than that: it has a queue of messages, and its audio output asks for a few hundred samples at a time, whenever the sound card wants them. The streaming transmitter in `cyrinx_stream_tx.h` sits between the two. The app hands it messages; a worker thread turns each into its frame ahead of time with the existing batch encoder; and the audio callback pulls samples out in whatever sizes it likes, down to one sample per call. However the callback slices the output, the samples are exactly the batch encoder's frames with the declared silences between them, and the callback never allocates memory, takes a lock, logs, or calls back into the app. Every message reports, as positions in the output, when it was accepted, when its first and last samples went out, and whether it completed or was cancelled. "Completed" means the samples were handed to the audio output; nothing in this module observes sound reaching a receiver. All of the evidence below is digital: deterministic tests on this Mac with no audio hardware.

## What a stream looks like

Each message occupies, in order:

1. silence before its frame: the lead-in after the transmitter was idle (nothing queued, just created or reset, or the previous message was cut short by cancellation); the gap after a message of the same profile; the transition gap after a message of a different profile;
2. its frame, exactly as `cyrinx_batch_encode_v2` writes it, starting with the frame's own chirp and guard (6144 samples on every registered profile);
3. tail padding.

Lead-in, gap, transition gap and tail are set at create time, each 0 to 480000 samples; the transition gap may not be shorter than the gap. With nothing queued the output is silence, counted as idle. If the next message was accepted but has not been prepared when the output reaches it, the output is silence counted as underrun, and the message then begins with its full pre-frame silence. Stale samples are never repeated.

Every rendered sample, silence included, advances one 64-bit sample clock that starts at zero and is never reset.

## Threads

Two threads may use one context at the same time:

| Role | Calls | May allocate |
|---|---|---|
| Control (one thread) | `create`, `enqueue`, `prepare`, `cancel`, `flush`, `poll_event`, `snapshot`, `reset`, `destroy` | yes; `prepare` runs the batch encoder |
| Render (one thread, the audio callback) | `render` only | no |

The queue between them is a lock-free single-producer single-consumer ring built on C11 atomics; there is no mutex anywhere in the module. Each message slot carries an atomic state that hands ownership from the control thread to the render thread and back. The only transition both threads may attempt is the start of a prepared message (render) racing its cancellation (control); a compare-and-swap decides it. The 32- and 64-bit atomics are asserted lock-free at compile time, and that assertion holds on the four Android ABIs (`scripts/check-abi-layout.py`) as well as macOS arm64.

Two producers on one context are not supported: concurrent `enqueue` calls from different threads are undefined. An application with several producers serializes them on its control thread, as ADR 0002 already requires for session mutation. `reset` and `destroy` require the render thread to be stopped; `reset` returns `CYRINX_STATUS_ERR_BUSY` if it sees a render call in progress, but that check is a misuse detector, not a lock.

## Limits

| Limit | Range | Unit |
|---|---|---|
| `max_queue_messages` | 1 to 64 | accepted messages holding a slot |
| `max_queue_bytes` | 1 to 4194304 | payload bytes of accepted messages that are not yet finished |
| `prepared_slots` | 1 to min(`max_queue_messages`, 16) | frames whose samples are held at once |
| lead-in, gap, transition gap, tail | 0 to 480000 | samples |
| event queue | 4 per message slot | events |

`enqueue` returns `CYRINX_STREAM_TX_STATUS_QUEUE_FULL` (the value of `CYRINX_STATUS_ERR_BUSY`), changing nothing, when either limit would be exceeded. A payload longer than the byte limit can never be accepted and is rejected as an invalid argument. A message holds its slot until it has finished, render has moved past it, and its terminal event has been read. That last condition means the event queue can never overflow and no outcome is ever dropped; an application that never reads events sees the queue fill. A prepared-frame slot is released as soon as render has copied the frame's last sample, so the next frame can be prepared during the tail and gap.

Memory is one allocation at create, never grown. `snapshot.context_bytes` reports it, and it is at most `4096 + max_queue_messages * (1024 + payload storage) + prepared_slots * 4 * max_frame_samples`, where payload storage is the smaller of `max_queue_bytes` and the largest registered payload (43264 bytes) and `max_frame_samples` is the largest registered frame (216256 samples). That is about 2.1 MB for 8 messages and 2 prepared slots, and about 16.7 MB at every maximum.

## Events

`poll_event` returns events in the order the control thread generated them. Each message produces `ACCEPTED`, then `FIRST_SAMPLE`, `FINAL_SAMPLE` and `COMPLETED`, or `CANCELLED` (after `FIRST_SAMPLE` and possibly `FINAL_SAMPLE` when cancellation came during or after its frame). Each carries a sample index:

| Event | Sample index |
|---|---|
| `ACCEPTED` | the clock when the message was accepted; its frame starts at or after it |
| `FIRST_SAMPLE` | the frame's first sample |
| `FINAL_SAMPLE` | the frame's last sample |
| `COMPLETED` | one past the last tail-padding sample |
| `CANCELLED` | the position at which cancellation took effect |

`COMPLETED` and `CANCELLED` also give the exact frame samples rendered as a range, the pre-frame silence the message was given and which kind it was. Cancellation never takes back a sample: a message cancelled before render reached it reports an empty range; one cancelled during its frame reports the part already rendered, and the output goes silent from the cancellation point. Cancelling a message render is working on takes effect at render's next step for it, in practice its next call; cancelling a finished message returns `CYRINX_STATUS_ERR_STATE` and changes nothing.

`flush` requests cancellation of every unfinished message. `reset` does the same at once (render is stopped), returns render to idle so the next message starts with its lead-in, and keeps unread events.

## Evidence

All digital, on macOS arm64, from the package tests:

- `CyrinxStreamTXQueueTests`: structure sizes and offsets, rejection of every out-of-range configuration, the memory bound, profile and payload checks on enqueue (an unregistered but valid profile is refused), message and byte limits at one below, at and one above, and reclamation of slots only after terminal events are read.

The waveform-equivalence, cancellation, real-time, soak and two-thread suites, and a render-cost measurement, follow in a second change.

## Not done yet

- The gate specification's on-device deadline margins on the Pixel 7a and the slowest Apple target, with retained traces, which C3-10 promotion requires; nothing here was run on a phone.
- Route invalidation and caller-supplied silence policy: the transmitter always renders zeros and knows nothing of routes.
- Cancellation during prepare: `prepare` runs on the control thread, so a cancel cannot overlap it.
- Lock, wait, logging and callback hooks at run time. Only allocation is instrumented at run time; the others are covered by the source audit.
- The 1,000-sequence nightly tier and the shared conformance manifest and report format of C3-08.
- A Swift or Kotlin binding.
