package com.dweekly.cyrinx.chat

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

/** A picture's random 128-bit id, chosen by its sender; it stays the same when parts are sent again. */
data class ChatPictureId(val hex: String) {
    constructor(bytes: ByteArray) : this(bytes.toHexString())

    val bytes: ByteArray get() = hex.hexToByteArray()
}

/** A small picture, ready to send or fully received: a baseline JPEG that passes [ChatJpeg.check].
 * The twin of Swift's `ChatPicture`. The arrays are not copied: callers do not change them. */
class ChatPicture(
    val id: ChatPictureId,
    /** SHA-256 of [data]. */
    val digest: ByteArray,
    val width: Int,
    val height: Int,
    val data: ByteArray,
) {
    companion object {
        const val ID_LENGTH: Int = 16
        const val DIGEST_LENGTH: Int = 32

        /** The largest picture, in bytes. */
        const val MAX_LENGTH: Int = 65_536

        /** The largest width and height, in pixels. */
        const val MAX_SIDE: Int = 1024
    }
}

/** One piece of a picture: the body of an envelope of kind `0x03` (../../../ENVELOPE.md section 12). */
class ChatPicturePart(
    val pictureId: ChatPictureId,
    val digest: ByteArray,
    val totalLength: Int,
    val offset: Int,
    val width: Int,
    val height: Int,
    val data: ByteArray,
) {
    private val isValid: Boolean
        get() =
            pictureId.hex.length == 2 * ChatPicture.ID_LENGTH && digest.size == ChatPicture.DIGEST_LENGTH &&
                totalLength in 1..ChatPicture.MAX_LENGTH && offset in 0 until totalLength &&
                width in 1..ChatPicture.MAX_SIDE && height in 1..ChatPicture.MAX_SIDE &&
                data.size in 1..MAX_DATA_LENGTH && data.size <= totalLength - offset &&
                (data.size >= MIN_DATA_LENGTH || data.size == totalLength - offset)

    fun encoded(): ByteArray {
        if (!isValid) throw ChatEnvelopeError.Malformed("picture part field out of range")
        return ByteBuffer.allocate(HEADER_LENGTH + data.size)
            .put(pictureId.bytes).put(digest).putInt(totalLength).putInt(offset).put(FORMAT_JPEG)
            .putShort(width.toShort()).putShort(height.toShort()).put(data)
            .array()
    }

    override fun equals(other: Any?): Boolean =
        other is ChatPicturePart && pictureId == other.pictureId && digest.contentEquals(other.digest) &&
            totalLength == other.totalLength && offset == other.offset && width == other.width &&
            height == other.height && data.contentEquals(other.data)

    override fun hashCode(): Int = 31 * pictureId.hashCode() + offset

    override fun toString(): String = "ChatPicturePart(offset=$offset, length=${data.size}, total=$totalLength)"

    companion object {
        /** Picture id 16, digest 32, total 4, offset 4, format 1, width 2, height 2. */
        const val HEADER_LENGTH: Int = 61
        const val MAX_DATA_LENGTH: Int = 32_000

        /** Every part but the last carries at least this much, so a picture has at most 64 parts. */
        const val MIN_DATA_LENGTH: Int = 1024

        /** The only `format` value: a baseline JPEG. */
        private const val FORMAT_JPEG: Byte = 1

        fun decode(body: ByteArray): ChatPicturePart {
            if (body.size < HEADER_LENGTH) throw ChatEnvelopeError.Truncated("picture part header cut short")
            val buffer = ByteBuffer.wrap(body)
            val id = ByteArray(ChatPicture.ID_LENGTH).also { buffer.get(it) }
            val digest = ByteArray(ChatPicture.DIGEST_LENGTH).also { buffer.get(it) }
            // A total or an offset of 2^31 or more reads as negative, which `isValid` refuses.
            val total = buffer.getInt()
            val offset = buffer.getInt()
            if (buffer.get() != FORMAT_JPEG) throw ChatEnvelopeError.Malformed("unknown picture format")
            val width = buffer.getShort().toInt() and 0xFFFF
            val height = buffer.getShort().toInt() and 0xFFFF
            val data = ByteArray(buffer.remaining()).also { buffer.get(it) }
            val part = ChatPicturePart(ChatPictureId(id), digest, total, offset, width, height, data)
            if (!part.isValid) throw ChatEnvelopeError.Malformed("picture part field out of range")
            return part
        }
    }
}

