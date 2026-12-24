@file:OptIn(ExperimentalCoroutinesApi::class)

package com.dweekly.cyrinx.chat

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** Contact cards beyond the golden vectors: what the encoder refuses, and a card carried end to end
 * by the simulated transport. The twin of Swift's `ChatContactTests`. */
class ChatContactTest {
    private val full =
        ChatContact(
            "Zoë 山田", listOf("+1 555 0100"), listOf("zoe@example.com"), "Example; Co",
            listOf("https://example.com/a,b"), "Back\\slash",
        )

    @Test
    fun theEncoderRefusesWhatTheDecoderWouldRefuse() {
        val refused =
            listOf(
                ChatContact(""),
                ChatContact("a".repeat(256)),
                ChatContact("two\nlines"),
                ChatContact("a", phones = listOf("1", "2", "3", "4")),
                ChatContact("a", emails = listOf("")),
                ChatContact("a", webAddresses = listOf("1", "2", "3")),
                ChatContact("a", organization = "x\u2028y"),
            )
        for (contact in refused) assertThrows(ChatEnvelopeError.Malformed::class.java) { contact.encoded() }
        val long = "a".repeat(255)
        assertThrows(ChatEnvelopeError.OversizeBody::class.java) {
            ChatContact(long, phones = listOf(long, long, long)).encoded()
        }
        assertThrows(ChatEnvelopeError.InvalidUtf8::class.java) { ChatContact("\uD800").encoded() }
    }

    @Test
    fun aLeadingByteOrderMarkSurvivesTheRoundTrip() {
        val bytes = ChatContact("\uFEFFA").encoded()
        assertEquals(6, bytes.size)
        assertArrayEquals(bytes, ChatContact.decode(bytes).encoded())
    }

    @Test
    fun aCardDoesNotChangeOnceMade() {
        val phones = mutableListOf("1", "2")
        val contact = ChatContact("a", phones = phones)
        phones += "3"
        assertThrows(UnsupportedOperationException::class.java) { (contact.phones as MutableList<String>)[0] = "4" }
        assertEquals(ChatContact("a", phones = listOf("1", "2")), contact)
    }

    @Test
    fun peerTextStaysOutOfLogs() {
        assertFalse(ChatContent.Contact(full).toString().contains("555"))
        assertFalse(full.toString().contains("555"))
    }

    @Test
    fun theSimulatedTransportDeliversACardAndRefusesABadOneWithoutUsingASequence() = runTest {
        val pair = connectedPair(seed = 7)
        val received = collectEvents(pair.clientB)
        val refused = runCatching { pair.clientA.send(ChatContent.Contact(ChatContact(""))) }
        assertTrue(refused.exceptionOrNull() is ChatEnvelopeError.Malformed)
        val id = pair.clientA.send(ChatContent.Contact(full))
        advanceTimeBy(500)
        runCurrent()

        val messages = received.filterIsInstance<ChatEvent.MessageReceived>().map { it.message }
        assertEquals(listOf<ChatContent>(ChatContent.Contact(full)), messages.map { it.content })
        assertEquals(id, messages.single().id.toHexString())
        assertEquals(1L, messages.single().sequence)
        assertEquals("", messages.single().body)
    }
}
