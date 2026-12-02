/* Session control-message wire format, version 1. See cyrinx_session_wire.h. */
#include "cyrinx_session_wire.h"

#include <string.h>

uint16_t session_crc16(const uint8_t *data, size_t length) {
    uint16_t crc = 0xFFFFu;
    for (size_t i = 0; i < length; i++) {
        crc ^= (uint16_t)((uint16_t)data[i] << 8);
        for (int bit = 0; bit < 8; bit++) {
            crc = (crc & 0x8000u) ? (uint16_t)((crc << 1) ^ 0x1021u) : (uint16_t)(crc << 1);
        }
    }
    return crc;
}

static void put16(uint8_t *out, uint16_t value) {
    out[0] = (uint8_t)(value >> 8);
    out[1] = (uint8_t)value;
}

static uint16_t get16(const uint8_t *in) {
    return (uint16_t)((in[0] << 8) | in[1]);
}

/* Beacon, 16 bytes:
 *   0  version (high nibble) | type 1 (low nibble)
 *   1  supported wire versions: min (high nibble) | max (low nibble)
 *   2  service id, u16
 *   4  sender's ephemeral wire id, u32
 *   8  role nonce, u16
 *  10  capability hash, u16
 *  12  flags: bit 0 accepting, bit 1 seeking, bits 2-4 security mechanism
 *  13  seek target: low byte of the sought peer's wire id
 *  14  CRC-16 of bytes 0..13 */
void session_beacon_encode(const session_beacon_t *beacon, uint8_t *out) {
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_BEACON);
    out[1] = (uint8_t)((beacon->version_min << 4) | (beacon->version_max & 0x0Fu));
    put16(out + 2, beacon->service);
    put16(out + 4, (uint16_t)(beacon->sender >> 16));
    put16(out + 6, (uint16_t)beacon->sender);
    put16(out + 8, beacon->nonce);
    put16(out + 10, beacon->caps_hash);
    out[12] = beacon->flags;
    out[13] = beacon->seek_byte;
    put16(out + 14, session_crc16(out, 14));
}

bool session_beacon_decode(const uint8_t *data, size_t length, session_beacon_t *out) {
    if (data == NULL || length != SESSION_WIRE_BEACON_SIZE ||
        data[0] != ((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_BEACON) ||
        get16(data + 14) != session_crc16(data, 14)) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    out->version_min = (uint8_t)(data[1] >> 4);
    out->version_max = (uint8_t)(data[1] & 0x0Fu);
    out->service = get16(data + 2);
    out->sender = ((uint32_t)get16(data + 4) << 16) | get16(data + 6);
    out->nonce = get16(data + 8);
    out->caps_hash = get16(data + 10);
    out->flags = data[12];
    out->seek_byte = data[13];
    return out->version_min != 0 && out->version_min <= out->version_max && out->sender != 0;
}
