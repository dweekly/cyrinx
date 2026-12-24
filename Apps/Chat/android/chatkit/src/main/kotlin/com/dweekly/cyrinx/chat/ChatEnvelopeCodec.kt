package com.dweekly.cyrinx.chat

/**
 * Envelope v1 strict codec, big-endian, sequential parse. Byte-layout, error
 * taxonomy, and the "canonical encoding" round-trip guarantee are pinned in
 * ../../../ENVELOPE.md; this object is the Kotlin realization checked against
 * ../../../fixtures/chat-envelope-golden.json, not against the Swift
 * codec directly (per ENVELOPE.md's opening paragraph).
 */
object ChatEnvelopeCodec {
    /** Only defined envelope version. ../../../ENVELOPE.md section 1.1. */
    const val VERSION: Int = 1

    /** Length in bytes of both `messageId` and `replyToId`. ../../../ENVELOPE.md
     * section 1.1/1.2. */
    const val ID_LEN: Int = 16

    /** Inclusive lower bound of `senderIdLen`. ../../../ENVELOPE.md section 1.2. */
    const val MIN_SENDER_ID_LEN: Int = 1

    /** Inclusive upper bound of `senderIdLen`. ../../../ENVELOPE.md section 1.2. */
    const val MAX_SENDER_ID_LEN: Int = 32

    /** Length in bytes of the `sequence` field (`u64`, big-endian).
     * ../../../ENVELOPE.md section 1.2, the C3-28 sequence amendment. */
    const val SEQUENCE_LEN: Int = 8

    /** Inclusive upper bound of a text's `bodyLen`; [ChatEnvelopeKind.maxBodyLength] has every
     * kind's. ../../../ENVELOPE.md section 1.2. */
    const val MAX_BODY_LEN: Int = 2048

    /** `flags` bit0 marks `replyToId` presence; bits 1-7 are undefined in v1 and
     * must be zero. ../../../ENVELOPE.md section 1.1. */
    private const val FLAG_REPLY_TO_PRESENT: Int = 0x01
    private const val FLAG_DEFINED_BITS_MASK: Int = FLAG_REPLY_TO_PRESENT

    /** 3 (version+kind+flags) + 16 (messageId) + 16 (replyToId) + 1 (senderIdLen)
     * + 32 (max senderId) + 8 (sequence) + 2 (bodyLen) + 2048 (max body) = 2126,
     * the concrete instance the `body_max_2048` golden vector hand-verifies.
     * ../../../ENVELOPE.md section 4. */
    const val MAX_ENVELOPE_LEN: Int = 3 + ID_LEN + ID_LEN + 1 + MAX_SENDER_ID_LEN + SEQUENCE_LEN + 2 + MAX_BODY_LEN

    /** The largest encoded envelope of any kind: a picture part. */
    const val MAX_ANY_ENVELOPE_LEN: Int =
        MAX_ENVELOPE_LEN - MAX_BODY_LEN + ChatPicturePart.HEADER_LENGTH + ChatPicturePart.MAX_DATA_LENGTH

