/* Cyrinx 3.0 queued streaming transmitter. Experimental.
 *
 * A transmitter context accepts messages into a bounded queue, renders each
 * message's frame with cyrinx_batch_encode_v2 on a worker ("prepare"), and
 * hands the prepared PCM to an audio output callback in whatever buffer sizes
 * the callback asks for ("render"). The PCM it renders is sample-identical to
 * the batch reference stream described below, however the output is sliced.
 *
 * Output stream. Every message occupies, in order:
 *   1. pre-frame silence: lead_in_samples when the message starts from idle
 *      (the first message after create or reset, after the render thread
 *      found the queue empty, or after a message was cancelled while it was
 *      being rendered); gap_samples when it directly follows a message of the
 *      same profile; transition_gap_samples when it directly follows a
 *      message of a different profile (profile id differs);
 *   2. the frame: exactly the samples cyrinx_batch_encode_v2 writes for the
 *      message's profile and payload. The frame's own chirp preamble and
 *      guard (CYRINX_STREAM_TX_FRAME_PREAMBLE_SAMPLES) are its first samples;
 *   3. tail padding: tail_samples of silence.
 * When nothing is queued the output is silence (counted as idle). When the
 * next message has been accepted but not yet prepared, the output is silence
 * counted as underrun; the message then starts with its full pre-frame
 * silence once it is prepared. Stale samples are never repeated.
 *
 * Sample clock. Every rendered sample, silence included, advances one
 * monotonic 64-bit clock that starts at 0 on create and is never reset. All
 * event indices are positions on that clock.
 *
 * Threads. Exactly two threads may use a context concurrently:
 *   - the control thread, which calls enqueue, prepare, cancel, flush,
 *     poll_event, snapshot, reset and destroy; and
 *   - the render thread, which calls render only.
 * Each role is single-threaded: the queue is a lock-free single-producer
 * single-consumer ring built on C11 atomics, with no mutex anywhere. Calling
 * a control function from two threads at once, or render from two threads at
 * once, is undefined. reset and destroy additionally require that no render
 * call is in progress or will start (stop the audio callback first); reset
 * returns CYRINX_STATUS_ERR_BUSY if it observes a render call in progress,
 * but that check does not make a concurrent render safe.
 *
 * Real-time path. cyrinx_stream_tx_render performs no allocation or
 * deallocation, takes no lock, does not wait, does not log and calls no
 * application code: it copies prepared PCM, writes silence and updates
 * atomics. Its work is proportional to the requested sample count plus at
 * most a bounded number of per-message steps. Every other function may
 * allocate; prepare runs the full batch encoder, which allocates internally.
 *
 * Events. The control thread reads ordered events with poll_event. Each
 * message produces ACCEPTED, then either FIRST_SAMPLE, FINAL_SAMPLE and
 * COMPLETED, or CANCELLED (possibly after FIRST_SAMPLE and FINAL_SAMPLE).
 * Acceptance is never reported as completion: COMPLETED means the frame and
 * its tail padding were handed to the audio output by render, nothing more
 * (no acoustic delivery is observed). Cancellation never retracts rendered
 * samples; a CANCELLED event states exactly which frame samples were
 * rendered. Events are generated on the control thread, when any control
 * function observes what render published. The event queue cannot overflow:
 * a message's queue slot is reclaimed only after its terminal event has been
 * read, so a caller that never reads events eventually sees the queue full.
 *
 * Memory. create makes one allocation and the context never grows. Its size,
 * reported as cyrinx_stream_tx_snapshot_t.context_bytes, is at most
 *   CYRINX_STREAM_TX_FIXED_BYTES
 *   + max_queue_messages * (CYRINX_STREAM_TX_PER_MESSAGE_BYTES + payload storage)
 *   + prepared_slots * 4 * max_frame_samples
 * where payload storage is min(max_queue_bytes, largest registered v2 frame
 * payload) and max_frame_samples is the largest registered v2 frame (216256
 * samples, 43264 payload bytes, for the profiles registered today). With the
 * largest limits that is about 16.7 MB; with 8 messages and 2 prepared slots,
 * about 2.1 MB. Once every terminal event has been read, the queue is back to
 * its post-create occupancy.
 */
#ifndef CYRINX_STREAM_TX_H
#define CYRINX_STREAM_TX_H

