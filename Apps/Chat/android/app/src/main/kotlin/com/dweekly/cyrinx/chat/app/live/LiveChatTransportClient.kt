package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.audio.LinkEvent
import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatContent
import com.dweekly.cyrinx.chat.ChatEnvelope
import com.dweekly.cyrinx.chat.ChatEnvelopeCodec
import com.dweekly.cyrinx.chat.ChatEnvelopeError
import com.dweekly.cyrinx.chat.ChatEvent
import com.dweekly.cyrinx.chat.ChatEventBus
import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.ChatPeer
import com.dweekly.cyrinx.chat.ChatTransportClient
import com.dweekly.cyrinx.chat.ChatTransportError
import com.dweekly.cyrinx.chat.toHexString
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * [ChatTransportClient] over the C live link (cyrinx_link.h through a [LinkPort]); the twin of the
 * Swift `LiveChatTransportClient`, with the same mapping (Apps/Chat/LIVE.md):
 * - link peer-found / peer-lost are peerFound / peerLost; a peer's id is its 4-byte wire id,
 *   big-endian, which is also the senderId of the envelopes it sends;
 * - the link elects and connects by itself: establishing is connecting, active is connected,
 *   closed and failed are disconnected(reason); [connect] accepts only a discovered peer and shows
 *   connecting while the link works;
 * - send: queued when the link accepts the command, transmitting at the first rendered sample,
 *   delivered only on the peer's receipt with the link's SHA-256 equal to the envelope's; any
 *   other ending is failed(reason) (no receipt in time is noAcknowledgment, lost fragments
 *   partial);
 * - each complete message claimed from the mailbox is decoded as an envelope; anything that is not
 *   a valid envelope from the connected peer, a repeated id or an older sequence is dropped and
 *   counted;
 * - no degraded and no linkBudgetChanged: the link reports no link quality.
 *
 * Every link call and state change happens under one lock. [pumpOnce] services the link; with
 * [pumpIntervalMs] set, [start] runs it in [scope]. Peer text reaches only ChatMessage.content; this
 * class never logs it.
 */
