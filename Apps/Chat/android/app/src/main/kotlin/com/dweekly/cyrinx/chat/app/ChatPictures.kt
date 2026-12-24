package com.dweekly.cyrinx.chat.app

import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatContent
import com.dweekly.cyrinx.chat.ChatEnvelopeError
import com.dweekly.cyrinx.chat.ChatEvent
import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.ChatPicture
import com.dweekly.cyrinx.chat.ChatPictureExchange
import com.dweekly.cyrinx.chat.ChatPictureSender
import com.dweekly.cyrinx.chat.ChatTransportClient
import com.dweekly.cyrinx.chat.ChatTransportError
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.security.MessageDigest

/**
 * Runs a [ChatPictureExchange] for [ChatViewModel]: feeds it the transport's events, sends what it has
 * to send, and publishes its rows as [ChatUiState.pictureRows].
 */
internal class ChatPictures(
    private val scope: CoroutineScope,
    private val uiState: MutableStateFlow<ChatUiState>,
    private val transport: () -> ChatTransportClient?,
    /** Whether the system's own decoder can show a picture that passed every other check. */
    private val canDecode: (ChatPicture) -> Boolean,
    private val nowMs: () -> Long,
    /** The transport accepted one more message. */
    private val onAccepted: () -> Unit,
) {
    /** Held while a command is with the transport, which takes one at a time. */
    val command = Mutex()

    /** Guarded by itself, as is everything below. */
    private val exchange =
        ChatPictureExchange(PART_LENGTH) { MessageDigest.getInstance("SHA-256").digest(it) }
    private var connected = false
    private var turns: Job? = null

    /** Ids of the exchange's own messages, so that a late status is not taken for a stray one. */
    private val ownIds = HashSet<String>()

    /** While a message is being accepted: how others ended, in case one of them is it. */
    private var early: HashMap<String, Boolean>? = null

    private val decoding = Mutex()

    /** Takes what concerns pictures from [event]. True when the event is about nothing else. */
    fun handle(event: ChatEvent): Boolean =
        when (event) {
            is ChatEvent.ConnectionChanged -> {
                val isUp = event.state == ChatConnectionState.Connected || event.state is ChatConnectionState.Degraded
                val peer = transport()?.connectedPeerIdHex ?: uiState.value.connectedPeerIdHex
                change {
                    if (isUp && !connected && peer != null) {
                        connected = true
                        exchange.connected(peer)
                    } else if (!isUp && connected) {
                        connected = false
                        exchange.disconnected()
                    }
                }
                false
            }
            is ChatEvent.MessageStatusChanged -> {
                val delivered =
                    when (event.status) {
                        ChatMessageDisplayStatus.Queued, ChatMessageDisplayStatus.Transmitting -> null
                        ChatMessageDisplayStatus.Delivered -> true
                        is ChatMessageDisplayStatus.Failed -> false
                    }
                change {
                    if (delivered != null && !exchange.ended(event.messageIdHex, delivered)) {
                        early?.put(event.messageIdHex, delivered)
                    }
                    event.messageIdHex in ownIds
                }
            }
            is ChatEvent.MessageReceived ->
                if (event.message.content.isAboutAPicture) {
                    receive(event.message)
                    true
                } else {
                    false
                }
            else -> false
        }

    private fun receive(message: ChatMessage) {
        val whole = change { exchange.received(message.content, message.senderPeerIdHex, messageCount()) } ?: return
        scope.launch {
            // One at a time: a decoded picture takes far more memory than its bytes.
            val shown = decoding.withLock { canDecode(whole.picture) }
            change { exchange.decoded(whole, shown) }
        }
    }

    /** Queues a picture to send. False when too many are unfinished. */
    fun send(picture: ChatPicture): Boolean = change { exchange.send(picture, messageCount()) }

    fun resume(rowId: String) = change { exchange.resume(rowId) }

    fun sendToCurrentPeer(rowId: String) = change { exchange.sendToCurrentPeer(rowId) }

    fun cancel(rowId: String) {
        val message = change { exchange.cancel(rowId) } ?: return
        scope.launch { transport()?.cancelSend(message) }
    }

    private fun messageCount() = uiState.value.messages.size

    /** Changes the exchange, shows the result, and makes sure that its messages get their turns. */
    private fun <T> change(body: () -> T): T =
        synchronized(exchange) {
            val result = body()
            val rows = exchange.rows
            uiState.update { if (it.pictureRows == rows) it else it.copy(pictureRows = rows) }
            if (exchange.isActive && turns == null) turns = scope.launch { takeTurns() }
            result
        }

    private suspend fun takeTurns() {
        while (true) {
            command.withLock { sendNext() }
            delay(TURN_MS)
            synchronized(exchange) {
                if (!exchange.isActive) {
                    turns = null
                    return
                }
            }
        }
    }

    private suspend fun sendNext() {
        val client = transport() ?: return
        val personWaiting =
            uiState.value.messages.any {
                it.direction == ChatMessage.Direction.OUTGOING &&
                    (it.status == ChatMessageDisplayStatus.Queued || it.status == ChatMessageDisplayStatus.Transmitting)
            }
        val content =
            change { exchange.nextMessage(personWaiting, nowMs())?.also { early = HashMap() } } ?: return
        val id =
            try {
                client.send(content)
            } catch (_: ChatTransportError) {
                null
            } catch (_: ChatEnvelopeError) {
                null
            }
        val unwanted =
            change {
                val overtaken = early.orEmpty()
                early = null
                if (id == null) {
                    exchange.turnedAway()
                    false
                } else {
                    ownIds += id
                    val cancel = exchange.accepted(id)
                    overtaken[id]?.let { exchange.ended(id, it) }
                    cancel
                }
            }
        if (id != null) onAccepted()
        if (id != null && unwanted) client.cancelSend(id)
    }

    companion object {
        /** The picture data that fills one turn of a phone's sending format (ENVELOPE.md section 12). */
        const val PART_LENGTH: Int = 10_817

        /** How often a waiting message is offered to the link. */
        const val TURN_MS: Long = 100
    }
}

/** What the row says about its picture, in plain words. */
fun ChatPictureExchange.Row.statusText(): String {
    val percent = "${100L * length / totalLength}%"
    return when (val state = state) {
        ChatPictureExchange.Row.State.Receiving -> "Receiving, $percent"
        ChatPictureExchange.Row.State.Checking -> "Checking"
        ChatPictureExchange.Row.State.Received -> if (picture == null) "Received, no longer kept" else "Received"
        ChatPictureExchange.Row.State.Refused -> "Not a picture this app can show"
        ChatPictureExchange.Row.State.Abandoned -> "Never finished"
        is ChatPictureExchange.Row.State.Sending ->
            when (state.state) {
                ChatPictureSender.State.SENDING -> "Sending, $percent"
                ChatPictureSender.State.DISCONNECTED -> "Paused at $percent until the device is back"
                ChatPictureSender.State.STALLED -> "Interrupted at $percent"
                ChatPictureSender.State.OTHER_PEER -> "A different device is connected now"
                ChatPictureSender.State.AWAITING_CONFIRMATION -> "Sent, waiting for the other device to confirm"
                ChatPictureSender.State.CONFIRMED -> "The other device has it"
                ChatPictureSender.State.UNCONFIRMED -> "Sent, not confirmed"
                ChatPictureSender.State.REFUSED -> "The other device could not take it"
                ChatPictureSender.State.CANCELLED -> "Stopped"
            }
    }
}

private val ChatContent.isAboutAPicture get() = this is ChatContent.PicturePart || this is ChatContent.PictureStatus
