package com.dweekly.cyrinx.chat

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets
import java.util.Collections

/** What a message carries. The envelope's `kind` byte says which (../../../ENVELOPE.md section 1.1). */
sealed class ChatContent {
    abstract val kind: ChatEnvelopeKind

    /** The envelope body, checked against every limit of its kind; throws [ChatEnvelopeError]. */
    internal abstract fun encodedBody(): ByteArray

    data class Text(val text: String) : ChatContent() {
        override val kind get() = ChatEnvelopeKind.TEXT

        override fun encodedBody(): ByteArray {
            val bytes = strictUtf8(text)
            if (bytes.size > kind.maxBodyLength) throw ChatEnvelopeError.OversizeBody(bytes.size)
            return bytes
        }

        /** Peer text stays out of logs. */
        override fun toString(): String = "Text(length=${text.length})"
    }

    data class Contact(val contact: ChatContact) : ChatContent() {
        override val kind get() = ChatEnvelopeKind.CONTACT

        override fun encodedBody(): ByteArray = contact.encoded()

        override fun toString(): String = "Contact"
    }

    data class PicturePart(val part: ChatPicturePart) : ChatContent() {
        override val kind get() = ChatEnvelopeKind.PICTURE_PART

        override fun encodedBody(): ByteArray = part.encoded()
    }

    data class PictureStatus(val status: ChatPictureStatus) : ChatContent() {
        override val kind get() = ChatEnvelopeKind.PICTURE_STATUS

        override fun encodedBody(): ByteArray = status.encoded()
    }

    /** The text of a text message; empty for every other kind. */
    val textOrEmpty: String get() = (this as? Text)?.text ?: ""

    companion object {
        /** Decodes a complete body of [kind]; throws [ChatEnvelopeError] at the first violation. */
        internal fun decode(kind: ChatEnvelopeKind, body: ByteArray): ChatContent =
            when (kind) {
                ChatEnvelopeKind.TEXT -> Text(strictText(body))
                ChatEnvelopeKind.CONTACT -> Contact(ChatContact.decode(body))
                ChatEnvelopeKind.PICTURE_PART -> PicturePart(ChatPicturePart.decode(body))
                ChatEnvelopeKind.PICTURE_STATUS -> PictureStatus(ChatPictureStatus.decode(body))
            }
    }
}

/**
 * A contact card: the body of an envelope of kind `0x02` (../../../ENVELOPE.md section 11); the twin
 * of Swift's `ChatContact`.
 *
 * Everything here came from, or goes to, an unauthenticated peer. A value that decodes holds only
 * bounded, single-line text; it says nothing about who sent it. The app shows it as plain text and
 * never dials, opens or saves anything by itself.
 */
