/* Session control-message wire format, version 1 (internal). Layouts are
 * documented in docs/SESSION_ENGINE.md; multi-byte fields are big-endian and
 * every message ends with a CRC-16/CCITT-FALSE of the bytes before it. */
#ifndef CYRINX_SESSION_WIRE_H
#define CYRINX_SESSION_WIRE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define SESSION_WIRE_VERSION 1u
#define SESSION_WIRE_BEACON 1u
#define SESSION_WIRE_BEACON_SIZE 16u

#define SESSION_BEACON_FLAG_ACCEPTING 0x01u
#define SESSION_BEACON_FLAG_SEEKING 0x02u
#define SESSION_BEACON_SECURITY_SHIFT 2u
#define SESSION_BEACON_SECURITY_MASK 0x1Cu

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

uint16_t session_crc16(const uint8_t *data, size_t length);
/* Writes SESSION_WIRE_BEACON_SIZE bytes. */
void session_beacon_encode(const session_beacon_t *beacon, uint8_t *out);
/* False for anything but a well-formed version-1 beacon with a valid CRC. */
bool session_beacon_decode(const uint8_t *data, size_t length, session_beacon_t *out);

#endif /* CYRINX_SESSION_WIRE_H */
