package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatEnvelopeCodec
import com.dweekly.cyrinx.chat.ChatEvent
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.ChatTransportError
import com.dweekly.cyrinx.chat.hexToByteArray
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Reconnection scopes, full link queues and lost link events (twin of the Swift suite). */
class LiveChatRobustnessTest {
    @Test
    fun aNewLinkConnectionStartsANewSequenceScope() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        port.mailbox += listOf(1L to Script.envelope(1, "a1", id = 1), 2L to Script.envelope(2, "a2", id = 2))
        client.pumpOnce()
        client.send("first")
        port.events += listOf(
            Script.connection(LinkCodes.CONNECTION_FAILED, reason = 1),
            Script.connection(LinkCodes.CONNECTION_ESTABLISHING, id = 2),
            Script.connection(LinkCodes.CONNECTION_ACTIVE, id = 2),
        )
        client.pumpOnce()
        port.events += Script.connection(LinkCodes.CONNECTION_ACTIVE, id = 2) // repeated: no reset
        port.mailbox += 3L to Script.envelope(1, "b1", id = 3)
        port.mailboxConnection = 2
        client.pumpOnce()
        client.send("second")
        assertEquals(listOf(1L, 1L), port.sent.map { ChatEnvelopeCodec.decode(it.second).sequence })
        assertEquals(listOf(1L, 2L), port.sentOn)
        client.stop()
        val received = allEvents(client).filterIsInstance<ChatEvent.MessageReceived>().map { it.message.body }
        assertEquals(listOf("a1", "a2", "b1"), received)
    }

    @Test
    fun aLinkThatFailsIsReportedOnceAndItsMessagesFail() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("hello")
        // In the order of the C link: the connection, its messages, then the link (4: the transport failed).
        port.events += Script.connection(LinkCodes.CONNECTION_FAILED, reason = 6)
        port.events += Script.outbound(port.sent[0].first, LinkCodes.TRANSFER_TERMINAL, outcome = 5, reason = 6)
        port.events += Script.event(LinkCodes.EVENT_LIFECYCLE, state = LinkCodes.LIFECYCLE_FAILED, reason = 4)
        client.pumpOnce()
        assertTrue(runCatching { client.send("more") }.exceptionOrNull() is ChatTransportError)
        client.stop()
        assertEquals(1 to 1, port.stopCount to port.shutDownCount)
        val why = LinkCodes.reasonName(6)
        val events = allEvents(client).drop(4) // found, connecting, connected, queued
        assertEquals(3, events.size)
        assertEquals(id to ChatMessageDisplayStatus.Failed(why), (events[1] as ChatEvent.MessageStatusChanged).let { it.messageIdHex to it.status })
        assertEquals(ChatConnectionState.Disconnected(why), (events[0] as ChatEvent.ConnectionChanged).state)
        assertEquals(LinkCodes.sessionReasonName(4), (events[2] as ChatEvent.ClientFailed).reason)
    }

    /** Its high sequence number would otherwise make the new connection's first messages stale. */
    @Test
    fun aMessageLeftOverFromAReplacedConnectionDoesNotMakeTheNewOnesLookStale() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        port.mailbox += 1L to Script.envelope(7, "old", id = 1)
        port.refuseClaims = 1
        client.pumpOnce()
        port.events += Script.connection(LinkCodes.CONNECTION_FAILED, reason = 1)
        port.events += Script.connection(LinkCodes.CONNECTION_ACTIVE, id = 2)
        client.pumpOnce()
        assertTrue(port.mailbox.isEmpty())
        port.mailbox += 2L to Script.envelope(1, "new", id = 2)
        port.mailboxConnection = 2
        client.pumpOnce()
        client.stop()
        val received = allEvents(client).filterIsInstance<ChatEvent.MessageReceived>().map { it.message.body }
        assertEquals(listOf("old", "new"), received)
    }

    @Test
    fun aStopRefusedByAFullQueueIsAskedAgain() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        port.refuseCommands = 2
        client.disconnect()
        assertEquals(1, port.stopCount)
        assertEquals(1, port.shutDownCount)
        client.stop()
    }

    @Test
    fun aCancelRefusedByAFullQueueIsRetried() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("cancel me")
        val command = port.sent.single().first
        port.events += Script.outbound(command, LinkCodes.TRANSFER_ACCEPTED, transfer = 9)
        client.pumpOnce()
        port.refuseCommands = 1
        client.cancelSend(id)
        assertTrue(port.cancels.isEmpty())
        client.pumpOnce()
        assertEquals(listOf(9L), port.cancels)
        client.pumpOnce()
        assertEquals(listOf(9L), port.cancels)
        client.stop()
    }

    @Test
    fun lostLinkEventsEndTheSessionAfterHandingOverWhatArrived() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("x")
        port.events += Script.event(LinkCodes.EVENT_EVENTS_LOST, value = 3)
        port.mailbox += 1L to Script.envelope(1, "arrived", id = 77)
        port.refuseCommands = 1
        client.pumpOnce()
        assertEquals(3L, client.diagnostics().linkEventsLost)
        // The connection it knows may be gone, so it takes no more messages for it.
        assertTrue(runCatching { client.send("y") }.exceptionOrNull() is ChatTransportError)
        // It stops by itself, also when the link was too busy to take the stop at first.
        val events = allEvents(client)
        assertEquals(1, port.stopCount) // accepted the second time
        assertEquals(1, port.shutDownCount)
        val failed = events.filterIsInstance<ChatEvent.MessageStatusChanged>()
            .any { it.messageIdHex == id && it.status == ChatMessageDisplayStatus.Failed("linkEventsLost") }
        assertTrue(failed)
        assertEquals(1, events.filterIsInstance<ChatEvent.MessageReceived>().size)
        assertEquals(1, events.filterIsInstance<ChatEvent.ClientFailed>().size)
        assertEquals(ChatConnectionState.Disconnected("linkEventsLost"), (events.last() as ChatEvent.ConnectionChanged).state)
    }

    @Test
    fun aReceivedIdEqualToOneOfOurOwnIsDropped() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("mine")
        val forged = ChatEnvelopeCodec.encode(
            com.dweekly.cyrinx.chat.ChatEnvelope(
                ChatEnvelopeCodec.VERSION, com.dweekly.cyrinx.chat.ChatEnvelopeKind.TEXT,
                id.hexToByteArray(), null, LiveChatTransportClient.wireBytes(Script.PEER), 1, "x",
            ),
        )
        port.mailbox += 1L to forged
        client.pumpOnce()
        assertEquals(mapOf("idCollision" to 1), client.diagnostics().droppedEnvelopes)
        client.stop()
    }

    @Test
    fun aMessageReceivedBeforeItsConnectionEndedIsShown() = runTest {
        // The link reports the end first when it handled the message and the close in one service, and
        // a message that waited for room in its mailbox after the next connection began.
        for (eventsBeforeReport in 0..2) shownWhenReportedAfter(eventsBeforeReport)
    }

    private suspend fun TestScope.shownWhenReportedAfter(eventsBeforeReport: Int) {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        // One service after a stall can report all of this at once.
        port.mailbox += listOf(1L to Script.envelope(1, "last", id = 1), 2L to Script.envelope(1, "first", id = 2))
        val events = mutableListOf(
            Script.connection(LinkCodes.CONNECTION_CLOSED, reason = 22),
            Script.connection(LinkCodes.CONNECTION_ACTIVE, id = 2), Script.received(2, id = 2),
        )
        events.add(eventsBeforeReport, Script.received(1))
        port.events += events
        client.pumpOnce()
        assertEquals(emptyMap<String, Int>(), client.diagnostics().droppedEnvelopes)
        client.stop()
        val shown = allEvents(client).filterIsInstance<ChatEvent.MessageReceived>()
        assertEquals(listOf("last", "first"), shown.map { it.message.body })
    }
    @Test
    fun aMessageReportedTwoConnectionsLateIsShownWithoutAFalseGap() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val other = 0x55L
        port.mailbox += listOf(
            1L to Script.envelope(1, "one", id = 1), 2L to Script.envelope(2, "two", id = 2),
            3L to Script.envelope(1, "other", id = 3, from = other),
        )
        port.events += listOf(
            Script.received(1),
            Script.connection(LinkCodes.CONNECTION_CLOSED, reason = 22),
            Script.connection(LinkCodes.CONNECTION_ACTIVE, peer = other, id = 2),
            Script.received(3, id = 2, from = other),
            Script.connection(LinkCodes.CONNECTION_CLOSED, peer = other, reason = 22, id = 2),
            Script.connection(LinkCodes.CONNECTION_ACTIVE, id = 3),
            Script.received(2),
        )
        client.pumpOnce()
        assertEquals(emptyMap<String, Int>(), client.diagnostics().droppedEnvelopes)
        client.stop()
        val shown = allEvents(client).mapNotNull {
            when (it) {
                is ChatEvent.MessageReceived -> it.message.body
                is ChatEvent.MessageGap -> "gap"
                else -> null
            }
        }
        assertEquals(listOf("one", "other", "two"), shown)
    }
}