#include "cyrinx_base.h"
#include "cyrinx_profiles.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------- Declared limits ---------------- */
/* Queue message limit: 1..CYRINX_STREAM_TX_MAX_QUEUE_MESSAGES. Every accepted
 * message holds one slot until it is terminal, render has passed it and its
 * terminal event has been read. */
#define CYRINX_STREAM_TX_MAX_QUEUE_MESSAGES 64u
/* Queue byte limit: 1..CYRINX_STREAM_TX_MAX_QUEUE_BYTES. The sum of the
 * payload lengths of accepted messages that are not yet terminal. */
#define CYRINX_STREAM_TX_MAX_QUEUE_BYTES 4194304u
/* Prepared-frame slots, each holding one frame's PCM: 1..min(queue message
 * limit, CYRINX_STREAM_TX_MAX_PREPARED_SLOTS). A slot is released as soon as
 * render has copied the frame's final sample. */
#define CYRINX_STREAM_TX_MAX_PREPARED_SLOTS 16u
/* Each of lead_in, gap, transition gap and tail: 0..this many samples
 * (ten seconds at 48 kHz). */
#define CYRINX_STREAM_TX_MAX_PAD_SAMPLES 480000u
/* Events retained per queue message: ACCEPTED, FIRST_SAMPLE, FINAL_SAMPLE and
 * one terminal event. The event queue holds this many per message slot. */
#define CYRINX_STREAM_TX_EVENTS_PER_MESSAGE 4u
/* Terms of the context_bytes bound above. */
#define CYRINX_STREAM_TX_FIXED_BYTES 4096u
#define CYRINX_STREAM_TX_PER_MESSAGE_BYTES 1024u
/* Chirp plus guard at the start of every frame of every registered profile
 * (CYRINX_BULK_CHIRP_LEN + CYRINX_BULK_GUARD). */
#define CYRINX_STREAM_TX_FRAME_PREAMBLE_SAMPLES 6144u

/* Queue full: enqueue returns this when either the message or the byte limit
 * would be exceeded. It is CYRINX_STATUS_ERR_BUSY; no other enqueue failure
 * uses that value. */
#define CYRINX_STREAM_TX_STATUS_QUEUE_FULL CYRINX_STATUS_ERR_BUSY

/* ---------------- Configuration ---------------- */
#define CYRINX_STREAM_TX_CONFIG_ABI_VERSION 1u
#define CYRINX_STREAM_TX_CONFIG_V1_SIZE 48u

typedef struct cyrinx_stream_tx_config {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t max_queue_messages;     /* 1..CYRINX_STREAM_TX_MAX_QUEUE_MESSAGES */
    uint32_t prepared_slots;         /* 1..min(max_queue_messages, CYRINX_STREAM_TX_MAX_PREPARED_SLOTS) */
    uint64_t max_queue_bytes;        /* 1..CYRINX_STREAM_TX_MAX_QUEUE_BYTES */
    uint32_t lead_in_samples;        /* silence before a frame that starts from idle */
    uint32_t gap_samples;            /* silence between a tail and a same-profile frame */
    uint32_t transition_gap_samples; /* silence between a tail and a frame of another profile;
                                      * must be >= gap_samples */
    uint32_t tail_samples;           /* silence after every frame, before COMPLETED */
    uint32_t reserved0;              /* must be zero */
    uint32_t reserved1;              /* must be zero */
} cyrinx_stream_tx_config_t;

/* ---------------- Events ---------------- */
#define CYRINX_STREAM_TX_EVENT_ACCEPTED 1u
#define CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE 2u
#define CYRINX_STREAM_TX_EVENT_FINAL_SAMPLE 3u
#define CYRINX_STREAM_TX_EVENT_COMPLETED 4u
#define CYRINX_STREAM_TX_EVENT_CANCELLED 5u

/* Which pre-frame silence a message was given (FIRST_SAMPLE, COMPLETED and
 * CANCELLED events once known; NONE before render reached the message). */
#define CYRINX_STREAM_TX_PRE_NONE 0u
#define CYRINX_STREAM_TX_PRE_LEAD_IN 1u
#define CYRINX_STREAM_TX_PRE_GAP 2u
#define CYRINX_STREAM_TX_PRE_TRANSITION 3u

#define CYRINX_STREAM_TX_EVENT_ABI_VERSION 1u
#define CYRINX_STREAM_TX_EVENT_V1_SIZE 80u