/** What the receiving app has kept of a picture: the body of an envelope of kind `0x04`
 * (ENVELOPE.md section 13). The link's receipt says only that bytes arrived; this says what became
 * of them. */
data class ChatPictureStatus(val pictureId: ChatPictureId, val state: State, val held: Int) {
    enum class State(val wireByte: Int) {
        /** Bytes `0 until held` are kept; send from there. */
        HOLDING(1),

        /** The whole picture arrived, matched its digest and could be shown. */
        COMPLETE(2),

        /** The picture was thrown away; do not send it again. */
        REFUSED(3),
    }

    /** A picture that is complete has bytes, and one that was refused has none left. */
    private val isValid: Boolean
        get() =
            pictureId.hex.length == 2 * ChatPicture.ID_LENGTH &&
                when (state) {
                    State.HOLDING -> held in 0..ChatPicture.MAX_LENGTH
                    State.COMPLETE -> held in 1..ChatPicture.MAX_LENGTH
                    State.REFUSED -> held == 0
                }

    fun encoded(): ByteArray {
        if (!isValid) throw ChatEnvelopeError.Malformed("picture status field out of range")
        return ByteBuffer.allocate(ENCODED_LENGTH).put(pictureId.bytes).put(state.wireByte.toByte()).putInt(held).array()
    }

    companion object {
        const val ENCODED_LENGTH: Int = 21

        fun decode(body: ByteArray): ChatPictureStatus {
            if (body.size < ENCODED_LENGTH) throw ChatEnvelopeError.Truncated("picture status cut short")
            val state = State.entries.firstOrNull { it.wireByte == body[ChatPicture.ID_LENGTH].toInt() }
            val held = ByteBuffer.wrap(body).getInt(ChatPicture.ID_LENGTH + 1)
            if (body.size != ENCODED_LENGTH || state == null) {
                throw ChatEnvelopeError.Malformed("picture status field out of range")
            }
            val status = ChatPictureStatus(ChatPictureId(body.copyOf(ChatPicture.ID_LENGTH)), state, held)
            if (!status.isValid) throw ChatEnvelopeError.Malformed("picture status field out of range")
            return status
        }
    }
}

/** The app's own check of a received JPEG, before any system decoder sees it (ENVELOPE.md section 12).
 * It accepts only the plain form this app sends: one baseline frame, one scan, no metadata. */
object ChatJpeg {
    data class Size(val width: Int, val height: Int)

    private class Frame(val size: Size, val components: List<Int>)

    /** The picture's size in pixels, or null when the bytes are anything but that plain form. */
    fun check(bytes: ByteArray): Size? {
        fun at(index: Int) = bytes[index].toInt() and 0xFF
        if (bytes.size < 4 || at(0) != 0xFF || at(1) != 0xD8) return null
        var position = 2
        var frame: Frame? = null
        while (true) {
            if (bytes.size - position < 4 || at(position) != 0xFF) return null
            val marker = at(position + 1)
            val length = (at(position + 2) shl 8) or at(position + 3)
            if (length < 2 || bytes.size - position - 2 < length) return null
            val segment = IntArray(length - 2) { at(position + 4 + it) }
            position += 2 + length
            when (marker) {
                0xDB -> if (!areQuantizationTables(segment)) return null
                0xC4 -> if (!areHuffmanTables(segment)) return null
                0xDD -> if (segment.size != 2) return null // DRI, one number
                0xC0 -> { // SOF0
                    if (frame != null) return null
                    frame = frame(segment) ?: return null
                }
                0xDA -> { // SOS
                    val known = frame ?: return null
                    return known.size.takeIf { isWholeScan(segment, known.components) && entropyEndsFile(bytes, position) }
                }
                else -> return null
            }
        }
    }

