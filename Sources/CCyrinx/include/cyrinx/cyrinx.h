/* Cyrinx 1.x transport: the original session API, kept for compatibility.
 *
 * This is NOT the fast codec and NOT the newer link between devices. It was
 * designed for near-inaudible sound (18.5 to 23.5 kHz) at low rates; see
 * docs/LEGACY_TRANSPORT.md. For new work:
 *   - turn bytes into sound and back:       cyrinx_batch.h, cyrinx_profiles.h
 *   - the same from a live microphone:      cyrinx_stream_rx.h, cyrinx_stream_tx.h
 *   - two devices exchanging messages:      cyrinx_link.h
 *
 * The C code here frames, fragments, acknowledges and picks a speed. It makes
 * no sound: a caller supplies tx_callback and calls cyrinx_ingest_frame with
 * what it demodulated, or joins two sessions with cyrinx_link_in_memory.
 *
 * Not thread safe. A session has no lock, and a reliable send blocks its
 * caller until each fragment's acknowledgement arrives through
 * cyrinx_ingest_frame or its retries run out. An audio backend that ingests
 * from another thread is relying on that unsynchronized wait.
 */
#ifndef CYRINX_H
#define CYRINX_H

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)
#if defined(CYRINX_BUILD)
#define CYRINX_API __declspec(dllexport)
#else
#define CYRINX_API __declspec(dllimport)
#endif
#else
#define CYRINX_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cyrinx_session cyrinx_session_t;

/*
 * Core status codes returned by the C API.
 *
 * Use cyrinx_status_name / cyrinx_status_description to turn numeric return
 * values into user-facing diagnostics.
 */
typedef enum {
    /* Operation completed successfully. */
    CYRINX_OK = 0,
    /* One or more input arguments were invalid. */
    CYRINX_ERR_INVALID_ARGUMENT = -1,
    /* Session was not started before calling a runtime API. */
    CYRINX_ERR_NOT_RUNNING = -2,
    /* Caller-provided output buffer is too small for the requested data. */
    CYRINX_ERR_BUFFER_TOO_SMALL = -3,
    /* Operation timed out (for example, reliable send ACK timeout). */
    CYRINX_ERR_TIMEOUT = -4,
    /* Frame failed integrity checks (header CRC or payload CRC). */
    CYRINX_ERR_CRC = -5,
    /* Session is busy and cannot accept this request yet. */
    CYRINX_ERR_BUSY = -6,
    /* Feature or mode is not supported by this build/backend. */
    CYRINX_ERR_UNSUPPORTED = -7,
    /* API was called in the wrong state for the current operation. */
    CYRINX_ERR_STATE = -8,
    /* Unexpected internal failure. */
    CYRINX_ERR_INTERNAL = -9
} cyrinx_status_t;

/* A label for each end. This C code stores it, uses it for nothing and does not
 * check that the two ends differ. Some Swift tone codecs choose their signal by it. */
typedef enum { CYRINX_ROLE_MASTER = 0, CYRINX_ROLE_SLAVE = 1 } cyrinx_role_t;

/* BEST_EFFORT sends once. RELIABLE blocks the caller, one fragment at a time:
 * each attempt allows 1200 ms for the acknowledgement, counted from just before
 * the frame is handed to tx_callback, and a fragment is resent up to
 * max_retransmissions times. An error from tx_callback ends the send at once.
 *
 * The receiver does not recognize a resent fragment as a repeat. When only the
 * acknowledgement was lost, the message can arrive with that fragment's bytes
 * twice, or be followed by a second message holding only its last fragment. */
typedef enum { CYRINX_QOS_BEST_EFFORT = 0, CYRINX_QOS_RELIABLE = 1 } cyrinx_qos_t;

/* Not used by this code: neither value encrypts or authenticates anything. */
typedef enum { CYRINX_SECURITY_NONE = 0, CYRINX_SECURITY_EXTERNAL = 1 } cyrinx_security_mode_t;

typedef enum { CYRINX_FRAME_DATA = 0, CYRINX_FRAME_ACK = 1, CYRINX_FRAME_CONTROL = 2 } cyrinx_frame_type_t;