/* sample_index by kind:
 *   ACCEPTED      the clock when the message was accepted (samples rendered
 *                 so far); the message's first frame sample is at or after it.
 *   FIRST_SAMPLE  the clock position of the frame's first sample.
 *   FINAL_SAMPLE  the clock position of the frame's last sample.
 *   COMPLETED     one past the last tail-padding sample: the clock when the
 *                 message finished. Always greater than FINAL_SAMPLE's index.
 *   CANCELLED     the clock position at which the cancellation took effect;
 *                 no sample at or after it belongs to the message.
 * rendered_first/rendered_count give the frame samples actually rendered, as
 * clock positions [rendered_first, rendered_first + rendered_count). They are
 * the whole frame for COMPLETED, the exact rendered part (count 0 when none,
 * then rendered_first is 0) for CANCELLED, and 0 for the other kinds. */
typedef struct cyrinx_stream_tx_event {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t kind;       /* CYRINX_STREAM_TX_EVENT_* */
    uint32_t profile_id; /* registered v2 profile id of the message */
    uint64_t message;    /* the handle enqueue returned */
    uint64_t sequence;   /* event number, from 1, increasing by one per event */
    uint64_t sample_index;
    uint64_t rendered_first;
    uint64_t rendered_count;
    uint64_t frame_samples;    /* frame length of the message's profile */
    uint32_t pre_kind;         /* CYRINX_STREAM_TX_PRE_* */
    uint32_t pre_samples;      /* pre-frame silence length given to the message */
    uint32_t preamble_samples; /* CYRINX_STREAM_TX_FRAME_PREAMBLE_SAMPLES */
    uint32_t tail_samples;     /* tail padding length of the message */
} cyrinx_stream_tx_event_t;

/* ---------------- Snapshot ---------------- */
#define CYRINX_STREAM_TX_RENDER_IDLE 0u
#define CYRINX_STREAM_TX_RENDER_UNDERRUN 1u
#define CYRINX_STREAM_TX_RENDER_PRE 2u
#define CYRINX_STREAM_TX_RENDER_FRAME 3u
#define CYRINX_STREAM_TX_RENDER_TAIL 4u

#define CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION 1u
#define CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE 120u

/* Counters read by the control thread; render-owned values are the latest
 * that render has published, so they may trail an in-progress render call. */
typedef struct cyrinx_stream_tx_snapshot {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t render_state;      /* CYRINX_STREAM_TX_RENDER_* as last published */
    uint32_t queued_messages;   /* slots held (accepted and not yet reclaimed) */
    uint64_t samples_rendered;  /* the sample clock */
    uint64_t active_message;    /* handle render is on, 0 if none */
    uint64_t queued_bytes;      /* payload bytes of accepted, non-terminal messages */
    uint64_t messages_accepted; /* since create */
    uint64_t messages_completed;
    uint64_t messages_cancelled;
    uint64_t underrun_samples;  /* silence rendered while a message awaited prepare */
    uint64_t underrun_episodes; /* transitions into underrun */
    uint64_t idle_samples;      /* silence rendered with nothing queued */
    uint64_t context_bytes;     /* bytes allocated by create; constant */
    uint32_t prepared_in_use;   /* prepared-frame slots holding PCM */
    uint32_t events_pending;    /* events generated and not yet read */
    uint32_t event_capacity;    /* max_queue_messages * EVENTS_PER_MESSAGE */
    uint32_t max_frame_samples; /* largest frame of a registered v2 profile */
    uint32_t max_payload_bytes; /* per-message payload storage */
    uint32_t reserved0;
} cyrinx_stream_tx_snapshot_t;

typedef struct cyrinx_stream_tx cyrinx_stream_tx_t;

/* Create a context. Validates the configuration (ABI prefix, every limit,
 * transition_gap_samples >= gap_samples, reserved fields zero) and allocates
 * all storage. Returns CYRINX_STATUS_ERR_INVALID_ARGUMENT on a bad
 * configuration and CYRINX_STATUS_ERR_INTERNAL if allocation fails; *out_tx is
 * set to NULL on any failure. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_create(const cyrinx_stream_tx_config_t *config,
                                                       cyrinx_stream_tx_t **out_tx);

/* Free a context, discarding queued and active messages without events.
 * NULL is a no-op. No render call may be in progress or follow. Destroying a
 * context twice is undefined, as for free(). */