    /** [bytes] without its application segments and comments, which can hold a place, a time or a name.
     * Null when what is left is not the plain form [check] accepts. */
    fun stripped(bytes: ByteArray): ByteArray? {
        fun at(index: Int) = bytes[index].toInt() and 0xFF
        if (bytes.size < 4) return null
        val out = ByteArrayOutputStream()
        out.write(bytes, 0, 2)
        var position = 2
        while (bytes.size - position >= 4 && at(position) == 0xFF) {
            val marker = at(position + 1)
            val end = position + 2 + ((at(position + 2) shl 8) or at(position + 3))
            if (marker == 0xDA || end > bytes.size) break
            if (marker !in 0xE0..0xEF && marker != 0xFE) out.write(bytes, position, end - position)
            position = end
        }
        out.write(bytes, position, bytes.size - position)
        return out.toByteArray().takeIf { check(it) != null }
    }

    private fun frame(s: IntArray): Frame? {
        if (s.size < 6 || s[0] != 8 || (s[5] != 1 && s[5] != 3) || s.size != 6 + 3 * s[5]) return null
        val size = Size(width = (s[3] shl 8) or s[4], height = (s[1] shl 8) or s[2])
        if (size.width !in 1..ChatPicture.MAX_SIDE || size.height !in 1..ChatPicture.MAX_SIDE) return null
        val ids = List(s[5]) { s[6 + 3 * it] }
        val samplingIsPlain = (0 until s[5]).all { (s[7 + 3 * it] shr 4) in 1..2 && (s[7 + 3 * it] and 0x0F) in 1..2 && s[8 + 3 * it] <= 3 }
        return if (samplingIsPlain && ids.toSet().size == ids.size) Frame(size, ids) else null
    }

    /** One or more 8-bit tables of 64 values, each after its number. */
    private fun areQuantizationTables(s: IntArray): Boolean =
        s.isNotEmpty() && s.size % 65 == 0 && (s.indices step 65).all { start -> s[start] <= 3 && (start + 1..start + 64).none { s[it] == 0 } }

    /** One or more baseline tables: class and number, how many codes there are of each length, and a value
     * for each code. The codes must leave room, because the one of all ones is reserved. */
    private fun areHuffmanTables(s: IntArray): Boolean {
        var position = 0
        do {
            if (s.size - position < 17 || s[position] shr 4 > 1 || s[position] and 0x0F > 1) return false
            var codes = 0
            var room = 1
            for (index in position + 1..position + 16) {
                codes += s[index]
                room = 2 * room - s[index]
                if (room <= 0) return false
            }
            position += 17 + codes
            if (codes !in 1..256 || position > s.size) return false
        } while (position < s.size)
        return true
    }

    /** One scan with every component of the frame, in order, over the full baseline spectrum. */
    private fun isWholeScan(s: IntArray, components: List<Int>): Boolean {
        val count = components.size
        return s.size == 4 + 2 * count && s[0] == count && components.indices.all { s[1 + 2 * it] == components[it] && s[2 + 2 * it] and 0xEE == 0 } &&
            s[1 + 2 * count] == 0 && s[2 + 2 * count] == 63 && s[3 + 2 * count] == 0
    }

    /** Entropy-coded data with only stuffed bytes and restart markers, then the end marker as the last
     * two bytes of the file. */
    private fun entropyEndsFile(bytes: ByteArray, start: Int): Boolean {
        var position = start
        while (position < bytes.size) {
            if (bytes[position] != 0xFF.toByte()) {
                position += 1
                continue
            }
            if (position + 1 >= bytes.size) return false
            val next = bytes[position + 1].toInt() and 0xFF
            if (next == 0xD9) return position > start && position + 2 == bytes.size
            if (next != 0 && next !in 0xD0..0xD7) return false
            position += 2
        }
        return false
    }
}