class ChatContact(
    val name: String,
    phones: List<String> = emptyList(),
    emails: List<String> = emptyList(),
    val organization: String? = null,
    webAddresses: List<String> = emptyList(),
    val note: String? = null,
) {
    // Read-only copies: a card in a message must not change.
    val phones: List<String> = Collections.unmodifiableList(ArrayList(phones))
    val emails: List<String> = Collections.unmodifiableList(ArrayList(emails))
    val webAddresses: List<String> = Collections.unmodifiableList(ArrayList(webAddresses))

    /** The fields in wire order. */
    private enum class Field(val tag: Int, val maxCount: Int) {
        NAME(1, 1),
        PHONE(2, 3),
        EMAIL(3, 3),
        ORGANIZATION(4, 1),
        WEB_ADDRESS(5, 2),
        NOTE(6, 1),
    }

    private fun fields(): List<Pair<Field, String>> =
        listOf(Field.NAME to name) +
            phones.map { Field.PHONE to it } +
            emails.map { Field.EMAIL to it } +
            listOfNotNull(organization?.let { Field.ORGANIZATION to it }) +
            webAddresses.map { Field.WEB_ADDRESS to it } +
            listOfNotNull(note?.let { Field.NOTE to it })

    /** The canonical bytes. Throws `oversizeBody` over [MAX_ENCODED_LENGTH] bytes and `malformed`
     * for a value or a count the decoder would refuse. */
    fun encoded(): ByteArray {
        val out = ByteArrayOutputStream()
        for ((field, values) in fields().groupBy({ it.first }, { it.second })) {
            if (values.size > field.maxCount) throw ChatEnvelopeError.Malformed("${values.size} of $field")
            for (value in values) {
                val bytes = strictUtf8(value)
                if (bytes.size !in 1..MAX_VALUE_LENGTH || !isSingleLine(value)) {
                    throw ChatEnvelopeError.Malformed("$field value refused")
                }
                out.write(field.tag)
                out.write(bytes.size)
                out.write(bytes, 0, bytes.size)
            }
        }
        if (out.size() > MAX_ENCODED_LENGTH) throw ChatEnvelopeError.OversizeBody(out.size())
        return out.toByteArray()
    }

    override fun equals(other: Any?): Boolean = other is ChatContact && fields() == other.fields()

    override fun hashCode(): Int = fields().hashCode()

    /** Peer text stays out of logs. */
    override fun toString(): String = "ChatContact"

    companion object {
        /** The largest encoded card, in bytes. */
        const val MAX_ENCODED_LENGTH: Int = 1024

        /** The largest single value, in UTF-8 bytes: its length travels in one byte. */
        const val MAX_VALUE_LENGTH: Int = 255

        /** Decodes a complete body, stopping at the first violation (ENVELOPE.md section 11). */
        fun decode(body: ByteArray): ChatContact {
            if (body.size > MAX_ENCODED_LENGTH) throw ChatEnvelopeError.OversizeBody(body.size)
            val values = Field.entries.associateWith { ArrayList<String>() }
            var last = 0
            var position = 0
            while (position < body.size) {
                val tag = body[position].toInt() and 0xFF
                val field = Field.entries.firstOrNull { it.tag == tag }
                if (field == null || tag < last || values.getValue(field).size >= field.maxCount) {
                    throw ChatEnvelopeError.Malformed("contact field tag $tag unknown, out of order or repeated")
                }
                last = tag
                if (position + 1 >= body.size) throw ChatEnvelopeError.Truncated("contact field without a length")
                val length = body[position + 1].toInt() and 0xFF
                if (length == 0) throw ChatEnvelopeError.Malformed("empty contact field")
                position += 2
                if (body.size - position < length) throw ChatEnvelopeError.Truncated("contact field cut short")
                val value = strictText(body.copyOfRange(position, position + length))
                if (!isSingleLine(value)) throw ChatEnvelopeError.Malformed("control character in a contact field")
                values.getValue(field) += value
                position += length
            }
            return ChatContact(
                name = values.getValue(Field.NAME).firstOrNull() ?: throw ChatEnvelopeError.Malformed("contact without a name"),
                phones = values.getValue(Field.PHONE),
                emails = values.getValue(Field.EMAIL),
                organization = values.getValue(Field.ORGANIZATION).firstOrNull(),
                webAddresses = values.getValue(Field.WEB_ADDRESS),
                note = values.getValue(Field.NOTE).firstOrNull(),
            )
        }

        /** No C0 or C1 control, DEL, line separator or paragraph separator. */
        private fun isSingleLine(value: String): Boolean =
            value.none { it.code < 0x20 || it.code in 0x7F..0x9F || it == '\u2028' || it == '\u2029' }
    }
}

/** Strict UTF-8 decoding: lone or invalid lead bytes, cut-short sequences, overlong forms and
 * encoded surrogates are refused, never repaired. */
internal fun strictText(bytes: ByteArray): String =
    try {
        StandardCharsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(bytes))
            .toString()
    } catch (e: CharacterCodingException) {
        throw ChatEnvelopeError.InvalidUtf8("not valid UTF-8: ${e.message}")
    }

/** Strict UTF-8 encoding: a Kotlin string can hold an unpaired surrogate, which is refused. */
internal fun strictUtf8(text: String): ByteArray =
    try {
        val buffer =
            StandardCharsets.UTF_8.newEncoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .encode(CharBuffer.wrap(text))
        ByteArray(buffer.remaining()).also { buffer.get(it) }
    } catch (e: CharacterCodingException) {
        throw ChatEnvelopeError.InvalidUtf8("not valid UTF-8: ${e.message}")
    }
