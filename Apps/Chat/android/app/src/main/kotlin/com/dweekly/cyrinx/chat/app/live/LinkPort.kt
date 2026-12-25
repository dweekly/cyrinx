package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.audio.LinkEvent
import com.dweekly.cyrinx.audio.LinkMailboxEntry

/**
 * The part of the C live link's public API (cyrinx_link.h, through cyrinx-audio's [LiveLink])
 * the chat adapter uses: commands, service, events, the mailbox and the lifecycle. Nothing of the
 * link's stand-in protocol is visible, so the adapter survives the session engine replacing it.
 * Every call is a worker call; [LiveChatTransportClient] makes them one at a time under its lock.
 * [shutdown] stops whatever drives the link's clock (audio, or a simulated channel) and destroys
 * the link; nothing follows it.
 */
interface LinkPort {
    val maxMessageBytes: Int

    fun start(): Boolean

    fun stop(): Boolean

    /** Ends the connection and tells the other device, with a receipt still owed to it, at this end's next
     * turn; the connection's closed event follows. False when the command queue was full. */
    fun disconnect(): Boolean

    /** Queue a message with a receipt requested, to be sent only over [connection]. */
    fun send(payload: ByteArray, connection: Long): LinkSendResult

    /** False when the link's command queue was full (try again later). */
    fun cancel(transfer: Long): Boolean

    fun service()

    fun pollEvent(): LinkEvent?

    /** The oldest message in the mailbox and the connection it arrived on, or null. */
    fun mailboxPeek(): LinkMailboxEntry?

    /** The message's bytes, removed from the mailbox; null when the claim failed. */
    fun claim(transfer: Long): ByteArray?

    /** cyrinx_session_lifecycle_t from the snapshot. */
    fun lifecycle(): Int

    /** cyrinx_link_snapshot's counters by name, and with real audio [LinkCodes.LOST_FRAMES], for diagnostics;
     * empty when unavailable. */
    fun counters(): Map<String, Long> = emptyMap()

    /** How the platform says it opened the microphone, for diagnostics; empty without one. */
    fun microphone(): Map<String, String> = emptyMap()

    fun shutdown()
}

sealed class LinkSendResult {
    data class Accepted(val command: Long) : LinkSendResult()

    /** The link's command queue is full. */
    object Busy : LinkSendResult()

    data class Refused(val status: Int) : LinkSendResult()
}

/** cyrinx_link.h values the adapter uses; checked against the C header by LinkCodesTest. */
object LinkCodes {
    const val EVENT_LIFECYCLE = 1
    const val EVENT_PEER_FOUND = 2
    const val EVENT_PEER_LOST = 3
    const val EVENT_CONNECTION = 4
    const val EVENT_TRANSFER = 5
    const val EVENT_COMMAND_REJECTED = 6
    const val EVENT_EVENTS_LOST = 7

    /** Of a refused command: there is no such connection, or no longer. */
    const val REASON_NOT_CONNECTED = 2

    const val CONNECTION_ESTABLISHING = 1
    const val CONNECTION_ACTIVE = 2
    const val CONNECTION_CLOSED = 3
    const val CONNECTION_FAILED = 4

    const val DIRECTION_OUTBOUND = 1
    const val DIRECTION_INBOUND = 2

    const val TRANSFER_ACCEPTED = 1
    const val TRANSFER_RENDERING = 2
    const val TRANSFER_TERMINAL = 6

    const val OUTCOME_BEST_EFFORT_COMPLETE = 1
    const val OUTCOME_RECEIPT_CONFIRMED = 2
    const val OUTCOME_RECEIVED = 3
    const val OUTCOME_PARTIAL = 4
    const val OUTCOME_FAILED = 5
    const val OUTCOME_CANCELLED = 6

    /** Sent in full, never answered: the peer may hold it. */
    const val OUTCOME_UNCONFIRMED = 7

    const val LIFECYCLE_STOPPED = 0
    const val LIFECYCLE_FAILED = 4

    const val STATUS_OK = 0

    /** Counted by the audio threads, not the link: frames the platform dropped, at least. */
    const val LOST_FRAMES = "capture_frames_lost"

    /** CYRINX_LINK_REASON_* as the chat contract's free-text reasons (CONTRACT.md 1.2). */
    fun reasonName(reason: Int): String =
        when (reason) {
            0 -> "none"
            1 -> "timeout"
            2 -> "notConnected"
            3 -> "remoteIncomplete"
            4 -> "remoteRefused"
            5 -> "stopped"
            6 -> "transportFault"
            7, 8, 9 -> "cancelled"
            10 -> "superseded"
            11 -> "mailboxFull"
            12 -> "integrity"
            13 -> "tooLarge"
            14 -> "queueFull"
            15 -> "unknownTransfer"
            16 -> "alreadyTerminal"
            17 -> "lifecycle"
            18 -> "renderFailed"
            19 -> "retriesExhausted"
            20 -> "connectionEnded"
            21 -> "blockConflict"
            22 -> "remoteClose"
            23 -> "engine"
            else -> "linkReason$reason"
        }

    /** cyrinx_session_reason_t, for PEER_LOST and LIFECYCLE. */
    fun sessionReasonName(reason: Int): String =
        when (reason) {
            4 -> "transportFault"
            7 -> "stopped"
            15 -> "peerExpired"
            16 -> "runEnded"
            17 -> "peerEvicted"
            else -> "sessionReason$reason"
        }

    fun outcomeName(outcome: Int): String = LinkEvent.OUTCOMES.getOrElse(outcome) { "outcome$outcome" }
}
