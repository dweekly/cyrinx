/* Session control-message wire format, version 2 (internal). Layouts are
 * documented in docs/SESSION_ENGINE.md; multi-byte fields are big-endian and
 * every message ends with a CRC-16/CCITT-FALSE of the bytes before it. The
 * first byte is the wire version (high nibble) and the message type (low). A
 * beacon keeps version 1's layout and first byte, so endpoints of different
 * versions still find each other and can say why they do not connect. */
#ifndef CYRINX_SESSION_WIRE_H
#define CYRINX_SESSION_WIRE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define SESSION_WIRE_VERSION 2u
#define SESSION_BEACON_FORMAT 1u
#define SESSION_WIRE_BEACON 1u
#define SESSION_WIRE_ASSOC_REQUEST 2u
#define SESSION_WIRE_ASSOC_ACCEPT 3u
#define SESSION_WIRE_GRANT 4u
#define SESSION_WIRE_CLOSE 5u
#define SESSION_WIRE_RETURN 6u
#define SESSION_WIRE_ANNOUNCE 7u /* message announcement (C3-19) */
#define SESSION_WIRE_ACK 8u      /* acknowledgement fragment (C3-22) */
#define SESSION_WIRE_DATA 9u     /* header of one data block in a bulk frame (C3-19) */
#define SESSION_WIRE_FILL 10u    /* a block that only pads a bulk frame: earlier senders (C3-19) */
#define SESSION_WIRE_TEXT 11u    /* a short message whole, with its announcement */
#define SESSION_WIRE_BUNDLE 12u  /* two or three of ACK, TEXT and GRANT or RETURN in one frame */
#define SESSION_WIRE_LAST 13u    /* header of a data block with an ANNOUNCE, a GRANT or a RETURN at its end */
#define SESSION_WIRE_BEACON_SIZE 16u
#define SESSION_WIRE_CONNECTION_SIZE 16u /* association, turn and close messages */
#define SESSION_WIRE_ASSOC_SECURITY 0x80u
#define SESSION_WIRE_ASSOC_SHORT 0x40u /* the sender also reads the short bulk frame */
/* In a request: the sender also reads the dense bulk frame, and messages at the end of a data block
 * (SESSION_WIRE_LAST). An acceptance of such a request carries it only
 * if its sender does not: an earlier build takes it for part of the number and repeats it. */
#define SESSION_WIRE_ASSOC_DENSE 0x20u
#define SESSION_WIRE_MAX_REQUESTS 32u /* the highest request number; the next one is 1 again */
/* Association ids are 24 bits, drawn from the engine's seeded generator. */
#define SESSION_ASSOCIATION_MASK 0xFFFFFFu

#define SESSION_BEACON_FLAG_ACCEPTING 0x01u
#define SESSION_BEACON_FLAG_SEEKING 0x02u
#define SESSION_BEACON_SECURITY_SHIFT 2u
#define SESSION_BEACON_SECURITY_MASK 0x1Cu

/* A granted turn's lease travels in units of this many ticks. */
/* An acceptance whose timing byte is this refuses the pairing's timing
 * (docs/SESSION_ENGINE.md, "Lease admission"). Zero is never a valid timing,
 * so an endpoint built before this rule rejects the acceptance and never
 * becomes active on it. */
#define SESSION_WIRE_TIMING_REFUSED 0u
#define SESSION_WIRE_LEASE_UNIT 256u
/* RETURN flags. */
#define SESSION_RETURN_PENDING 0x01u /* the responder has something to send */
#define SESSION_RETURN_SHORT 0x02u   /* with PENDING: one short text, for which a short lease will do */

/* Messages (C3-19). A data block is an 8-byte header and one segment of the
 * message; every segment but the last is block_bytes - 8 bytes long. */
#define SESSION_WIRE_ANNOUNCE_SIZE 16u
#define SESSION_WIRE_BLOCK_HEADER 8u
#define SESSION_MIN_BLOCK_BYTES (SESSION_WIRE_BLOCK_HEADER + 1u)
#define SESSION_MAX_BLOCK_BYTES (SESSION_WIRE_BLOCK_HEADER + 255u) /* the segment length is one byte */
#define SESSION_MAX_SEGMENTS 1024u                                 /* segments in one message */
#define SESSION_ANNOUNCE_LENGTH_MASK 0x7FFFFFu
#define SESSION_ANNOUNCE_RELIABLE 0x800000u /* top bit of the length field */