/*
 * Multiplexing stream IDs:
 * - 0 is reserved for control plane traffic.
 * - application payloads should use stream IDs 1...4095.
 */
#define CYRINX_STREAM_CONTROL 0u
#define CYRINX_STREAM_DEFAULT 1u

/*
 * Frame flags used by the transport:
 * - FRAG_* are internal fragmentation markers.
 * - STREAM_* are exposed to applications for logical stream semantics.
 */
#define CYRINX_FLAG_FRAG_START 0x01u
#define CYRINX_FLAG_FRAG_END 0x02u
#define CYRINX_STREAM_FLAG_FIN 0x04u
#define CYRINX_STREAM_FLAG_RST 0x08u

/* Speed settings, slowest first. Sessions move between them by the rules in
 * cyrinx_arc_policy_t ("ARC" is adaptive rate control). The gear is a label
 * carried in each frame; the audio backend decides what sound it means. */
typedef enum {
    CYRINX_GEAR_G1_DISCOVERY = 0,
    CYRINX_GEAR_G2_ROBUST = 1,
    CYRINX_GEAR_G3_QPSK = 2,
    CYRINX_GEAR_G3_16QAM = 3,
    CYRINX_GEAR_G3_64QAM = 4
} cyrinx_gear_t;

/* Link state reported to event_callback, once per change. RECOVERING is never
 * produced by this code. */
typedef enum {
    CYRINX_EVENT_IDLE = 0,
    CYRINX_EVENT_DISCOVERY = 1,
    CYRINX_EVENT_LINKED = 2,
    CYRINX_EVENT_DEGRADED = 3,
    CYRINX_EVENT_RECOVERING = 4,
    CYRINX_EVENT_FAILED = 5
} cyrinx_event_t;

/* Channel quality, as measured or estimated by the audio backend, or as reported
 * back by the peer in an acknowledgement. Nothing here checks the ranges. */
typedef struct {
    float snr_db;     /* signal-to-noise ratio, dB */
    float evm_pct;    /* error vector magnitude, percent; lower is cleaner */
    float cfo_hz;     /* carrier frequency offset, Hz */
    float per_2s;     /* packet error rate, normally 0 to 1 */
    uint8_t crc_fail; /* nonzero when the frame failed its checksum */
} cyrinx_channel_report_t;

#define CYRINX_DEVICE_GENERIC 0x00
#define CYRINX_DEVICE_MACBOOK_PRO 0x01
#define CYRINX_DEVICE_PIXEL_7A 0x02
#define CYRINX_NOTCH_MASK_BYTES 14
#define CYRINX_PUBLIC_KEY_BYTES 32
#define CYRINX_CAP_PAYLOAD_SECURE_BYTES 56

/* Counters and the latest channel report. The peer_* fields hold what the other
 * side advertised, unauthenticated; before that they are zero, and
 * peer_notch_mask is all ones. goodput_bps is a smoothed estimate of traffic,
 * acknowledgements and resends included, not of delivered data. Each new sample
 * is capped at a fixed figure for the current gear before it is averaged in. */
typedef struct {
    cyrinx_gear_t current_gear;
    float snr_db;
    float evm_pct;
    float cfo_hz;
    float per_2s;
    float goodput_bps;
    uint32_t tx_retries;
    uint32_t tx_frames;
    uint32_t rx_frames;
    uint32_t crc_failures;
    uint32_t link_resets;
    uint8_t retransmission_active;
    uint8_t peer_mics_count;
    uint8_t peer_speakers_count;
    uint8_t peer_device_signature;
    uint32_t peer_max_buffer_capacity;
    uint8_t peer_notch_mask[CYRINX_NOTCH_MASK_BYTES];
    uint8_t peer_public_key[CYRINX_PUBLIC_KEY_BYTES];
} cyrinx_metrics_t;

/* When to change gear. To speed up one step, the latest readings must meet every
 * "up" field of that step, no resend may be under way, and both min_dwell_ms and
 * the step's hold_ms must have passed since the last change. The readings need
 * not have been good throughout that time. Any "down" field is enough to slow
 * down, and is checked first. window_size is not used: one frame is outstanding
 * at a time.
 *
 * Keep max_retransmissions at 254 or less. The retry counter is 8 bits wide, so
 * with 255 a send that is never acknowledged does not return. */
