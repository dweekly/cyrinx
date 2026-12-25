@file:OptIn(ExperimentalCoroutinesApi::class)

package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatContact
import com.dweekly.cyrinx.chat.ChatContent
import com.dweekly.cyrinx.chat.ChatEnvelope
import com.dweekly.cyrinx.chat.ChatEvent
import com.dweekly.cyrinx.chat.ChatEnvelopeCodec
import com.dweekly.cyrinx.chat.app.ChatLaunchConfig
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.ChatScenario
import com.dweekly.cyrinx.chat.ChatTransportError
import com.dweekly.cyrinx.chat.app.ChatModelTraceRecorder
import com.dweekly.cyrinx.chat.app.ChatViewModel
import com.dweekly.cyrinx.chat.app.testVirtualTimeSource
import com.dweekly.cyrinx.chat.toHexString
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * The live adapter over a scripted fake link: each link event sequence must give the chat states
 * CONTRACT.md defines, and nothing the link has not reported. The twin of the Swift
 * LiveChatTransportClientTests.
 */
class LiveChatTransportClientTest {
    private fun describe(e: ChatEvent): String =
        when (e) {
            is ChatEvent.PeerFound -> "peerFound:${e.peer.id.toHexString()}"
            is ChatEvent.PeerUpdated -> "peerUpdated:${e.peer.id.toHexString()}"
            is ChatEvent.PeerLost -> "peerLost:${e.peerIdHex}:${e.reason}"
            is ChatEvent.ConnectionChanged ->
                "connection:${e.state.wireName}" + ((e.state as? ChatConnectionState.Disconnected)?.reason?.let { "($it)" } ?: "")
            is ChatEvent.LinkBudgetChanged -> "budget"
            is ChatEvent.MessageReceived -> "received:${e.message.sequence}:${e.message.body}"
            is ChatEvent.MessageGap -> "gap:${e.fromSequence}-${e.toSequence}"
            is ChatEvent.MessageStatusChanged ->
                "status:${e.messageIdHex}:" + when (val s = e.status) {
                    ChatMessageDisplayStatus.Queued -> "queued"
                    ChatMessageDisplayStatus.Transmitting -> "transmitting"
                    ChatMessageDisplayStatus.Delivered -> "delivered"
                    is ChatMessageDisplayStatus.Failed -> "failed(${s.reason})"
                }
            is ChatEvent.ClientFailed -> "clientFailed:${e.reason}"
        }

    private suspend fun described(client: LiveChatTransportClient) = allEvents(client).map(::describe)

    private suspend inline fun <reified T : Throwable> assertThrows(crossinline block: suspend () -> Unit): T {
        try {
            block()
        } catch (t: Throwable) {
            if (t is T) return t
            throw t
        }
        fail("expected ${T::class.simpleName}")
        throw IllegalStateException()
    }