/* A short text: 8 bytes of header, the message and a CRC-16. */
#define SESSION_WIRE_TEXT_HEADER 8u
#define SESSION_WIRE_TEXT_OVERHEAD (SESSION_WIRE_TEXT_HEADER + 2u)

/* Acknowledgements (C3-22): a 13-byte header and trailer around 0 to 51
 * bitmap bytes. Three bitmap bytes fill the 16-byte beacon class; 51 fill
 * the 64-byte class. */
#define SESSION_WIRE_ACK_OVERHEAD 13u
#define SESSION_ACK_SHORT_BITMAP 3u
#define SESSION_ACK_LONG_BITMAP 51u
#define SESSION_ACK_COMPLETE 0x01u   /* receipt: the whole message is in the receiver's mailbox */
#define SESSION_ACK_REFUSED 0x02u    /* the receiver ended the message without admitting it */
#define SESSION_ACK_CUMULATIVE 0x04u /* every segment below `start` is held */
#define SESSION_ACK_EARLY 0x08u      /* sent while parts may be on their way: what it lacks is not lost */

/* A bundle: its type byte, then each message behind its length byte. */
#define SESSION_BUNDLE_PARTS 3u

typedef struct session_part {
    const uint8_t *data;
    size_t length;
} session_part_t;

typedef struct session_beacon {
    uint8_t version_min;
    uint8_t version_max;
    uint16_t service;
    uint32_t sender;
    uint16_t nonce;
    uint16_t caps_hash;
    uint8_t flags;
    uint8_t seek_byte;
} session_beacon_t;

/* Association request or acceptance. */
typedef struct session_assoc {
    uint8_t type;   /* SESSION_WIRE_ASSOC_REQUEST or _ACCEPT */
    bool security;  /* the sender requires security */
    uint8_t number; /* REQUEST: 1 for the attempt's first, then 2 and so on; ACCEPT: the request answered */
    uint32_t sender;
    uint32_t target;
    uint32_t association; /* 24 bits, chosen by the requester; never 0 */
    /* Turn timing, in SESSION_WIRE_LEASE_UNIT ticks, never 0. REQUEST: the
     * requester's longest turn lease (what it lends if it leads). ACCEPT: the
     * responder's return time (the shortest lease it can hand a turn back in). */
    uint8_t timing;
    bool reads_short; /* the sender also reads the short bulk frame (session_set_short_frame) */
    bool dense;       /* SESSION_WIRE_ASSOC_DENSE */
} session_assoc_t;

/* Turn grant, turn return or close: addressed like an association message. */
typedef struct session_turn {
    uint8_t type; /* SESSION_WIRE_GRANT, _RETURN or _CLOSE */
    uint8_t arg;  /* GRANT: lease in SESSION_WIRE_LEASE_UNIT ticks (nonzero); RETURN: flags; CLOSE: 0 */
    uint32_t sender;
    uint32_t target;
    uint32_t association; /* 24 bits */
    uint8_t sequence;     /* GRANT: its sequence (nonzero); RETURN: the grant returned; CLOSE: 0 */
} session_turn_t;

/* Message announcement: identity, length and digest of one message. */
typedef struct session_announce {
    uint32_t association;  /* 24 bits, never 0 */
    uint16_t message_id;   /* never 0 */
    bool reliable;         /* a receipt is required (C3-22) */
    uint32_t length;       /* message bytes, 1 to SESSION_ANNOUNCE_LENGTH_MASK */
    uint8_t segment_bytes; /* every segment but the last, never 0 */
    uint8_t digest[4];     /* the first four bytes of the message's SHA-256 */
} session_announce_t;

/* The header of one data block. */
typedef struct session_block {
    uint32_t association; /* 24 bits, never 0 */
    uint16_t message_id;  /* never 0 */
    uint16_t index;       /* segment index */
} session_block_t;