class LiveChatTransportClient(
    private val port: LinkPort,
    private val scope: CoroutineScope,
    private val pumpIntervalMs: Long? = 10,
    private val stopTimeoutMs: Long = 10_000,
    /** How long to wait, before stopping, for the turn in which to tell the other device. */
    private val goodbyeTimeoutMs: Long = 8_000,
    private val nowWallClockMs: () -> Long = { System.currentTimeMillis() },
    private val randomBytes: (Int) -> ByteArray = { n -> ByteArray(n).also { SecureRandom().nextBytes(it) } },
) : ChatTransportClient {
    private val bus = ChatEventBus()
    override val events: Flow<ChatEvent> = bus.events

    private val lock = Any()
    private var started = false
    private var terminal = false
    private var finished = false
    private var failureShown = false
    private var portShutDown = false

    /** The session has ended here, and the other device is still to be told. */
    private var goodbye = false
    private var goodbyeAccepted = false
    private var pumpJob: Job? = null
    private var connection: ChatConnectionState = ChatConnectionState.Disconnected(null)
    private var localWireId: Long? = null
    private var connectionPeer: Long? = null
    private val peers = HashMap<Long, ChatPeer>()
    private val presentPeers = HashSet<Long>()
    private var nextSequence = 1L

    /** The link connection the current sequence scope belongs to (ENVELOPE.md: sequences are
     * scoped to one connection). */
    private var scopeConnection: Long? = null
    private var stopAccepted = false
    private val outgoing = ArrayList<Outgoing>()
    /** The ids of every message shown. Never forgotten: a repeat would make two rows with one key. */
    private val deliveredIds = HashSet<String>()
    /** By connection. Earlier ones are kept for messages that are still to be reported. */
    private val lastDelivered = HashMap<Long, Long>()
    private val dropped = LinkedHashMap<String, Int>()
    private val inbound = ArrayList<InboundRecord>()
    private var inboundTransfersLost = 0
    private var linkEventsLost = 0L
    private var linkLifecycle = 0
    private var linkLifecycleReason: String? = null
    private val linkRejections = ArrayList<String>()

    private class Outgoing(
        val idHex: String,
        val command: Long,
        val sha256: ByteArray,
        val sequence: Long,
        val bytes: Int,
    ) {
        var transfer = 0L
        var status: ChatMessageDisplayStatus = ChatMessageDisplayStatus.Queued
        var cancelRequested = false

        /** The link accepted the cancel; until then it is retried after every service. */
        var cancelQueued = false
        var linkOutcome: String? = null
        val terminal: Boolean
            get() = status is ChatMessageDisplayStatus.Delivered || status is ChatMessageDisplayStatus.Failed
    }

    data class OutboundRecord(
        val messageIdHex: String,
        val sequence: Long,
        val envelopeSha256: String,
        val envelopeBytes: Int,
        val status: String,
        val failureReason: String?,
        val linkTransfer: Long,
        val linkOutcome: String?,
    )

    data class InboundRecord(
        val messageIdHex: String,
        val sequence: Long,
        val senderIdHex: String,
        val envelopeSha256: String,
        val envelopeBytes: Int,
        val linkTransfer: Long,
    )

    /** Hashes and states only, never message text. */
    data class Diagnostics(
        val outbound: List<OutboundRecord>,
        val inbound: List<InboundRecord>,
        val localWireIdHex: String?,
        val connectionPeerIdHex: String?,
        val droppedEnvelopes: Map<String, Int>,
        val inboundTransfersLost: Int,
        val linkEventsLost: Long,
        val startRequested: Boolean = false,
        val linkLifecycle: Int = 0,
        val linkLifecycleReason: String? = null,
        val linkRejections: List<String> = emptyList(),
        val linkCounters: Map<String, Long> = emptyMap(),
        val peersHeard: Int = 0,
    )

    // ---------------- ChatTransportClient ----------------

    override suspend fun start() {
        val launch =
            synchronized(lock) {
                if (terminal) throw ChatTransportError("Session ended.")
                if (started) return
                if (!port.start()) throw ChatTransportError("The link is busy. Try again in a moment.")
                started = true
                pumpIntervalMs != null
            }
        if (launch) {
            val interval = pumpIntervalMs!!
            val job =
                scope.launch {
                    while (isActive && pumpOnce()) delay(interval)
                }
            synchronized(lock) { pumpJob = job }
        }
    }

    override suspend fun stop() {
        synchronized(lock) {
            if (finished) return
            if (!terminal) terminate(ChatReasons.STOPPED, ChatReasons.STOPPED)
        }
        withContext(NonCancellable) { drainAndShutDown() }
        synchronized(lock) {
            finished = true
            pumpJob?.cancel()
            pumpJob = null
        }
        bus.close()
    }

    override suspend fun connect(peerIdHex: String) {
        synchronized(lock) {
            if (terminal) throw ChatTransportError("Session ended.")
            val wire = wireId(peerIdHex)
            if (wire == null || !peers.containsKey(wire)) throw ChatTransportError("Unknown peer.")
            val current = connectionPeer
            if (current != null) {
                if (current != wire) throw ChatTransportError(OTHER_PEER)
                return
            }
            // The link elects and connects by itself when it next hears the peer.
            if (connection is ChatConnectionState.Disconnected) setConnection(ChatConnectionState.Connecting)
        }
    }

    override val connectedPeerIdHex: String?
        get() = synchronized(lock) { connectionPeer?.let(::hex32) }

    override suspend fun disconnect() {
        val drain =
            synchronized(lock) {
                if (terminal) return
                terminate(ChatReasons.DISCONNECTED, ChatReasons.USER_INITIATED)
                true
            }
        if (drain) withContext(NonCancellable) { drainAndShutDown() }
    }

    override suspend fun send(content: ChatContent): String = enqueue(content, onlyTo = null)

    override suspend fun send(content: ChatContent, onlyTo: String): String = enqueue(content, onlyTo)

    private fun enqueue(content: ChatContent, onlyTo: String?): String =
        synchronized(lock) {
            if (terminal) throw ChatTransportError("Session ended.")
            val local = localWireId
            val scope = scopeConnection
            if (connection != ChatConnectionState.Connected || local == null || scope == null) {
                throw ChatTransportError("Not connected.")
            }
            if (onlyTo != null && connectionPeer != wireId(onlyTo)) throw ChatTransportError(OTHER_PEER)
            val messageId = randomBytes(ChatEnvelopeCodec.ID_LEN)
            val envelope = ChatEnvelope(ChatEnvelopeCodec.VERSION, messageId, null, wireBytes(local), nextSequence, content)
            val encoded =
                try {
                    ChatEnvelopeCodec.encode(envelope)
                } catch (e: ChatEnvelopeError) {
                    throw ChatTransportError(
                        if (e is ChatEnvelopeError.OversizeBody) "Message too long." else "Message has something that can't be sent.",
                    )
                }
            if (encoded.size > port.maxMessageBytes) throw ChatTransportError("Message too large for the link.")
            // Its sequence number holds for this connection only, so it must not go out on a later one.
            when (val result = port.send(encoded, scope)) {
                is LinkSendResult.Accepted -> {
                    val idHex = messageId.toHexString()
                    outgoing += Outgoing(idHex, result.command, sha256(encoded), nextSequence, encoded.size)
                    nextSequence += 1
                    bus.emit { ChatEvent.MessageStatusChanged(it, idHex, ChatMessageDisplayStatus.Queued) }
                    idHex
                }
                LinkSendResult.Busy -> throw ChatTransportError("The link is busy. Try again in a moment.")
                is LinkSendResult.Refused -> throw ChatTransportError("The link refused the message.")
            }
        }

    override suspend fun cancelSend(messageIdHex: String) {
        synchronized(lock) {
            if (terminal) return
            val message = outgoing.firstOrNull { it.idHex == messageIdHex } ?: return
            if (message.terminal) return
            message.cancelRequested = true
            if (message.transfer != 0L) message.cancelQueued = port.cancel(message.transfer)
            // The outcome is the transfer's terminal event: failed(cancelled), or delivered when the
            // receipt was already coming (a cancel cannot recall what the peer has).
        }
    }

    // ---------------- Pump and diagnostics ----------------

    /** Services the link once; false once the link has been shut down. */
    fun pumpOnce(): Boolean =
        synchronized(lock) {
            if (portShutDown) return false
            val wasTerminal = terminal
            serviceLocked()
            // Lets go of the microphone and speaker. Not awaited: stopping also cancels the pump that calls this.
            if (terminal && !wasTerminal) scope.launch { stop() }
            true
        }

    val connectionState: ChatConnectionState
        get() = synchronized(lock) { connection }

    fun microphone(): Map<String, String> = synchronized(lock) { if (portShutDown) emptyMap() else port.microphone() }

    fun diagnostics(): Diagnostics =
        synchronized(lock) {
            Diagnostics(
                outbound =
                    outgoing.map {
                        val (status, reason) = statusName(it.status)
                        OutboundRecord(it.idHex, it.sequence, it.sha256.toHexString(), it.bytes, status, reason, it.transfer, it.linkOutcome)
                    },
                inbound = inbound.toList(),
                localWireIdHex = localWireId?.let(::hex32),
                connectionPeerIdHex = connectionPeer?.let(::hex32),
                droppedEnvelopes = LinkedHashMap(dropped),
                inboundTransfersLost = inboundTransfersLost,
                linkEventsLost = linkEventsLost,
                startRequested = started,
                linkLifecycle = linkLifecycle,
                linkLifecycleReason = linkLifecycleReason,
                linkRejections = linkRejections.toList(),
                linkCounters = if (portShutDown) emptyMap() else port.counters(),
                peersHeard = presentPeers.size,
            )
        }

    // ---------------- Internals (lock held) ----------------

    private fun serviceLocked() {
        port.service()
        while (true) handle(port.pollEvent() ?: break)
        // Cancels the link's full command queue refused earlier.
        for (m in outgoing) {
            if (m.cancelRequested && !m.cancelQueued && m.transfer != 0L && !m.terminal) m.cancelQueued = port.cancel(m.transfer)
        }
        // Complete messages whose events were lost to a full event queue.
        while (true) {
            val entry = port.mailboxPeek() ?: break
            val bytes = port.claim(entry.transfer) ?: break
            deliver(bytes, entry.transfer, entry.peerWireId, entry.connection)
        }
        // A lost event may have said that the connection changed, and the link does not repeat it. Going on
        // could mean refusing every message, so the session ends; what had arrived was handed over above.
        if (linkEventsLost > 0 && !terminal) {
            if (!failureShown) emit { ChatEvent.ClientFailed(it, "The app fell behind and lost track of the connection.") }
            terminate("linkEventsLost", "linkEventsLost")
        }
    }

    private fun handle(e: LinkEvent) {
        when (e.kind) {
            LinkCodes.EVENT_LIFECYCLE -> {
                linkLifecycle = e.state
                linkLifecycleReason = LinkCodes.sessionReasonName(e.reason)
                if (e.state == LinkCodes.LIFECYCLE_FAILED) {
                    goodbye = false
                    failureShown = true
                    emit { ChatEvent.ClientFailed(it, LinkCodes.sessionReasonName(e.reason)) }
                }
            }
            LinkCodes.EVENT_PEER_FOUND -> {
                if (e.localWireId != 0L) localWireId = e.localWireId
                observePeer(e.peerWireId, e.tick)
            }
            LinkCodes.EVENT_PEER_LOST ->
                if (presentPeers.remove(e.peerWireId)) {
                    emit { ChatEvent.PeerLost(it, hex32(e.peerWireId), LinkCodes.sessionReasonName(e.reason)) }
                }
            LinkCodes.EVENT_CONNECTION -> handleConnection(e)
            LinkCodes.EVENT_TRANSFER ->
                if (e.direction == LinkCodes.DIRECTION_OUTBOUND) {
                    handleOutbound(e)
                } else if (e.state == LinkCodes.TRANSFER_TERMINAL) {
                    if (e.outcome == LinkCodes.OUTCOME_RECEIVED) {
                        // Checked against the connection it came over, which may already have ended: the
                        // link reports the end first when both fall in one service, or when its mailbox
                        // was full.
                        port.claim(e.transfer)?.let { deliver(it, e.transfer, e.peerWireId, e.connection) }
                    } else {
                        inboundTransfersLost += 1
                    }
                }
            LinkCodes.EVENT_COMMAND_REJECTED -> {
                val message = outgoing.firstOrNull { it.command != 0L && it.command == e.command }
                if (message != null) {
                    finish(message, ChatMessageDisplayStatus.Failed(LinkCodes.reasonName(e.reason)), "rejected")
                } else {
                    if (e.reason == LinkCodes.REASON_NOT_CONNECTED) goodbye = false // nobody to tell
                    linkRejections += "command ${e.command}: ${LinkCodes.reasonName(e.reason)} status ${e.status}"
                }
            }
            LinkCodes.EVENT_EVENTS_LOST -> {
                linkEventsLost += maxOf(e.value, 1L)
                // A lost event may have been a send's rejection or outcome, which will never come
                // again: without that evidence no open message can be shown as anything but failed.
                for (m in outgoing) if (!m.terminal) finish(m, ChatMessageDisplayStatus.Failed("linkEventsLost"), "unknown")
            }
        }
    }

    private fun observePeer(wire: Long, tick: Long) {
        if (wire == 0L || wire in presentPeers) return
        val peer = ChatPeer(wireBytes(wire), tick)
        peers[wire] = peer
        presentPeers += wire
        emit { ChatEvent.PeerFound(it, peer) }
    }

    private fun handleConnection(e: LinkEvent) {
        if (e.localWireId != 0L) localWireId = e.localWireId
        when (e.state) {
            LinkCodes.CONNECTION_ESTABLISHING -> {
                connectionPeer = e.peerWireId
                observePeer(e.peerWireId, e.tick)
                if (connection != ChatConnectionState.Connecting) setConnection(ChatConnectionState.Connecting)
            }
            LinkCodes.CONNECTION_ACTIVE -> {
                if (scopeConnection != e.connection) {
                    // A new connection is a new sequence scope at both ends.
                    scopeConnection = e.connection
                    nextSequence = 1
                }
                connectionPeer = e.peerWireId
                observePeer(e.peerWireId, e.tick)
                setConnection(ChatConnectionState.Connected)
            }
            LinkCodes.CONNECTION_CLOSED, LinkCodes.CONNECTION_FAILED -> {
                connectionPeer = null
                goodbye = false
                val reason = if (e.reason == 0) ChatReasons.TRANSPORT_FAULT else LinkCodes.reasonName(e.reason)
                setConnection(ChatConnectionState.Disconnected(reason))
            }
        }
    }

    private fun handleOutbound(e: LinkEvent) {
        val message = outgoing.firstOrNull { it.command != 0L && it.command == e.command } ?: return
        if (e.transfer != 0L && message.transfer == 0L) {
            message.transfer = e.transfer
            if (message.cancelRequested && !message.terminal) message.cancelQueued = port.cancel(e.transfer)
        }
        when (e.state) {
            LinkCodes.TRANSFER_RENDERING ->
                if (message.status == ChatMessageDisplayStatus.Queued) {
                    message.status = ChatMessageDisplayStatus.Transmitting
                    emit { ChatEvent.MessageStatusChanged(it, message.idHex, ChatMessageDisplayStatus.Transmitting) }
                }
            LinkCodes.TRANSFER_TERMINAL -> {
                val outcome = LinkCodes.outcomeName(e.outcome)
                if (e.outcome == LinkCodes.OUTCOME_RECEIPT_CONFIRMED) {
                    // Delivered only with the link's evidence that the peer holds exactly these bytes.
                    val ok = e.sha256 != null && e.sha256 == message.sha256.toHexString()
                    finish(message, if (ok) ChatMessageDisplayStatus.Delivered else ChatMessageDisplayStatus.Failed("integrity"), outcome)
                } else {
                    finish(message, ChatMessageDisplayStatus.Failed(outboundFailureReason(e)), outcome)
                }
            }
        }
    }

    private fun finish(message: Outgoing, status: ChatMessageDisplayStatus, linkOutcome: String) {
        if (message.terminal) return
        message.status = status
        message.linkOutcome = linkOutcome
        emit { ChatEvent.MessageStatusChanged(it, message.idHex, status) }
    }

    /** A complete message from the mailbox: hostile until the decoder and the checks accept it.
     * [peer] and [scope] are the peer and the connection it came over. */
    private fun deliver(bytes: ByteArray, transfer: Long, peer: Long, scope: Long) {
        fun drop(cause: String) {
            dropped[cause] = (dropped[cause] ?: 0) + 1
        }
        if (terminal) return drop("afterDisconnect")
        if (bytes.size > ChatEnvelopeCodec.MAX_ANY_ENVELOPE_LEN) return drop("oversize")
        val envelope =
            try {
                ChatEnvelopeCodec.decode(bytes)
            } catch (e: ChatEnvelopeError) {
                return drop("envelope.${e.errorName}")
            }
        if (!envelope.senderId.contentEquals(wireBytes(peer))) return drop("senderMismatch")
        val idHex = envelope.messageId.toHexString()
        if (idHex in deliveredIds) return drop("duplicate")
        // An id already used by one of our own messages would make two rows with one key.
        if (outgoing.any { it.idHex == idHex }) return drop("idCollision")
        val sender = envelope.senderId.toHexString()
        val last = lastDelivered[scope] ?: 0L
        // Sequences are unsigned 64-bit on the wire.
        if (java.lang.Long.compareUnsigned(envelope.sequence, last) <= 0) return drop("staleSequence")
        // A forged envelope with a huge sequence would make every later real one stale.
        if (java.lang.Long.compareUnsigned(envelope.sequence - last, MAX_SEQUENCE_JUMP) > 0) return drop("sequenceJump")
        if (java.lang.Long.compareUnsigned(envelope.sequence, last + 1) > 0) {
            // Nothing below this layer retransmits: a skipped sequence will not arrive later.
            emit { ChatEvent.MessageGap(it, last + 1, envelope.sequence - 1) }
        }
        lastDelivered[scope] = envelope.sequence
        deliveredIds += idHex
        inbound += InboundRecord(idHex, envelope.sequence, sender, sha256(bytes).toHexString(), bytes.size, transfer)
        val message =
            ChatMessage(
                envelope.messageId, envelope.sequence, ChatMessage.Direction.INCOMING, envelope.content, sender,
                nowWallClockMs(), ChatMessageDisplayStatus.Delivered,
            )
        emit { ChatEvent.MessageReceived(it, message) }
    }

    /** CONTRACT.md 2's terminal sweep, then the link's goodbye or stop; nothing is emitted afterwards. */
    private fun terminate(statusReason: String, connectionReason: String) {
        for (message in outgoing) {
            if (!message.terminal) finish(message, ChatMessageDisplayStatus.Failed(statusReason), message.linkOutcome ?: "abandoned")
        }
        val connected = connection == ChatConnectionState.Connected
        val alreadyDisconnected = connection is ChatConnectionState.Disconnected
        // stop() emits its state only when not already disconnected; disconnect() always does.
        if (!(alreadyDisconnected && connectionReason == ChatReasons.STOPPED)) {
            setConnection(ChatConnectionState.Disconnected(connectionReason))
        }
        terminal = true
        goodbye = started && connected
        askLinkToEnd()
    }

    /** Without the goodbye the other device shows this one as connected until it has heard nothing for minutes.
     * A command that a full queue refused is given again by the next call. */
    private fun askLinkToEnd() {
        if (!started) return
        if (goodbye) {
            if (!goodbyeAccepted) goodbyeAccepted = port.disconnect()
        } else if (!stopAccepted) {
            stopAccepted = port.stop()
        }
    }

    /** Services the link (emitting nothing) until it reports stopped or the timeout runs out, with
     * the audio still running so the transmitter drains, then shuts the port down. */
    private suspend fun drainAndShutDown() {
        val goodbyeDeadline = System.nanoTime() + goodbyeTimeoutMs * 1_000_000
        var deadline = goodbyeDeadline + stopTimeoutMs * 1_000_000
        while (System.nanoTime() < deadline) {
            val done =
                synchronized(lock) {
                    if (portShutDown || !started) {
                        true
                    } else {
                        if (System.nanoTime() >= goodbyeDeadline) goodbye = false
                        if (!goodbye) deadline = minOf(deadline, System.nanoTime() + stopTimeoutMs * 1_000_000)
                        askLinkToEnd()
                        serviceLocked()
                        port.lifecycle() == LinkCodes.LIFECYCLE_STOPPED
                    }
                }
            if (done) break
            delay(10)
        }
        // The link counts a sound as played once it has handed it over; closing the speaker cuts off the rest.
        if (synchronized(lock) { goodbyeAccepted && !portShutDown }) delay(SPEAKER_DELAY_MS)
        synchronized(lock) {
            if (!portShutDown) {
                portShutDown = true
                port.shutdown()
            }
        }
    }

    private fun setConnection(state: ChatConnectionState) {
        if (terminal) return
        connection = state
        emit { ChatEvent.ConnectionChanged(it, state) }
    }

    private fun emit(build: (Long) -> ChatEvent) {
        if (terminal || finished) return
        bus.emit(build)
    }

    companion object {
        /** The largest forward jump in a sender's sequence that is accepted (and shown as a gap). */
        const val MAX_SEQUENCE_JUMP = 1024L

        /** Longer than a phone's speaker lags behind what it was given. */
        private const val SPEAKER_DELAY_MS = 300L

        fun wireBytes(wire: Long): ByteArray =
            byteArrayOf((wire shr 24).toByte(), (wire shr 16).toByte(), (wire shr 8).toByte(), wire.toByte())

        private const val OTHER_PEER = "A different device is connected now."

        fun wireId(hex: String): Long? = if (hex.length == 8) hex.toLongOrNull(16) else null

        fun hex32(wire: Long): String = String.format(java.util.Locale.ROOT, "%08x", wire and 0xFFFFFFFFL)

        fun sha256(bytes: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(bytes)

        fun outboundFailureReason(e: LinkEvent): String =
            when (e.outcome) {
                LinkCodes.OUTCOME_PARTIAL -> "partial"
                LinkCodes.OUTCOME_CANCELLED -> ChatReasons.CANCELLED
                LinkCodes.OUTCOME_UNCONFIRMED -> "unconfirmed"
                LinkCodes.OUTCOME_BEST_EFFORT_COMPLETE -> ChatReasons.NO_ACKNOWLEDGMENT
                // No receipt in time, or none after every retransmission round the link allows.
                else ->
                    if (e.reason == 1 || e.reason == 19) ChatReasons.NO_ACKNOWLEDGMENT
                    else LinkCodes.reasonName(e.reason)
            }

        fun statusName(status: ChatMessageDisplayStatus): Pair<String, String?> =
            when (status) {
                ChatMessageDisplayStatus.Queued -> "queued" to null
                ChatMessageDisplayStatus.Transmitting -> "transmitting" to null
                ChatMessageDisplayStatus.Delivered -> "delivered" to null
                is ChatMessageDisplayStatus.Failed -> "failed" to status.reason
            }
    }
}

/** The contract's reason literals this adapter uses (CONTRACT.md 1.2 and 2). */
object ChatReasons {
    const val STOPPED = "stopped"
    const val DISCONNECTED = "disconnected"
    const val USER_INITIATED = "userInitiated"
    const val NO_ACKNOWLEDGMENT = "noAcknowledgment"
    const val TRANSPORT_FAULT = "transportFault"
    const val CANCELLED = "cancelled"
}