CYRINX_API void cyrinx_stream_tx_destroy(cyrinx_stream_tx_t *tx);

/* Accept one message. The profile must pass cyrinx_profile_v2_validate (whose
 * error is returned otherwise) and be byte-identical in its identity, id and
 * scrambler to the registered v2 profile of the same id
 * (CYRINX_STATUS_ERR_UNSUPPORTED otherwise). The payload, 0..payload capacity
 * bytes, is copied; a short payload is zero-filled to the frame by the batch
 * encoder, as cyrinx_batch_encode_v2 does. payload may be NULL only when
 * payload_len is 0. A payload longer than the profile's frame payload, or than
 * max_queue_bytes, can never be accepted and is
 * CYRINX_STATUS_ERR_INVALID_ARGUMENT. Returns
 * CYRINX_STREAM_TX_STATUS_QUEUE_FULL, without accepting the message or writing
 * out_message, when accepting would exceed the message or byte limit for now;
 * reading events with poll_event is part of freeing room. On success writes
 * the message handle (nonzero, never reused by this context) and queues an
 * ACCEPTED event. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_enqueue(cyrinx_stream_tx_t *tx,
                                                        const cyrinx_profile_v2_t *profile,
                                                        const uint8_t *payload, size_t payload_len,
                                                        uint64_t *out_message);

/* Prepare the oldest accepted message that is not yet prepared or cancelled:
 * encode its frame into a free prepared-frame slot and make it available to
 * render. Writes its handle to out_message when non-NULL. Returns
 * CYRINX_STATUS_ERR_NOT_FOUND when no message awaits preparation,
 * CYRINX_STATUS_ERR_BUSY when every prepared-frame slot is in use, and
 * CYRINX_STATUS_ERR_INTERNAL if the encoder fails (the message stays
 * unprepared). Not real-time safe. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_prepare(cyrinx_stream_tx_t *tx, uint64_t *out_message);

/* Render exactly sample_count samples into out (any count, including 0 and
 * 1). Real-time safe as described above. Returns
 * CYRINX_STATUS_ERR_INVALID_ARGUMENT for a NULL context, or a NULL out with a
 * nonzero count, and writes nothing then. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_render(cyrinx_stream_tx_t *tx, float *out,
                                                       size_t sample_count);

/* Request cancellation of one message. A message render has not started is
 * cancelled at once with no rendered samples, and its CANCELLED event is
 * queued before this returns. A message render is on is cancelled at the
 * start of render's next step for it (in practice, the next render call);
 * its CANCELLED event, with the exact rendered range, follows. If render
 * completes it first, COMPLETED is its outcome. Returns
 * CYRINX_STATUS_ERR_NOT_FOUND for an unknown or reclaimed handle,
 * CYRINX_STATUS_ERR_STATE if the message is already terminal (a no-op), and
 * CYRINX_STATUS_OK otherwise, including a repeated request. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_cancel(cyrinx_stream_tx_t *tx, uint64_t message);

/* Request cancellation of every non-terminal message, as cancel does for
 * each, oldest first. Writes the number of messages affected to
 * out_cancelled when non-NULL. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_flush(cyrinx_stream_tx_t *tx, uint32_t *out_cancelled);

/* Read the oldest unread event into out_event (struct_size and abi_version
 * preset by the caller). Returns CYRINX_STATUS_ERR_NOT_FOUND when there is
 * none. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_poll_event(cyrinx_stream_tx_t *tx,
                                                           cyrinx_stream_tx_event_t *out_event);

/* Write the current counters (struct_size and abi_version preset by the
 * caller). */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_snapshot(cyrinx_stream_tx_t *tx,
                                                         cyrinx_stream_tx_snapshot_t *out_snapshot);

/* Stop everything at once, keeping the sample clock and handle numbering:
 * every non-terminal message is cancelled with a CANCELLED event carrying its
 * exact rendered range (the active one at the position render reached),
 * render state returns to idle so the next message starts with its lead-in,
 * and prepared-frame slots are released. Unread events are kept; queue slots
 * are reclaimed as usual once their terminal events are read, after which
 * occupancy is back to its post-create state. Requires that no render call is
 * in progress or concurrent; returns CYRINX_STATUS_ERR_BUSY, changing
 * nothing, if one is observed. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_tx_reset(cyrinx_stream_tx_t *tx);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_STREAM_TX_H */