/* One acknowledgement fragment: claims about one message's segments. */
typedef struct session_ack {
    uint32_t association;                    /* 24 bits, never 0 */
    uint16_t message_id;                     /* the acknowledged message's id, never 0 */
    uint8_t digest[2];                       /* the first two bytes of its announced digest */
    uint8_t flags;                           /* SESSION_ACK_* */
    uint16_t start;                          /* the segment bit 0 of the bitmap describes */
    uint8_t bitmap_bytes;                    /* 0 to SESSION_ACK_LONG_BITMAP */
    uint8_t bitmap[SESSION_ACK_LONG_BITMAP]; /* bit k of byte j: segment start + 8j + k is held */
} session_ack_t;

uint16_t session_crc16(const uint8_t *data, size_t length);
/* The message type of a version-1 message with a valid CRC, else 0. */
uint8_t session_wire_type(const uint8_t *data, size_t length);
/* Writes SESSION_WIRE_BEACON_SIZE bytes. */
void session_beacon_encode(const session_beacon_t *beacon, uint8_t *out);
/* False for anything but a well-formed version-1 beacon with a valid CRC. */
bool session_beacon_decode(const uint8_t *data, size_t length, session_beacon_t *out);
/* Write SESSION_WIRE_CONNECTION_SIZE bytes; the CRC covers `service` (not sent). */
void session_assoc_encode(const session_assoc_t *assoc, uint16_t service, uint8_t *out);
bool session_assoc_decode(const uint8_t *data, size_t length, uint16_t service, session_assoc_t *out);
void session_turn_encode(const session_turn_t *turn, uint16_t service, uint8_t *out);
bool session_turn_decode(const uint8_t *data, size_t length, uint16_t service, session_turn_t *out);

void session_announce_encode(const session_announce_t *announce, uint16_t service, uint8_t *out);
bool session_announce_decode(const uint8_t *data, size_t length, uint16_t service, session_announce_t *out);
/* Write SESSION_WIRE_BLOCK_HEADER bytes. */
void session_block_encode(const session_block_t *block, uint8_t *out);
/* The wire type of a block of at least SESSION_WIRE_BLOCK_HEADER bytes:
 * SESSION_WIRE_DATA (with *out filled), SESSION_WIRE_FILL, or 0 for anything
 * else, including a data header with a zero association or message id. */
uint8_t session_block_decode(const uint8_t *data, session_block_t *out);

/* Write a short text of announce->length bytes (at most
 * CYRINX_SESSION_TEXT_MAX - SESSION_WIRE_TEXT_OVERHEAD); returns its size.
 * Decoding fills *announce as an announcement of it would, digest included;
 * the message starts at data + SESSION_WIRE_TEXT_HEADER. */
size_t session_text_encode(const session_announce_t *announce, const uint8_t *message, uint16_t service,
                           uint8_t *out);
bool session_text_decode(const uint8_t *data, size_t length, uint16_t service, session_announce_t *announce);
/* The messages of a bundle, in order; 0 unless it holds two or three, each of
 * a type that may be bundled, in the order ACK, TEXT, GRANT or RETURN, filling
 * it exactly. Each message still has to pass its own decoder. */
uint32_t session_bundle_decode(const uint8_t *data, size_t length,
                               session_part_t parts[SESSION_BUNDLE_PARTS]);
/* The messages at the end of a data block: an ANNOUNCE, a GRANT or RETURN, or both in this order. Their
 * lengths, bytes and total take the block's last SESSION_WIRE_TAIL(count) bytes. Encoding also marks the
 * block's header; decoding returns 0 for a block without them. */
#define SESSION_TAIL_PARTS 2u
#define SESSION_WIRE_TAIL(count) (1u + (count) * (1u + SESSION_WIRE_CONNECTION_SIZE))
void session_tail_encode(const session_part_t *parts, uint32_t count, uint8_t *block, uint32_t block_bytes);
uint32_t session_tail_decode(const uint8_t *block, uint32_t block_bytes,
                             session_part_t parts[SESSION_TAIL_PARTS]);
/* Whether a control message read from the air claims to come from `sender`, or belongs to the association
 * with it. Its own CRC and everything else are left to its decoder. */
bool session_wire_from(const uint8_t *data, size_t length, uint32_t sender, uint32_t association);
/* Write SESSION_WIRE_ACK_OVERHEAD + bitmap_bytes bytes; returns that length. */
size_t session_ack_encode(const session_ack_t *ack, uint16_t service, uint8_t *out);
bool session_ack_decode(const uint8_t *data, size_t length, uint16_t service, session_ack_t *out);

#endif /* CYRINX_SESSION_WIRE_H */