    /**
     * Decodes one envelope from `data`, per the 11-step strict sequential parse
     * order in ../../../ENVELOPE.md section 2. Throws the matching
     * [ChatEnvelopeError] on the first violation; never partially recovers.
     */
    fun decode(data: ByteArray): ChatEnvelope {
        var offset = 0

        fun takeByte(field: String): Int {
            if (offset >= data.size) throw ChatEnvelopeError.Truncated("buffer ended while reading $field")
            return data[offset++].toInt() and 0xFF
        }

        fun takeBytes(n: Int, field: String): ByteArray {
            if (offset + n > data.size) {
                throw ChatEnvelopeError.Truncated("buffer ended while reading $field ($n bytes)")
            }
            val out = data.copyOfRange(offset, offset + n)
            offset += n
            return out
        }

        // Step 1: version.
        val version = takeByte("version")
        if (version != VERSION) throw ChatEnvelopeError.UnknownVersion(version)

        // Step 2: kind.
        val kindByte = takeByte("kind")
        val kind = ChatEnvelopeKind.fromWireByte(kindByte) ?: throw ChatEnvelopeError.UnknownKind(kindByte)

        // Step 3: flags.
        val flags = takeByte("flags")
        if (flags and FLAG_DEFINED_BITS_MASK.inv() != 0) {
            throw ChatEnvelopeError.Malformed("flags byte 0x${flags.toString(16)} sets undefined bits")
        }
        val hasReplyTo = (flags and FLAG_REPLY_TO_PRESENT) != 0

        // Step 4: messageId.
        val messageId = takeBytes(ID_LEN, "messageId")

        // Step 5: replyToId, iff flags bit0 set.
        val replyToId = if (hasReplyTo) takeBytes(ID_LEN, "replyToId") else null

        // Step 6: senderIdLen, range-checked BEFORE reading senderId bytes (see
        // ENVELOPE.md section 2 step 6's non-obvious rule: senderIdLen=33 with zero
        // trailing bytes is malformed, not truncated).
        val senderIdLen = takeByte("senderIdLen")
        if (senderIdLen < MIN_SENDER_ID_LEN || senderIdLen > MAX_SENDER_ID_LEN) {
            throw ChatEnvelopeError.Malformed(
                "senderIdLen $senderIdLen outside $MIN_SENDER_ID_LEN..$MAX_SENDER_ID_LEN",
            )
        }

        // Step 7: senderId.
        val senderId = takeBytes(senderIdLen, "senderId")

        // Step 8: sequence (u64 big-endian), range-checked immediately after being
        // fully read (ENVELOPE.md section 2 step 8): sequence == 0 -> malformed,
        // before parsing advances to bodyLen. Not a length prefix -- no further
        // bytes depend on its value -- but checked under the same
        // immediate-range-check discipline as senderIdLen/bodyLen.
        val sequenceBytes = takeBytes(SEQUENCE_LEN, "sequence")
        var sequence = 0L
        for (b in sequenceBytes) sequence = (sequence shl 8) or (b.toLong() and 0xFF)
        if (sequence == 0L) throw ChatEnvelopeError.Malformed("sequence must be nonzero")

        // Step 9: bodyLen (u16 big-endian), range-checked before reading body bytes
        // (same reasoning as step 6).
        val bodyLenHi = takeByte("bodyLen")
        val bodyLenLo = takeByte("bodyLen")
        val bodyLen = (bodyLenHi shl 8) or bodyLenLo
        if (bodyLen > kind.maxBodyLength) throw ChatEnvelopeError.OversizeBody(bodyLen)

        // Step 10: body bytes.
        val bodyBytes = takeBytes(bodyLen, "body")

        // Step 11: the body by kind (strict UTF-8 for a text, section 11 for a contact card).
        val content = ChatContent.decode(kind, bodyBytes)

        // Step 12: no trailing bytes.
        if (offset != data.size) {
            val trailing = data.size - offset
            throw ChatEnvelopeError.Malformed("$trailing trailing byte(s) after a complete envelope")
        }

        return ChatEnvelope(version, messageId, replyToId, senderId, sequence, content)
    }

    /**
     * Encodes `envelope` to its unique canonical byte form. Throws the matching
     * [ChatEnvelopeError] if any bound is violated; per ../../../ENVELOPE.md
     * section 3, an encoder only ever needs to guard `unknownVersion`,
     * `unknownKind` (impossible here: the kind is a closed enum), `malformed` (bad
     * ID/senderId lengths, zero sequence, a refused contact field), `oversizeBody`,
     * and `invalidUtf8` -- `truncated` and trailing-byte
     * `malformed` only arise when parsing an externally supplied buffer.
     */
    fun encode(envelope: ChatEnvelope): ByteArray {
        if (envelope.version != VERSION) throw ChatEnvelopeError.UnknownVersion(envelope.version)
        if (envelope.messageId.size != ID_LEN) {
            val actual = envelope.messageId.size
            throw ChatEnvelopeError.Malformed("messageId must be exactly $ID_LEN bytes, got $actual")
        }
        envelope.replyToId?.let {
            if (it.size != ID_LEN) {
                throw ChatEnvelopeError.Malformed("replyToId must be exactly $ID_LEN bytes, got ${it.size}")
            }
        }
        val senderIdLen = envelope.senderId.size
        if (senderIdLen < MIN_SENDER_ID_LEN || senderIdLen > MAX_SENDER_ID_LEN) {
            throw ChatEnvelopeError.Malformed(
                "senderIdLen $senderIdLen outside $MIN_SENDER_ID_LEN..$MAX_SENDER_ID_LEN",
            )
        }
        if (envelope.sequence == 0L) throw ChatEnvelopeError.Malformed("sequence must be nonzero")

        val bodyBytes = envelope.content.encodedBody()

        val flags = if (envelope.replyToId != null) FLAG_REPLY_TO_PRESENT else 0
        val out = ByteArray(3 + ID_LEN + ID_LEN + 1 + MAX_SENDER_ID_LEN + SEQUENCE_LEN + 2 + bodyBytes.size)
        var offset = 0

        fun putByte(v: Int) {
            out[offset++] = v.toByte()
        }

        fun putBytes(bytes: ByteArray) {
            System.arraycopy(bytes, 0, out, offset, bytes.size)
            offset += bytes.size
        }

        putByte(VERSION)
        putByte(envelope.kind.wireByte)
        putByte(flags)
        putBytes(envelope.messageId)
        envelope.replyToId?.let { putBytes(it) }
        putByte(senderIdLen)
        putBytes(envelope.senderId)
        putBytes(envelope.sequence.toBigEndianBytes())
        putByte((bodyBytes.size shr 8) and 0xFF)
        putByte(bodyBytes.size and 0xFF)
        putBytes(bodyBytes)

        return out.copyOfRange(0, offset)
    }
}
