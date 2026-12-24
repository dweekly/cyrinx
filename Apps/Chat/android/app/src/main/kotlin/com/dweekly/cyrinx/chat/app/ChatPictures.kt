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
import com.dweekly.cyrinx.chat.toHexString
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
    /** Held while a command is with the transport, from its start to its return: it takes one at a time
     * (CONTRACT.md section 2's "Command ownership"). A message of the person's keeps it until its row is
     * in the conversation. */
    val command = Mutex()

    /** Guarded by itself, as is everything below. */
    private val exchange =
        ChatPictureExchange(PART_LENGTH) { MessageDigest.getInstance("SHA-256").digest(it) }
    private var turns: Job? = null

    /** Ids of the exchange's latest messages, so that a late status is not taken for a stray one. */
    private val ownIds = LinkedHashSet<String>()
    private var lastEventSeq: Long? = null

    /** While a message is being accepted: how others ended, in case one of them is it. */
    private var early: HashMap<String, Boolean?>? = null

    /** How often some of the transport's events were lost. */
    var eventGaps = 0
        get() = synchronized(exchange) { field }
        private set

    /** The person's messages that were unfinished when events were lost. Their ends may never come, so no
     * picture waits for them. */
    private var maybeFinished = emptySet<String>()
    private var hasFailed = false

    /** The connection as the last event told it. */
    private var connection: ChatConnectionState? = null

    /** The device a picture chosen now is for. */
    val peer: String? get() = synchronized(exchange) { exchange.peer }

    /** Takes what concerns pictures from [event]. True when the event is about nothing else. */
    fun handle(event: ChatEvent): Boolean {
        change {
            if (event is ChatEvent.ConnectionChanged) connection = event.state
            if (event is ChatEvent.ClientFailed) hasFailed = true
            updateConnection()
        }
        val isOnlyAboutAPicture = handleMessage(event)
        change {
            val someWereLost = lastEventSeq?.let { event.eventSeq > it + 1 } == true
            lastEventSeq = event.eventSeq
            // Only now: this event may be the very end that a picture's message waits for.
            if (someWereLost) {
                eventGaps += 1
                maybeFinished = unfinishedMessages()
                exchange.eventsLost()
            }
        }
        return isOnlyAboutAPicture
    }

    /** Also when one connection has replaced another and the event that said so was lost. */
    private fun updateConnection() {
        val isUp = connection == ChatConnectionState.Connected || connection is ChatConnectionState.Degraded
        if (isUp && !hasFailed) {
            (transport()?.connectedPeerIdHex ?: uiState.value.connectedPeerIdHex)?.let(exchange::connected)
        } else if (exchange.peer != null) {
            exchange.disconnected()
        }
    }

    private fun handleMessage(event: ChatEvent): Boolean =
        when (event) {
            is ChatEvent.MessageStatusChanged -> {
                val delivered =
                    when (event.status) {
                        ChatMessageDisplayStatus.Queued, ChatMessageDisplayStatus.Transmitting -> null
                        ChatMessageDisplayStatus.Delivered -> true
                        is ChatMessageDisplayStatus.Failed -> false
                    }
                change {
                    val id = event.messageIdHex
                    if (delivered != null) exchange.ended(id, delivered)
                    // A status under an unknown id is perhaps about the message now being accepted.
                    val isEarly =
                        early != null && id !in ownIds && uiState.value.messages.none { it.id.toHexString() == id }
                    if (isEarly) early?.put(id, delivered ?: early?.get(id))
                    isEarly || id in ownIds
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
        change { exchange.received(message.content, message.senderPeerIdHex, place()) }
        decodeNext()
    }

    private fun decodeNext() {
        val whole = synchronized(exchange) { exchange.nextUndecoded() } ?: return
        scope.launch {
            val shown = canDecode(whole.picture)
            change { exchange.decoded(whole, shown) }
            decodeNext()
        }
    }

    /** Queues a picture for the device that was connected when the person chose it. False when too many
     * are unfinished. */
    fun send(picture: ChatPicture, peerIdHex: String): Boolean = change { exchange.send(picture, peerIdHex, place()) }

    fun resume(rowId: String) = change { exchange.resume(rowId) }

    fun sendToCurrentPeer(rowId: String) = change { exchange.sendToCurrentPeer(rowId) }

    fun cancel(rowId: String) {
        val message = change { exchange.cancel(rowId) } ?: return
        scope.launch { command.withLock { transport()?.cancelSend(message) } }
    }

    /** The person's message is in the conversation. Its end may already be among events lost since
     * [gapsBefore], when it was given to the transport. */
    fun messageAppeared(messageIdHex: String, gapsBefore: Int) =
        change { if (eventGaps > gapsBefore) maybeFinished = maybeFinished + messageIdHex }

    private fun unfinishedMessages(): Set<String> =
        uiState.value.messages
            .filter {
                it.direction == ChatMessage.Direction.OUTGOING &&
                    (it.status == ChatMessageDisplayStatus.Queued || it.status == ChatMessageDisplayStatus.Transmitting)
            }.mapTo(HashSet()) { it.id.toHexString() }

    private fun place() = uiState.value.let { ChatPictureExchange.Place(it.messages.size, it.messageGapNotices.size) }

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
        var gapsBefore = 0
        val next =
            change {
                gapsBefore = eventGaps
                val personWaiting = (unfinishedMessages() - maybeFinished).isNotEmpty()
                exchange.nextMessage(personWaiting, nowMs())?.also { early = HashMap() }
            } ?: return
        val id =
            try {
                client.send(next.content, onlyTo = next.peerIdHex)
            } catch (_: ChatTransportError) {
                null
            } catch (_: ChatEnvelopeError) {
                null
            }
        val unwanted =
            change {
                val overtaken = early.orEmpty()
                early = null
                val strays = overtaken.keys.count { it != id }
                if (strays > 0) uiState.update { it.copy(droppedStatusUpdates = it.droppedStatusUpdates + strays) }
                if (id == null) {
                    exchange.turnedAway()
                    updateConnection()
                    false
                } else {
                    ownIds += id
                    if (ownIds.size > MAX_OWN_IDS) ownIds.remove(ownIds.first())
                    val cancel = exchange.accepted(id)
                    overtaken[id]?.let { exchange.ended(id, it) }
                    // The message's end may be among the lost events: without effect when it was not.
                    if (eventGaps > gapsBefore) exchange.eventsLost()
                    cancel
                }
            }
        if (id != null) onAccepted()
        if (id != null && unwanted) client.cancelSend(id)
    }

    companion object {
        /** The picture data that fills one turn of a phone's sending format (ENVELOPE.md section 12). */
        const val PART_LENGTH: Int = 10_817

        /** Far more than can be unfinished at the link at once. */
        private const val MAX_OWN_IDS = 64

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