typedef struct {
    float up_g2_to_qpsk_snr_db;
    float up_qpsk_to_16qam_snr_db;
    float up_qpsk_to_16qam_max_evm_pct;
    float up_16qam_to_64qam_snr_db;
    float up_16qam_to_64qam_max_evm_pct;
    float down_64qam_to_16qam_snr_db;
    float down_64qam_to_16qam_max_evm_pct;
    float down_16qam_to_qpsk_snr_db;
    float down_16qam_to_qpsk_max_evm_pct;
    float down_qpsk_to_g2_snr_db;
    float up_g2_to_qpsk_max_per;
    float up_qpsk_to_16qam_max_per;
    float up_16qam_to_64qam_max_per;
    uint32_t up_g2_to_qpsk_hold_ms;
    uint32_t up_qpsk_to_16qam_hold_ms;
    uint32_t up_16qam_to_64qam_hold_ms;
    uint32_t min_dwell_ms;
    uint8_t qpsk_to_g2_crc_fail_count;
    uint8_t max_retransmissions;
    uint8_t window_size;
} cyrinx_arc_policy_t;

/* Describes a message returned by cyrinx_recv_stream. */
typedef struct {
    uint16_t stream_id;
    uint8_t priority;
    uint8_t flags; /* CYRINX_STREAM_FLAG_* */
    size_t payload_len;
} cyrinx_message_meta_t;

/* Called with each finished frame to transmit; return 0 on success. The frame
 * is valid only during the call. */
typedef int (*cyrinx_tx_callback_t)(const uint8_t *frame, size_t len, void *user_data);
typedef void (*cyrinx_event_callback_t)(cyrinx_event_t event, void *user_data);

/*
 * Session configuration. Start from cyrinx_default_config.
 *
 * Most fields are for the audio backend, not this C code:
 * - checked by cyrinx_open: sample_rate_hz (nonzero) and band_start_hz, which
 *   must be below band_end_hz.
 * - sent to the peer in the capability message: mics_count, speakers_count,
 *   device_signature, max_buffer_capacity, notch_mask, local_public_key.
 * - used by cyrinx_select_cp_samples: sample_rate_hz, the ofdm_cp_* fields,
 *   enable_dynamic_cp and enable_sfbc_static_mode.
 * - stored only: role, tx_gain_cap, spectral_leakage_limit_dbfs,
 *   enable_sensor_assisted_arc, security_mode. In particular this code does not
 *   limit the output level; a backend that plays sound must.
 */
typedef struct {
    cyrinx_role_t role;
    uint32_t sample_rate_hz;
    uint32_t band_start_hz;
    uint32_t band_end_hz;
    float tx_gain_cap;
    float spectral_leakage_limit_dbfs;
    uint16_t ofdm_cp_samples_default;
    uint16_t ofdm_cp_samples_min;
    uint8_t enable_sensor_assisted_arc;
    uint8_t enable_dynamic_cp;
    uint8_t enable_sfbc_static_mode;
    cyrinx_security_mode_t security_mode;
    cyrinx_tx_callback_t tx_callback;
    cyrinx_event_callback_t event_callback;
    void *user_data;
    uint8_t mics_count;
    uint8_t speakers_count;
    uint8_t device_signature;
    uint32_t max_buffer_capacity;
    uint8_t notch_mask[CYRINX_NOTCH_MASK_BYTES];
    uint8_t local_public_key[CYRINX_PUBLIC_KEY_BYTES];
} cyrinx_config_t;

/* Returns the semantic version string of the linked cyrinx core. */
CYRINX_API const char *cyrinx_version(void);

/*
 * Returns a stable symbolic token for a status code.
 *
 * Example: -4 -> "CYRINX_ERR_TIMEOUT".
 */
CYRINX_API const char *cyrinx_status_name(int status);

/*
 * Returns a concise human-readable explanation for a status code.
 *
 * Example: -4 -> "Operation timed out waiting for link progress or ACK."
 */
