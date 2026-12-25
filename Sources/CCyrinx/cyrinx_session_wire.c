/* Session control-message wire format, version 1. See cyrinx_session_wire.h. */
#include "cyrinx_session_wire.h"

#include <string.h>

#include "cyrinx/cyrinx_base.h"

static uint16_t crc16_update(uint16_t crc, const uint8_t *data, size_t length) {
    for (size_t i = 0; i < length; i++) {
        crc ^= (uint16_t)((uint16_t)data[i] << 8);
        for (int bit = 0; bit < 8; bit++) {
            crc = (crc & 0x8000u) ? (uint16_t)((crc << 1) ^ 0x1021u) : (uint16_t)(crc << 1);
        }
    }
    return crc;
}

uint16_t session_crc16(const uint8_t *data, size_t length) {
    return crc16_update(0xFFFFu, data, length);
}

/* Connection messages: the CRC also covers the 16-bit service id, which is
 * not sent, so a message for another service fails its CRC. */
static uint16_t service_crc16(uint16_t service, const uint8_t *data, size_t length) {
    uint8_t prefix[2] = {(uint8_t)(service >> 8), (uint8_t)service};
    return crc16_update(crc16_update(0xFFFFu, prefix, 2), data, length);
}

static void put16(uint8_t *out, uint16_t value) {
    out[0] = (uint8_t)(value >> 8);
    out[1] = (uint8_t)value;
}

static uint16_t get16(const uint8_t *in) {
    return (uint16_t)((in[0] << 8) | in[1]);
}

/* Beacon, 16 bytes:
 *   0  beacon format 1 (high nibble) | type 1 (low nibble)
 *   1  supported wire versions: min (high nibble) | max (low nibble)
 *   2  service id, u16
 *   4  sender's ephemeral wire id, u32
 *   8  role nonce, u16
 *  10  capability hash, u16
 *  12  flags: bit 0 accepting, bit 1 seeking, bits 2-4 security mechanism
 *  13  seek target: low byte of the sought peer's wire id
 *  14  CRC-16 of bytes 0..13 */
void session_beacon_encode(const session_beacon_t *beacon, uint8_t *out) {
    out[0] = (uint8_t)((SESSION_BEACON_FORMAT << 4) | SESSION_WIRE_BEACON);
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
        data[0] != ((SESSION_BEACON_FORMAT << 4) | SESSION_WIRE_BEACON) ||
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

static void put32(uint8_t *out, uint32_t value) {
    put16(out, (uint16_t)(value >> 16));
    put16(out + 2, (uint16_t)value);
}

static uint32_t get32(const uint8_t *in) {
    return ((uint32_t)get16(in) << 16) | get16(in + 2);
}

uint8_t session_wire_type(const uint8_t *data, size_t length) {
    if (data == NULL || length < 3 || (data[0] >> 4) != SESSION_WIRE_VERSION ||
        get16(data + length - 2) != session_crc16(data, length - 2)) {
        return 0;
    }
    return (uint8_t)(data[0] & 0x0Fu);
}

static void put24(uint8_t *out, uint32_t value) {
    out[0] = (uint8_t)(value >> 16);
    put16(out + 1, (uint16_t)value);
}

static uint32_t get24(const uint8_t *in) {
    return ((uint32_t)in[0] << 16) | get16(in + 1);
}

static bool connection_header(const uint8_t *data, size_t length, uint16_t service, uint8_t *type) {
    if (data == NULL || length != SESSION_WIRE_CONNECTION_SIZE || (data[0] >> 4) != SESSION_WIRE_VERSION ||
        get16(data + 14) != service_crc16(service, data, 14)) {
        return false;
    }
    *type = (uint8_t)(data[0] & 0x0Fu);
    return true;
}

/* Association request or acceptance, 16 bytes, beacon class:
 *   0  version | type (2 request, 3 accept)
 *   1  bit 7: the sender requires security; bit 6: it also reads the short
 *      bulk frame; bit 5: SESSION_WIRE_ASSOC_DENSE; bits 0-4: the request's
 *      number in its attempt, 1 to 32 (32 travels as 0), or in an acceptance
 *      the number it answers
 *   2  sender's wire id, u32
 *   6  target's wire id, u32 (never the sender's)
 *  10  association id, u24 (never 0): drawn by the requester, repeated by the acceptance
 *  13  turn timing in units of 256 ticks (never 0): a request carries the
 *      requester's longest turn lease, an acceptance the responder's return
 *      time (the shortest lease it can hand a turn back in)
 *  14  CRC-16 of the service id (u16, not sent) then bytes 0..13 */
void session_assoc_encode(const session_assoc_t *assoc, uint16_t service, uint8_t *out) {
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | (assoc->type & 0x0Fu));
    out[1] = (uint8_t)((assoc->security ? SESSION_WIRE_ASSOC_SECURITY : 0u) |
                       (assoc->reads_short ? SESSION_WIRE_ASSOC_SHORT : 0u) |
                       (assoc->dense ? SESSION_WIRE_ASSOC_DENSE : 0u) |
                       assoc->number % SESSION_WIRE_MAX_REQUESTS); /* 32 travels as 0 */
    put32(out + 2, assoc->sender);
    put32(out + 6, assoc->target);
    put24(out + 10, assoc->association);
    out[13] = assoc->timing;
    put16(out + 14, service_crc16(service, out, 14));
}

