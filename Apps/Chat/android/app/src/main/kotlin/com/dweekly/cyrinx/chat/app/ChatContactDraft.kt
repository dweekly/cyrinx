package com.dweekly.cyrinx.chat.app

import com.dweekly.cyrinx.chat.ChatContact
import com.dweekly.cyrinx.chat.ChatEnvelopeError

/**
 * What the "Your contact card" form holds: one text field for each kind of value (the twin of
 * Swift's `ChatContactDraft`). The card format allows more phones, addresses and links than the form
 * offers.
 */
data class ChatContactDraft(
    val name: String = "",
    val phone: String = "",
    val email: String = "",
    val organization: String = "",
    val webAddress: String = "",
    val note: String = "",
) {
    /** The card to send, or null while the name is empty or a value is too long to send. Line breaks
     * and other controls become spaces, because a card holds single lines only. */
    val contact: ChatContact?
        get() {
            val card =
                ChatContact(
                    name = clean(name),
                    phones = list(phone),
                    emails = list(email),
                    organization = list(organization).firstOrNull(),
                    webAddresses = list(webAddress),
                    note = list(note).firstOrNull(),
                )
            return try {
                card.also { it.encoded() }
            } catch (_: ChatEnvelopeError) {
                null
            }
        }

    /** True when there is a name and the card still cannot be sent. */
    val isTooLong: Boolean get() = clean(name).isNotEmpty() && contact == null

    override fun toString(): String = "ChatContactDraft"

    private fun list(value: String): List<String> = listOf(clean(value)).filter { it.isNotEmpty() }

    private fun clean(value: String): String =
        value.map { if (it.isISOControl() || it == '\u2028' || it == '\u2029') ' ' else it }.joinToString("").trim()
}

/** A card with every value as [ChatDisplayText.visible] shows it. What a person saves to their
 * contacts is then exactly what they saw. */
fun ChatContact.visible(): ChatContact =
    ChatContact(
        name = ChatDisplayText.visible(name),
        phones = phones.map(ChatDisplayText::visible),
        emails = emails.map(ChatDisplayText::visible),
        organization = organization?.let(ChatDisplayText::visible),
        webAddresses = webAddresses.map(ChatDisplayText::visible),
        note = note?.let(ChatDisplayText::visible),
    )

/** Every value but the name, with what it is, in display order. The label matters: nothing checks that
 * a "phone" looks like one, and saving puts each value in the field named here. */
fun ChatContact.labeledLines(): List<Pair<String, String>> =
    listOfNotNull(organization?.let { "Organization" to it }) + phones.map { "Phone" to it } +
        emails.map { "Email" to it } + webAddresses.map { "Web address" to it } + listOfNotNull(note?.let { "Note" to it })