CYRINX_API const char *cyrinx_status_description(int status);

/* Fill in the default configuration and gear-change policy. NULL is a no-op. */
CYRINX_API void cyrinx_default_config(cyrinx_config_t *out_config);
CYRINX_API void cyrinx_default_arc_policy(cyrinx_arc_policy_t *out_policy);

/* Session lifecycle. cyrinx_open returns NULL for a bad configuration or when
 * out of memory. Starting a started session is a no-op. */
CYRINX_API cyrinx_session_t *cyrinx_open(const cyrinx_config_t *config);
CYRINX_API int cyrinx_start(cyrinx_session_t *session);

/*
 * Stream-aware API for multiplexed logical channels.
 *
 * - stream_id: 1...4095 for app streams (0 reserved for control)
 * - priority: 0 (lowest) to 3 (highest); carried to the receiver, but messages
 *   are sent and queued in call order whatever it is
 * - stream_flags: bitmask of CYRINX_STREAM_FLAG_*
 * - len: 1...4096 bytes
 *
 * cyrinx_recv_stream returns the oldest queued message. A message is whatever
 * fragments arrived, joined in order of arrival, up to one marked as the last.
 * Nothing checks that none is missing or repeated, so a message can be
 * incomplete or hold bytes twice although every frame passed its checksum. An
 * application that needs whole messages must put its own length and checksum
 * inside the payload.
 *
 * *inout_len is the capacity of out on entry. On success, and on
 * CYRINX_ERR_BUFFER_TOO_SMALL (which keeps the message), it becomes the message
 * length; other errors leave it unchanged. Returns CYRINX_ERR_TIMEOUT when no
 * message arrives within timeout_ms (0: do not wait).
 */
CYRINX_API int cyrinx_send_stream(cyrinx_session_t *session, const uint8_t *data, size_t len,
                                  cyrinx_qos_t qos, uint16_t stream_id, uint8_t priority,
                                  uint8_t stream_flags);
CYRINX_API int cyrinx_recv_stream(cyrinx_session_t *session, uint8_t *out, size_t *inout_len,
                                  uint32_t timeout_ms, cyrinx_message_meta_t *out_meta);

CYRINX_API int cyrinx_get_metrics(cyrinx_session_t *session, cyrinx_metrics_t *out);
CYRINX_API int cyrinx_set_arc_policy(cyrinx_session_t *session, const cyrinx_arc_policy_t *policy);

/* Stops and releases all resources associated with a session handle. */
CYRINX_API void cyrinx_close(cyrinx_session_t *session);

/* For an audio backend, on a started session. cyrinx_ingest_frame takes one whole
 * demodulated frame, with what was measured about it when known (report may be
 * NULL). A frame that fails a checksum returns CYRINX_ERR_CRC and counts toward
 * slowing down. For an accepted data frame it tries to send the acknowledgement
 * before returning, and returns that send's status; it does not say whether the
 * peer got the acknowledgement or whether a message was queued.
 * cyrinx_update_channel_report takes a measurement without a frame. */
CYRINX_API int cyrinx_ingest_frame(cyrinx_session_t *session, const uint8_t *frame, size_t len,
                                   const cyrinx_channel_report_t *report);
CYRINX_API int cyrinx_update_channel_report(cyrinx_session_t *session, const cyrinx_channel_report_t *report);

/* Testing/demo helper: connect sessions in memory with no audio path. */
CYRINX_API int cyrinx_link_in_memory(cyrinx_session_t *a, cyrinx_session_t *b);

/*
 * Pure ARC policy evaluation helper.
 *
 * Used by tests/simulation to validate deterministic gear decisions independent
 * of session state.
 */
CYRINX_API cyrinx_gear_t cyrinx_arc_select_gear(cyrinx_gear_t current, const cyrinx_metrics_t *metrics,
                                                const cyrinx_arc_policy_t *policy, uint32_t dwell_ms,
                                                uint8_t retransmission_active,
                                                uint8_t consecutive_crc_failures, uint8_t timeout_lost);

#include "cyrinx_phy.h"

#ifdef __cplusplus
}
#endif

#endif