bool session_assoc_decode(const uint8_t *data, size_t length, uint16_t service, session_assoc_t *out) {
    uint8_t type = 0;
    if (!connection_header(data, length, service, &type) ||
        (type != SESSION_WIRE_ASSOC_REQUEST && type != SESSION_WIRE_ASSOC_ACCEPT)) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    out->type = type;
    out->security = (data[1] & SESSION_WIRE_ASSOC_SECURITY) != 0;
    out->reads_short = (data[1] & SESSION_WIRE_ASSOC_SHORT) != 0;
    out->dense = (data[1] & SESSION_WIRE_ASSOC_DENSE) != 0;
    out->number = (uint8_t)(data[1] % SESSION_WIRE_MAX_REQUESTS);
    out->number = out->number == 0 ? (uint8_t)SESSION_WIRE_MAX_REQUESTS : out->number;
    out->sender = get32(data + 2);
    out->target = get32(data + 6);
    out->association = get24(data + 10);
    out->timing = data[13];
    /* Timing 0 is valid only in an acceptance, where it refuses the pairing. */
    return (out->timing != 0 || type == SESSION_WIRE_ASSOC_ACCEPT) && out->sender != 0 && out->target != 0 &&
           out->sender != out->target && out->association != 0;
}

/* Turn grant, turn return or close, 16 bytes, beacon class:
 *   0  version | type (4 grant, 6 return, 5 close)
 *   1  GRANT: lease in units of 256 ticks (nonzero); RETURN: flags (bit 0:
 *      the sender has more to send; others zero); CLOSE: 0
 *   2  sender's wire id, u32
 *   6  target's wire id, u32 (never the sender's)
 *  10  association id, u24 (never 0)
 *  13  GRANT: its sequence, u8 (never 0); RETURN: the sequence of the grant
 *      returned; CLOSE: 0
 *  14  CRC-16 of the service id (u16, not sent) then bytes 0..13
 * A version that negotiates a security mechanism will append its MAC before
 * the CRC (and so use the 64-byte class); this version accepts only 16 bytes. */
void session_turn_encode(const session_turn_t *turn, uint16_t service, uint8_t *out) {
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | (turn->type & 0x0Fu));
    out[1] = turn->arg;
    put32(out + 2, turn->sender);
    put32(out + 6, turn->target);
    put24(out + 10, turn->association);
    out[13] = turn->sequence;
    put16(out + 14, service_crc16(service, out, 14));
}

bool session_turn_decode(const uint8_t *data, size_t length, uint16_t service, session_turn_t *out) {
    uint8_t type = 0;
    if (!connection_header(data, length, service, &type) ||
        (type != SESSION_WIRE_GRANT && type != SESSION_WIRE_RETURN && type != SESSION_WIRE_CLOSE)) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    out->type = type;
    out->arg = data[1];
    out->sender = get32(data + 2);
    out->target = get32(data + 6);
    out->association = get24(data + 10);
    out->sequence = data[13];
    if (out->sender == 0 || out->target == 0 || out->sender == out->target || out->association == 0) {
        return false;
    }
    switch (type) {
    case SESSION_WIRE_CLOSE:
        return out->arg == 0 && out->sequence == 0;
    case SESSION_WIRE_GRANT:
        return out->arg != 0 && out->sequence != 0;
    default:
        return (out->arg & ~(SESSION_RETURN_PENDING | SESSION_RETURN_SHORT)) == 0 &&
               out->arg != SESSION_RETURN_SHORT && out->sequence != 0;
    }
}