    @Test
    fun discoveryAndConnection() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        assertEquals(ChatConnectionState.Connected, client.connectionState)
        client.stop()
        assertEquals(
            listOf("peerFound:b1a2c3d4", "connection:connecting", "connection:connected", "connection:disconnected(stopped)"),
            described(client),
        )
        assertEquals(1, port.stopCount)
        assertEquals(1, port.shutDownCount)
    }

    @Test
    fun sendIsDeliveredOnlyOnAReceiptWithTheSameHash() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("hello")
        val (command, payload) = port.sent.single()
        val envelope = ChatEnvelopeCodec.decode(payload)
        assertEquals("hello", envelope.body)
        assertEquals(1L, envelope.sequence)
        assertEquals("11223344", envelope.senderId.toHexString())
        port.events += listOf(
            Script.outbound(command, LinkCodes.TRANSFER_ACCEPTED),
            Script.outbound(command, LinkCodes.TRANSFER_RENDERING),
            Script.outbound(command, 3),
            Script.outbound(command, 4),
        )
        client.pumpOnce()
        assertEquals("transmitting", client.diagnostics().outbound.single().status)
        port.events += Script.outbound(command, LinkCodes.TRANSFER_TERMINAL, outcome = LinkCodes.OUTCOME_RECEIPT_CONFIRMED, sha256 = Script.sha(payload))
        client.pumpOnce()
        client.stop()
        assertEquals(
            listOf("status:$id:queued", "status:$id:transmitting", "status:$id:delivered", "connection:disconnected(stopped)"),
            described(client).drop(3),
        )
    }

    @Test
    fun aContactCardCrossesInBothDirections() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val card = ChatContent.Contact(ChatContact("Ada", phones = listOf("+1 555 0100")))
        client.send(card)
        val payload = port.sent.single().second
        assertEquals(card, ChatEnvelopeCodec.decode(payload).content)
        assertThrows<ChatTransportError> { client.send(ChatContent.Contact(ChatContact(""))) }
        assertEquals(1, port.sent.size)
        val incoming =
            ChatEnvelope(
                ChatEnvelopeCodec.VERSION, ByteArray(16) { 9 }, null, LiveChatTransportClient.wireBytes(Script.PEER), 1L, card,
            )
        port.mailbox += 1L to ChatEnvelopeCodec.encode(incoming)
        client.pumpOnce()
        client.stop()
        assertEquals(
            listOf<ChatContent>(card),
            allEvents(client).filterIsInstance<ChatEvent.MessageReceived>().map { it.message.content },
        )
    }

    @Test
    fun aReceiptForDifferentBytesIsNotDelivery() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("hello")
        val command = port.sent.single().first
        port.events += Script.outbound(command, LinkCodes.TRANSFER_TERMINAL, outcome = LinkCodes.OUTCOME_RECEIPT_CONFIRMED, sha256 = "00".repeat(32))
        client.pumpOnce()
        client.stop()
        assertTrue(described(client).contains("status:$id:failed(integrity)"))
    }

    @Test
    fun otherEndingsAreFailedWithAReason() = runTest {
        val cases = listOf(
            Triple(LinkCodes.OUTCOME_FAILED, 1, "noAcknowledgment"),
            Triple(LinkCodes.OUTCOME_PARTIAL, 1, "partial"),
            Triple(LinkCodes.OUTCOME_FAILED, 3, "remoteIncomplete"),
            Triple(LinkCodes.OUTCOME_FAILED, 4, "remoteRefused"),
            Triple(LinkCodes.OUTCOME_CANCELLED, 8, "cancelled"),
            Triple(LinkCodes.OUTCOME_FAILED, 6, "transportFault"),
            Triple(LinkCodes.OUTCOME_FAILED, 19, "noAcknowledgment"),
            Triple(LinkCodes.OUTCOME_FAILED, 20, "connectionEnded"),
            Triple(LinkCodes.OUTCOME_FAILED, 22, "remoteClose"),
            Triple(LinkCodes.OUTCOME_UNCONFIRMED, 19, "unconfirmed"),
            Triple(LinkCodes.OUTCOME_UNCONFIRMED, 20, "unconfirmed"),
        )
        for ((outcome, reason, expected) in cases) {
            val port = ScriptedLinkPort()
            val client = connected(port, backgroundScope)
            val id = client.send("x")
            val command = port.sent.single().first
            port.events += listOf(
                Script.outbound(command, LinkCodes.TRANSFER_RENDERING),
                Script.outbound(command, LinkCodes.TRANSFER_TERMINAL, outcome = outcome, reason = reason),
            )
            client.pumpOnce()
            client.stop()
            val events = described(client)
            assertTrue("$expected in $events", events.contains("status:$id:failed($expected)"))
            assertFalse(events.contains("status:$id:delivered"))
        }
    }

    @Test
    fun queueFullFailsTheSendAndABusyQueueThrows() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("one")
        port.events += Script.rejected(port.sent.single().first, 14)
        client.pumpOnce()
        port.sendOverride = LinkSendResult.Busy
        assertThrows<ChatTransportError> { client.send("two") }
        client.stop()
        assertTrue(described(client).contains("status:$id:failed(queueFull)"))
    }

    @Test
    fun cancelBeforeAdmissionCancelsTheTransferOnceKnown() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("cancel me")
        val command = port.sent.single().first
        client.cancelSend(id)
        assertTrue(port.cancels.isEmpty())
        port.events += Script.outbound(command, LinkCodes.TRANSFER_ACCEPTED, transfer = 9)
        client.pumpOnce()
        assertEquals(listOf(9L), port.cancels)
        port.events += Script.outbound(command, LinkCodes.TRANSFER_TERMINAL, transfer = 9, outcome = LinkCodes.OUTCOME_CANCELLED, reason = 7)
        client.pumpOnce()
        client.stop()
        assertTrue(described(client).contains("status:$id:failed(cancelled)"))
    }

    @Test
    fun peerLostIsReportedAndTheConnectionStays() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        port.events += Script.peerLost()
        client.pumpOnce()
        assertEquals(ChatConnectionState.Connected, client.connectionState)
        client.stop()
        assertTrue(described(client).contains("peerLost:b1a2c3d4:peerExpired"))
    }

    @Test
    fun aFailedConnectionIsDisconnectedWithTheLinksReason() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val id = client.send("x")
        val command = port.sent.single().first
        port.events += listOf(
            Script.outbound(command, LinkCodes.TRANSFER_TERMINAL, outcome = LinkCodes.OUTCOME_FAILED, reason = 1),
            Script.connection(LinkCodes.CONNECTION_FAILED, reason = 1),
        )
        client.pumpOnce()
        assertEquals(ChatConnectionState.Disconnected("timeout"), client.connectionState)
        assertThrows<ChatTransportError> { client.send("y") }
        client.stop()
        val events = described(client)
        assertTrue(events.contains("status:$id:failed(noAcknowledgment)"))
        assertEquals("connection:disconnected(timeout)", events.last())
    }

    @Test
    fun commandPreconditions() = runTest {
        val port = ScriptedLinkPort()
        val client = makeClient(port, backgroundScope)
        client.start()
        assertThrows<ChatTransportError> { client.connect(Script.PEER_HEX) }
        assertThrows<ChatTransportError> { client.send("x") }
        port.events += Script.peerFound()
        client.pumpOnce()
        client.connect(Script.PEER_HEX)
        assertEquals(ChatConnectionState.Connecting, client.connectionState)
        port.events += Script.connection(LinkCodes.CONNECTION_ACTIVE, peer = 0x01020304)
        client.pumpOnce()
        assertThrows<ChatTransportError> { client.connect(Script.PEER_HEX) }
        // A message for the device that was connected before does not go to this one.
        val refused = assertThrows<ChatTransportError> { client.send(ChatContent.Text("x"), onlyTo = Script.PEER_HEX) }
        assertEquals("A different device is connected now.", refused.message)
        client.send(ChatContent.Text("x"), onlyTo = "01020304")
        client.stop()
        assertThrows<ChatTransportError> { client.start() }
    }

    @Test
    fun theOtherDeviceIsToldBeforeTheLinkStops() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        port.refuseCommands = 1 // a full queue: asked again
        port.events += Script.rejected(command = 77, reason = 16) // of an older cancel: changes nothing
        client.disconnect()
        assertFalse(port.stoppedTooSoon)
        assertEquals(ChatConnectionState.Disconnected("userInitiated"), client.connectionState)
        assertEquals(listOf(1, 1, 1), listOf(port.disconnectCount, port.stopCount, port.shutDownCount))
        client.stop()
        assertEquals("connection:disconnected(userInitiated)", described(client).last())
    }

    @Test
    fun theLinkStopsWhenItCannotTellTheOtherDevice() = runTest {
        val port = ScriptedLinkPort()
        port.answersDisconnect = false
        val client = connected(port, backgroundScope)
        client.stop()
        assertEquals(listOf(1, 1, 1), listOf(port.disconnectCount, port.stopCount, port.shutDownCount))
    }

    @Test
    fun withoutAConnectionThereIsNobodyToTell() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        port.events += Script.connection(LinkCodes.CONNECTION_FAILED, reason = 1)
        client.pumpOnce()
        client.stop()
        assertEquals(listOf(0, 1, 1), listOf(port.disconnectCount, port.stopCount, port.shutDownCount))
    }

    @Test
    fun disconnectFailsOpenSendsStopsTheLinkThenEmitsNothing() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val first = client.send("a")
        val second = client.send("b")
        client.disconnect()
        assertEquals(1, port.stopCount)
        assertEquals(1, port.shutDownCount)
        assertThrows<ChatTransportError> { client.send("c") }
        port.events += Script.peerLost()
        client.pumpOnce()
        client.stop()
        assertEquals(1, port.shutDownCount)
        assertEquals(
            listOf("status:$first:failed(disconnected)", "status:$second:failed(disconnected)", "connection:disconnected(userInitiated)"),
            described(client).takeLast(3),
        )
    }

    @Test
    fun theIdOfAShownMessageIsNeverAcceptedAgainHoweverManyFollow() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        fun envelope(sequence: Long, id: Long) =
            ChatEnvelopeCodec.encode(
                ChatEnvelope(
                    ChatEnvelopeCodec.VERSION, java.nio.ByteBuffer.allocate(16).putLong(8, id).array(), null,
                    Script.PEER_HEX.hexToByteArray(), sequence, ChatContent.Text("x"),
                ),
            )
        // More than the 4,096 ids that were once remembered.
        for (n in 1L..4_200L) {
            port.mailbox += n to envelope(n, n)
            client.pumpOnce()
        }
        port.mailbox += 5_000L to envelope(4_201, 1)
        client.pumpOnce()
        assertEquals(mapOf("duplicate" to 1), client.diagnostics().droppedEnvelopes)
        client.stop()
    }

    @Test
    fun receivedEnvelopesAreDeliveredOnceInSequenceWithGaps() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val first = Script.envelope(1, "one", id = 1)
        port.mailbox += listOf(1L to first, 2L to first, 3L to Script.envelope(4, "four", id = 4), 4L to Script.envelope(2, "late", id = 2), 5L to Script.envelope(5000, "jump", id = 5))
        client.pumpOnce()
        assertTrue(port.mailbox.isEmpty())
        assertEquals(mapOf("duplicate" to 1, "staleSequence" to 1, "sequenceJump" to 1), client.diagnostics().droppedEnvelopes)
        client.stop()
        assertEquals(
            listOf("received:1:one", "gap:2-3", "received:4:four"),
            described(client).filter { it.startsWith("received") || it.startsWith("gap") },
        )
    }

    @Test
    fun anEnvelopeFromAnyoneButTheConnectedPeerIsDropped() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        port.mailbox += 1L to Script.envelope(1, "spoof", from = 0xDEADBEEFL)
        client.pumpOnce()
        assertEquals(mapOf("senderMismatch" to 1), client.diagnostics().droppedEnvelopes)
        client.stop()
        assertFalse(described(client).any { it.startsWith("received") })
    }

    @Test
    fun hostileTextArrivesAsTheExactTextSent() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        val body = "\u001B[2J\u001B]0;title\u0007‮gnp.exe\u009B31m\r\n**bold**"
        port.mailbox += 1L to Script.envelope(1, body)
        client.pumpOnce()
        client.stop()
        assertEquals(listOf("received:1:$body"), described(client).filter { it.startsWith("received") })
    }

    /** Random, truncated, extended and bit-flipped envelopes: no crash, and exactly what an
     * independent check accepts is delivered. */
    @Test
    fun fuzzedMailboxEntries() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        var state = 0x5EEDL
        fun next(): Long {
            state = state * 6364136223846793005L + 1442695040888963407L
            return state
        }
        fun below(n: Int) = ((next() ushr 33) % maxOf(n, 1)).toInt()
        val valid = Script.envelope(1, "seed message", id = 0x11)
        val expected = ArrayList<String>()
        val shown = HashSet<String>()
        var last = 0L
        for (round in 0 until 3000) {
            val bytes: ByteArray =
                when (round % 4) {
                    0 -> ByteArray(below(64)) { (next() ushr 40).toByte() }
                    1 -> valid.copyOf().also { b -> repeat(1 + below(4)) { val i = below(b.size); b[i] = (b[i].toInt() xor (1 shl below(8))).toByte() } }
                    2 -> valid.copyOf(below(valid.size + 1))
                    else -> valid + ByteArray(1 + below(8)) { (next() ushr 40).toByte() }
                }
            val decoded = try { ChatEnvelopeCodec.decode(bytes) } catch (e: Exception) { null }
            if (decoded != null && decoded.senderId.toHexString() == Script.PEER_HEX && decoded.messageId.toHexString() !in shown) {
                if (java.lang.Long.compareUnsigned(decoded.sequence, last) > 0 && java.lang.Long.compareUnsigned(decoded.sequence - last, 1024) <= 0) {
                    last = decoded.sequence
                    shown += decoded.messageId.toHexString()
                    expected += decoded.body
                }
            }
            port.mailbox += (round + 1L) to bytes
            client.pumpOnce()
        }
        assertTrue(port.mailbox.isEmpty())
        val dropped = client.diagnostics().droppedEnvelopes.values.sum()
        client.stop()
        val delivered = allEvents(client).filterIsInstance<ChatEvent.MessageReceived>().map { it.message.body }
        assertEquals(expected, delivered)
        assertTrue(expected.isNotEmpty())
        assertTrue("dropped $dropped", dropped > 2000)
    }

    @Test
    fun anOversizeLinkMessageIsDroppedBeforeDecoding() = runTest {
        val port = ScriptedLinkPort()
        val client = connected(port, backgroundScope)
        port.mailbox += 1L to ByteArray(ChatEnvelopeCodec.MAX_ANY_ENVELOPE_LEN + 1) { 1 }
        client.pumpOnce()
        assertEquals(mapOf("oversize" to 1), client.diagnostics().droppedEnvelopes)
        client.stop()
    }

    /** fixtures/model-traces/happyPair.jsonl without its linkBudgetChanged line (the live link
     * reports no budget): the view model over the live adapter projects the same states. */
    @Test
    fun viewModelProjectsTheContractsHappyPairStates() = runTest {
        val port = ScriptedLinkPort()
        val client = makeClient(port, backgroundScope)
        val recorder = ChatModelTraceRecorder()
        val viewModel =
            ChatViewModel(
                ChatLaunchConfig(ChatScenario.HAPPY_PAIR, 1, true), testVirtualTimeSource(), backgroundScope, recorder,
                transportClientOverride = client, overrideLocalPeerIdHex = "11223344",
            )
        runCurrent()
        port.events += listOf(
            Script.peerFound(), Script.connection(LinkCodes.CONNECTION_ESTABLISHING), Script.connection(LinkCodes.CONNECTION_ACTIVE),
        )
        client.pumpOnce()
        runCurrent()
        viewModel.sendMessage("hello")
        runCurrent()
        val (command, payload) = port.sent.single()
        port.events += listOf(
            Script.outbound(command, LinkCodes.TRANSFER_ACCEPTED),
            Script.outbound(command, LinkCodes.TRANSFER_RENDERING),
            Script.outbound(command, LinkCodes.TRANSFER_TERMINAL, outcome = LinkCodes.OUTCOME_RECEIPT_CONFIRMED, sha256 = Script.sha(payload)),
        )
        client.pumpOnce()
        runCurrent()
        fun projection(line: String): String {
            val connection = Regex("\"connection\": \"(\\w+)\"").find(line)!!.groupValues[1]
            val messages = Regex("\"sequence\": (\\d+), \"direction\": \"(\\w+)\", \"status\": \"(\\w+)\"").findAll(line)
                .map { "${it.groupValues[2]}/${it.groupValues[1]}/${it.groupValues[3]}" }.toList()
            val peers = Regex("\"peers\": \\[([^\\]]*)\\]").find(line)!!.groupValues[1].split(",").count { it.isNotBlank() }
            return "$connection $messages peers=$peers banner=${line.contains("\"banner\": null")}"
        }
        val golden = File("../fixtures/model-traces/happyPair.jsonl").readLines().filter { it.isNotBlank() }
        val expected = golden.filterNot { it.contains("\"eventSeq\": 3,") }.map(::projection)
        val actual = recorder.toJsonLines().lines().filter { it.isNotBlank() }.map(::projection)
        assertEquals(expected, actual)
        client.stop()
    }
}
