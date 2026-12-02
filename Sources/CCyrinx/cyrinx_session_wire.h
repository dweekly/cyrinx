/* Session control-message wire format, version 1 (internal). Layouts are
 * documented in docs/SESSION_ENGINE.md; multi-byte fields are big-endian and
 * every message ends with a CRC-16/CCITT-FALSE of the bytes before it. The
 * first byte is the wire version (high nibble) and the message type (low). */
#ifndef CYRINX_SESSION_WIRE_H
#define CYRINX_SESSION_WIRE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define SESSION_WIRE_VERSION 1u
#define SESSION_WIRE_BEACON 1u
#define SESSION_WIRE_ASSOC_REQUEST 2u
#define SESSION_WIRE_ASSOC_ACCEPT 3u
#define SESSION_WIRE_GRANT 4u
#define SESSION_WIRE_CLOSE 5u
#define SESSION_WIRE_RETURN 6u
#define SESSION_WIRE_BEACON_SIZE 16u
#define SESSION_WIRE_CONNECTION_SIZE 16u /* association, turn and close messages */
/* Association ids are 24 bits, drawn from the engine's seeded generator. */
#define SESSION_ASSOCIATION_MASK 0xFFFFFFu

#define SESSION_BEACON_FLAG_ACCEPTING 0x01u
#define SESSION_BEACON_FLAG_SEEKING 0x02u
#define SESSION_BEACON_SECURITY_SHIFT 2u
#define SESSION_BEACON_SECURITY_MASK 0x1Cu

/* A granted turn's lease travels in units of this many ticks. */
#define SESSION_WIRE_LEASE_UNIT 256u
/* RETURN flags. */
#define SESSION_RETURN_PENDING 0x01u /* the responder has something to send */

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
    uint8_t type;     /* SESSION_WIRE_ASSOC_REQUEST or _ACCEPT */
    uint8_t security; /* required security mechanism; 0 = none */
    uint32_t sender;
    uint32_t target;
    uint32_t association; /* 24 bits, chosen by the requester; never 0 */
    /* Turn timing, in SESSION_WIRE_LEASE_UNIT ticks, never 0. REQUEST: the
     * requester's longest turn lease (what it lends if it leads). ACCEPT: the
     * responder's return time (the shortest lease it can hand a turn back in). */
    uint8_t timing;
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

#endif /* CYRINX_SESSION_WIRE_H */