/* Message announcement, 16 bytes, beacon class (C3-19):
 *   0  version | type 7
 *   1  association id, u24 (never 0)
 *   4  message id, u16 (never 0)
 *   6  bit 23: reliable (a receipt is required); bits 0-22: message length in
 *      bytes (never 0)
 *   9  segment bytes, u8 (never 0): every segment but the last is this long
 *  10  the first four bytes of the SHA-256 of the whole message
 *  14  CRC-16 of the service id (u16, not sent) then bytes 0..13 */
void session_announce_encode(const session_announce_t *announce, uint16_t service, uint8_t *out) {
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_ANNOUNCE);
    put24(out + 1, announce->association);
    put16(out + 4, announce->message_id);
    put24(out + 6, (announce->length & SESSION_ANNOUNCE_LENGTH_MASK) |
                       (announce->reliable ? SESSION_ANNOUNCE_RELIABLE : 0u));
    out[9] = announce->segment_bytes;
    memcpy(out + 10, announce->digest, 4);
    put16(out + 14, service_crc16(service, out, 14));
}

bool session_announce_decode(const uint8_t *data, size_t length, uint16_t service, session_announce_t *out) {
    uint8_t type = 0;
    if (!connection_header(data, length, service, &type) || type != SESSION_WIRE_ANNOUNCE) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    out->association = get24(data + 1);
    out->message_id = get16(data + 4);
    uint32_t field = get24(data + 6);
    out->reliable = (field & SESSION_ANNOUNCE_RELIABLE) != 0;
    out->length = field & SESSION_ANNOUNCE_LENGTH_MASK;
    out->segment_bytes = data[9];
    memcpy(out->digest, data + 10, 4);
    return out->association != 0 && (out->message_id & 0x7FFFu) != 0 && out->length != 0 &&
           out->segment_bytes != 0;
}

/* Data block header, 8 bytes, at the start of every block of a bulk frame;
 * the bulk layer's per-block CRC covers it, so it carries no CRC of its own:
 *   0  version | type 9 (data) or 10 (fill: the rest of the block is filler)
 *   1  association id, u24 (never 0)
 *   4  message id, u16 (never 0)
 *   6  segment index, u16
 * The segment follows; its length is implied by the announcement (every
 * segment but the last fills the block). The rest of the block is filler. */
void session_block_encode(const session_block_t *block, uint8_t *out) {
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_DATA);
    put24(out + 1, block->association);
    put16(out + 4, block->message_id);
    put16(out + 6, block->index);
}

