@file:OptIn(ExperimentalCoroutinesApi::class)

package com.dweekly.cyrinx.chat.app

import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatContent
import com.dweekly.cyrinx.chat.ChatEvent
import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.ChatPicture
import com.dweekly.cyrinx.chat.ChatPictureExchange.Row
import com.dweekly.cyrinx.chat.ChatPictureId
import com.dweekly.cyrinx.chat.ChatPictureSender
import com.dweekly.cyrinx.chat.ChatScenario
import com.dweekly.cyrinx.chat.ChatTransportClient
import com.dweekly.cyrinx.chat.hexToByteArray
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.security.MessageDigest

/** Two [ChatViewModel]s with a pretend link between them. */
class ChatPicturesTest {
    /** Delivers every message to [other] after a second, one at a time, as the live link does. */
    private class JoinedTransport(private val scope: CoroutineScope, private val id: String) : ChatTransportClient {
        private val channel = Channel<ChatEvent>(Channel.UNLIMITED)
        override val events = channel.receiveAsFlow()
        lateinit var other: JoinedTransport
        val sent = ArrayList<ChatContent>()
        val cancelled = ArrayList<String>()
        private val queue = Channel<Pair<String, ChatContent>>(Channel.UNLIMITED)
        private var seq = 0L
        private var counter = 0

        override val connectedPeerIdHex get() = other.id

        fun run() =
            scope.launch {
                for ((messageId, content) in queue) {
                    delay(1000)
                    val failed = messageId in cancelled
                    if (!failed) {
                        val message =
                            ChatMessage(
                                messageId.hexToByteArray(), 1, ChatMessage.Direction.INCOMING, content, id, 0,
                                ChatMessageDisplayStatus.Delivered,
                            )
                        other.emit(ChatEvent.MessageReceived(other.seq++, message))
                    }
                    val status = if (failed) ChatMessageDisplayStatus.Failed("cancelled") else ChatMessageDisplayStatus.Delivered
                    emit(ChatEvent.MessageStatusChanged(seq++, messageId, status))
                }
            }

        fun emit(event: ChatEvent) {
            channel.trySend(event)
        }

        fun connection(state: ChatConnectionState) = emit(ChatEvent.ConnectionChanged(seq++, state))

        override suspend fun send(content: ChatContent): String {
            sent += content
            counter += 1
            val messageId = id + "%024x".format(counter)
            emit(ChatEvent.MessageStatusChanged(seq++, messageId, ChatMessageDisplayStatus.Queued))
            queue.send(messageId to content)
            return messageId
        }

        override suspend fun cancelSend(messageIdHex: String) {
            cancelled += messageIdHex
        }

        override suspend fun start() = Unit

        override suspend fun stop() = Unit

        override suspend fun connect(peerIdHex: String) = Unit

        override suspend fun disconnect() = Unit
    }

    private class Two(scope: TestScope, canDecode: Boolean = true) {
        val transportA = JoinedTransport(scope.backgroundScope, "aaaaaaaa")
        val transportB = JoinedTransport(scope.backgroundScope, "bbbbbbbb")
        val a = model(scope, transportA, "aaaaaaaa", canDecode)
        val b = model(scope, transportB, "bbbbbbbb", canDecode)

        init {
            transportA.other = transportB
            transportB.other = transportA
            for (transport in listOf(transportA, transportB)) {
                transport.run()
                transport.connection(ChatConnectionState.Connected)
            }
        }

        private fun model(scope: TestScope, transport: ChatTransportClient, id: String, canDecode: Boolean) =
            ChatViewModel(
                ChatLaunchConfig(ChatScenario.HAPPY_PAIR, 1, true), scope.testVirtualTimeSource(), scope.backgroundScope,
                transportClientOverride = transport, overrideLocalPeerIdHex = id, canDecodePicture = { canDecode },
            )
    }

    /** Three parts of a phone's turn. */
    private fun picture(): ChatPicture {
        val jpeg = File("../fixtures/picture-16x12.jpg").readBytes()
        val data = jpeg.copyOf(jpeg.size - 2) + ByteArray(25_000) { 0x55 } + jpeg.takeLast(2)
        val digest = MessageDigest.getInstance("SHA-256").digest(data)
        return ChatPicture(ChatPictureId(ByteArray(16) { 9 }), digest, 16, 12, data)
    }

    private fun row(model: ChatViewModel) = model.uiState.value.pictureRows.single()

    @Test
    fun aPictureCrossesWithoutMessageRowsAndTextGoesBetweenItsParts() = runTest {
        val pair = Two(this)
        advanceTimeBy(10)
        pair.a.sendPicture(picture())
        advanceTimeBy(200)
        pair.a.sendMessage("hello")
        advanceTimeBy(10_000)
        assertEquals(Row.State.Received, row(pair.b).state)
        assertTrue(picture().data.contentEquals(row(pair.b).picture!!.data))
        assertEquals(Row.State.Sending(ChatPictureSender.State.CONFIRMED), row(pair.a).state)
        assertEquals(listOf("hello"), pair.b.uiState.value.messages.map { it.body })
        assertEquals(listOf("hello"), pair.a.uiState.value.messages.map { it.body })
        // The text waited for one part, not for three.
        assertTrue(pair.transportA.sent[1] is ChatContent.Text)
        assertEquals(4, pair.transportA.sent.size)
        assertEquals(0, pair.a.uiState.value.droppedStatusUpdates)
    }

    @Test
    fun aPictureTheSystemCannotDecodeIsRefusedAtBothEnds() = runTest {
        val pair = Two(this, canDecode = false)
        advanceTimeBy(10)
        pair.a.sendPicture(picture())
        advanceTimeBy(10_000)
        assertEquals(Row.State.Refused, row(pair.b).state)
        assertNull(row(pair.b).picture)
        assertEquals(Row.State.Sending(ChatPictureSender.State.REFUSED), row(pair.a).state)
    }

    @Test
    fun aLostConnectionPausesAndTheSamePeerResumes() = runTest {
        val pair = Two(this)
        advanceTimeBy(10)
        pair.a.sendPicture(picture())
        advanceTimeBy(1_500)
        pair.transportA.connection(ChatConnectionState.Disconnected("timeout"))
        pair.transportB.connection(ChatConnectionState.Disconnected("timeout"))
        advanceTimeBy(5_000)
        assertEquals(Row.State.Sending(ChatPictureSender.State.DISCONNECTED), row(pair.a).state)
        pair.transportA.connection(ChatConnectionState.Connected)
        pair.transportB.connection(ChatConnectionState.Connected)
        advanceTimeBy(10_000)
        assertEquals(Row.State.Received, row(pair.b).state)
        assertEquals(Row.State.Sending(ChatPictureSender.State.CONFIRMED), row(pair.a).state)
    }

    @Test
    fun stoppingAPictureCancelsThePartOnItsWay() = runTest {
        val pair = Two(this)
        advanceTimeBy(10)
        pair.a.sendPicture(picture())
        advanceTimeBy(500)
        pair.a.cancelPicture(row(pair.a).id)
        // Nothing is left to do, so nothing keeps running.
        advanceUntilIdle()
        advanceTimeBy(5_000)
        assertEquals(Row.State.Sending(ChatPictureSender.State.CANCELLED), row(pair.a).state)
        assertEquals(1, pair.transportA.cancelled.size)
        assertEquals(1, pair.transportA.sent.size)
        assertTrue(pair.b.uiState.value.pictureRows.isEmpty())
    }
}