uint8_t session_block_decode(const uint8_t *data, session_block_t *out) {
    if (data[0] == ((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_FILL)) {
        return SESSION_WIRE_FILL;
    }
    if (data[0] != ((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_DATA) &&
        data[0] != ((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_LAST)) {
        return 0;
    }
    out->association = get24(data + 1);
    out->message_id = get16(data + 4);
    out->index = get16(data + 6);
    return out->association != 0 && out->message_id != 0 ? SESSION_WIRE_DATA : 0;
}

/* Short text, 11 to 248 bytes, capability, text or long-text class: a message whole, in
 * place of an announcement and its one data frame:
 *   0  version | type 11
 *   1  association id, u24 (never 0)
 *   4  message id, u16 (low 15 bits never 0)
 *   6  flags: bit 0 reliable; others zero
 *   7  message length in bytes, u8 (never 0): exactly what is left
 *   8  the message
 *   8 + n  CRC-16 of the service id (u16, not sent) then every byte before it
 * The control bearer adds its own CRC-32, so no digest is sent. */
size_t session_text_encode(const session_announce_t *announce, const uint8_t *message, uint16_t service,
                           uint8_t *out) {
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_TEXT);
    put24(out + 1, announce->association);
    put16(out + 4, announce->message_id);
    out[6] = announce->reliable ? 1u : 0u;
    out[7] = (uint8_t)announce->length;
    memcpy(out + SESSION_WIRE_TEXT_HEADER, message, announce->length);
    size_t end = SESSION_WIRE_TEXT_HEADER + (size_t)announce->length;
    put16(out + end, service_crc16(service, out, end));
    return end + 2u;
}

bool session_text_decode(const uint8_t *data, size_t length, uint16_t service, session_announce_t *announce) {
    if (data == NULL || length <= SESSION_WIRE_TEXT_OVERHEAD ||
        data[0] != ((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_TEXT) || (data[6] & ~1u) != 0 ||
        length != SESSION_WIRE_TEXT_OVERHEAD + (size_t)data[7] ||
        get16(data + length - 2) != service_crc16(service, data, length - 2)) {
        return false;
    }
    uint8_t digest[32];
    memset(announce, 0, sizeof(*announce));
    announce->association = get24(data + 1);
    announce->message_id = get16(data + 4);
    announce->reliable = data[6] != 0;
    announce->length = data[7];
    announce->segment_bytes = data[7];
    cyrinx_sha256(data + SESSION_WIRE_TEXT_HEADER, announce->length, digest);
    memcpy(announce->digest, digest, 4);
    return announce->association != 0 && (announce->message_id & 0x7FFFu) != 0;
}

/* Bundle, 30 to 248 bytes, capability, text or long-text class: messages that
 * would otherwise follow one another in this turn, each unchanged:
 *   0  version | type 12
 *   1  length of the first message, u8, then its bytes; the others likewise
 * Every message has its own CRC, so the bundle has none. */
static uint32_t bundle_rank(const uint8_t *part) {
    if (part[0] >> 4 != SESSION_WIRE_VERSION) {
        return 0;
    }
    switch (part[0] & 0x0Fu) {
    case SESSION_WIRE_ACK:
        return 1;
    case SESSION_WIRE_TEXT:
        return 2;
    case SESSION_WIRE_GRANT:
    case SESSION_WIRE_RETURN:
        return 3;
    default:
        return 0;
    }
}

uint32_t session_bundle_decode(const uint8_t *data, size_t length,
                               session_part_t parts[SESSION_BUNDLE_PARTS]) {
    if (data == NULL || length == 0 || data[0] != ((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_BUNDLE)) {
        return 0;
    }
    uint32_t count = 0;
    uint32_t last = 0;
    for (size_t at = 1; at < length;) {
        size_t size = data[at];
        if (size == 0 || size > length - at - 1u) {
            return 0;
        }
        uint32_t rank = bundle_rank(data + at + 1u);
        if (rank <= last) {
            return 0; /* nothing twice, so never more than three */
        }
        last = rank;
        parts[count].data = data + at + 1u;
        parts[count].length = size;
        count++;
        at += 1u + size;
    }
    return count >= 2u ? count : 0;
}

/* The tail of a data block of type 13, whose bytes would otherwise pad a message's last segment:
 *   0  length of the first message, u8, then its bytes; the second likewise
 *   n  how many bytes that was, u8: the block's last byte
 * The bulk frame checks the block, and each message has its own CRC. */
void session_tail_encode(const session_part_t *parts, uint32_t count, uint8_t *block, uint32_t block_bytes) {
    uint32_t bytes = 0;
    for (uint32_t i = 0; i < count; i++) {
        bytes += 1u + (uint32_t)parts[i].length;
    }
    uint8_t *out = block + block_bytes - 1u - bytes;
    for (uint32_t i = 0; i < count; i++) {
        *out++ = (uint8_t)parts[i].length;
        memcpy(out, parts[i].data, parts[i].length);
        out += parts[i].length;
    }
    *out = (uint8_t)bytes;
    block[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_LAST);
}

static uint32_t tail_rank(const uint8_t *part) {
    if (part[0] >> 4 != SESSION_WIRE_VERSION) {
        return 0;
    }
    switch (part[0] & 0x0Fu) {
    case SESSION_WIRE_ANNOUNCE:
        return 1;
    case SESSION_WIRE_GRANT:
    case SESSION_WIRE_RETURN:
        return 2;
    default:
        return 0;
    }
}

uint32_t session_tail_decode(const uint8_t *block, uint32_t block_bytes,
                             session_part_t parts[SESSION_TAIL_PARTS]) {
    if (block[0] != ((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_LAST)) {
        return 0;
    }
    const size_t bytes = block[block_bytes - 1u];
    if (bytes > block_bytes - 1u - SESSION_WIRE_BLOCK_HEADER) {
        return 0;
    }
    const uint8_t *data = block + block_bytes - 1u - bytes;
    uint32_t count = 0;
    uint32_t last = 0;
    for (size_t at = 0; at < bytes;) {
        const size_t size = data[at];
        if (size == 0 || size > bytes - at - 1u) {
            return 0;
        }
        const uint32_t rank = tail_rank(data + at + 1u);
        if (rank <= last) {
            return 0; /* nothing twice, so never more than two */
        }
        last = rank;
        parts[count].data = data + at + 1u;
        parts[count].length = size;
        count++;
        at += 1u + size;
    }
    return count;
}

/* Acknowledgement fragment, 13 to 64 bytes (C3-22):
 *   0  version | type 8
 *   1  association id, u24 (never 0)
 *   4  the acknowledged message's id, u16 (never 0)
 *   6  the first two bytes of its announced digest
 *   8  flags: bit 0 complete (a receipt), bit 1 refused, bit 2 cumulative
 *      (every segment below `start` is held); others zero. Complete and
 *      refused exclude each other and carry no bitmap and no cumulative bit.
 *   9  start, u16: the segment bit 0 of the bitmap describes
 *  11  bitmap, 0 to 51 bytes: bit k (least significant first) of byte j set
 *      when segment start + 8j + k is held
 *  11 + n  CRC-16 of the service id (u16, not sent) then every byte before it */
size_t session_ack_encode(const session_ack_t *ack, uint16_t service, uint8_t *out) {
    size_t bitmap =
        ack->bitmap_bytes <= SESSION_ACK_LONG_BITMAP ? ack->bitmap_bytes : SESSION_ACK_LONG_BITMAP;
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_ACK);
    put24(out + 1, ack->association);
    put16(out + 4, ack->message_id);
    out[6] = ack->digest[0];
    out[7] = ack->digest[1];
    out[8] = ack->flags;
    put16(out + 9, ack->start);
    memcpy(out + 11, ack->bitmap, bitmap);
    put16(out + 11 + bitmap, service_crc16(service, out, 11 + bitmap));
    return SESSION_WIRE_ACK_OVERHEAD + bitmap;
}

bool session_ack_decode(const uint8_t *data, size_t length, uint16_t service, session_ack_t *out) {
    if (data == NULL || length < SESSION_WIRE_ACK_OVERHEAD ||
        length > SESSION_WIRE_ACK_OVERHEAD + SESSION_ACK_LONG_BITMAP ||
        data[0] != ((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_ACK) ||
        get16(data + length - 2) != service_crc16(service, data, length - 2)) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    out->association = get24(data + 1);
    out->message_id = get16(data + 4);
    out->digest[0] = data[6];
    out->digest[1] = data[7];
    out->flags = data[8];
    out->start = get16(data + 9);
    out->bitmap_bytes = (uint8_t)(length - SESSION_WIRE_ACK_OVERHEAD);
    memcpy(out->bitmap, data + 11, out->bitmap_bytes);
    uint8_t final = out->flags & (SESSION_ACK_COMPLETE | SESSION_ACK_REFUSED);
    bool flags_valid = (out->flags & ~(SESSION_ACK_COMPLETE | SESSION_ACK_REFUSED | SESSION_ACK_CUMULATIVE |
                                       SESSION_ACK_EARLY)) == 0 &&
                       final != (SESSION_ACK_COMPLETE | SESSION_ACK_REFUSED) &&
                       (final == 0 || (out->bitmap_bytes == 0 && out->flags == final));
    return flags_valid && out->association != 0 && out->message_id != 0;
}

bool session_wire_from(const uint8_t *data, size_t length, uint32_t sender, uint32_t association) {
    session_part_t parts[SESSION_BUNDLE_PARTS];
    session_beacon_t beacon;
    if (session_beacon_decode(data, length, &beacon)) {
        return beacon.sender == sender;
    }
    if (session_bundle_decode(data, length, parts) != 0) {
        data = parts[0].data; /* all of one sender */
        length = parts[0].length;
    }
    if (length < 6u || data[0] >> 4 != SESSION_WIRE_VERSION) {
        return false;
    }
    switch (data[0] & 0x0Fu) {
    case SESSION_WIRE_ASSOC_REQUEST:
    case SESSION_WIRE_ASSOC_ACCEPT:
    case SESSION_WIRE_GRANT:
    case SESSION_WIRE_RETURN:
    case SESSION_WIRE_CLOSE:
        return get32(data + 2) == sender;
    default:
        return get24(data + 1) == association;
    }
}
