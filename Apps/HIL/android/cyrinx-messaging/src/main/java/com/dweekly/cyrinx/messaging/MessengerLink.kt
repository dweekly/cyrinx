package com.dweekly.cyrinx.messaging

import com.dweekly.cyrinx.audio.CyrinxException
import com.dweekly.cyrinx.audio.CyrinxStatus
import com.dweekly.cyrinx.audio.LinkConfig
import com.dweekly.cyrinx.audio.LinkEvent
import com.dweekly.cyrinx.audio.LiveLink
import java.security.SecureRandom

/** What [SoundMessenger] needs of a C live link. It makes every call, one at a time. */
internal interface MessengerLink {
    fun start(): Boolean

    /** The command's number, or null when the link's queue is full. */
    fun send(message: ByteArray, connection: Long): Long?

    /** This and the next two: false when the link's queue is full. */
    fun cancel(transfer: Long): Boolean
    fun disconnect(): Boolean
    fun stop(): Boolean

    fun service(): Boolean
    fun nextEvent(): LinkEvent?

    /**
     * Takes the oldest received message, or null when none is waiting or it came over a connection later
     * than [through].
     */
    fun nextMessage(through: Long): ReceivedMessage?
    fun state(): LinkState

    /** Stops the sound, then frees the link. */
    fun close()
}

internal class ReceivedMessage(val bytes: ByteArray, val connection: Long, val peer: Long)

/** The link as of the last `service`. [tick] is its clock, in milliseconds of sound. */
internal data class LinkState(val tick: Long, val stopped: Boolean, val failed: Boolean, val connectionOpen: Boolean)

internal class LiveMessengerLink(val link: LiveLink, private val stopSound: () -> Unit) : MessengerLink {
    override fun start() = link.start() == CyrinxStatus.OK

    override fun send(message: ByteArray, connection: Long): Long? =
        try {
            link.send(message, connection = connection)
        } catch (e: CyrinxException) {
            if (e.status == CyrinxStatus.BUSY) null else throw e
        }

    override fun cancel(transfer: Long) = link.cancel(transfer) == CyrinxStatus.OK
    override fun disconnect() = link.disconnect() == CyrinxStatus.OK
    override fun stop() = link.stop() == CyrinxStatus.OK
    override fun service() = link.service() == CyrinxStatus.OK
    override fun nextEvent() = link.pollEvent()

    override fun nextMessage(through: Long): ReceivedMessage? {
        val entry = link.mailboxPeek() ?: return null
        if (entry.connection > through) return null
        val bytes = link.claim(entry.transfer) ?: return null
        return ReceivedMessage(bytes, entry.connection, entry.peerWireId)
    }

    override fun state(): LinkState {
        val snapshot = link.snapshot()
        val lifecycle = snapshot["lifecycle"]?.toInt()
        val connection = snapshot["connection_state"]?.toInt()
        return LinkState(
            tick = snapshot["tick"] ?: 0,
            stopped = lifecycle == LinkCodes.LIFECYCLE_STOPPED,
            failed = lifecycle == null || lifecycle == LinkCodes.LIFECYCLE_FAILED,
            connectionOpen = connection == LinkCodes.CONNECTION_ACTIVE || connection == LinkCodes.CONNECTION_ESTABLISHING,
        )
    }

    override fun close() {
        try {
            stopSound()
        } finally {
            link.close()
        }
    }

    companion object {
        /**
         * The only place that knows the sound formats. A computer prefers to send 12 and a phone 14, and both
         * listen for both, so that any two devices can exchange messages. The link adds the short format 17 by
         * itself (docs/LIVE_LINK.md).
         */
        fun config(configuration: SoundMessenger.Configuration, channels: Int): LinkConfig {
            val (send, other) = when (configuration.device) {
                SoundMessenger.Device.COMPUTER -> 12 to 14
                SoundMessenger.Device.PHONE -> 14 to 12
            }
            var seed = 0L
            while (seed == 0L) seed = SecureRandom().nextLong()
            return LinkConfig(
                txProfile = send, rxProfile = other, channels = channels, seed = seed,
                maxMessageBytes = configuration.maxMessageBytes, secondRxProfile = send,
            )
        }
    }
}

/** The values of cyrinx_link.h and cyrinx_session.h used here; LinkCodesTest compares them. */
internal object LinkCodes {
    /** The number of a link's first command, which here is always the start. */
    const val START_COMMAND = 1L

    const val EVENT_PEER_FOUND = 2
    const val EVENT_PEER_LOST = 3
    const val EVENT_CONNECTION = 4
    const val EVENT_TRANSFER = 5
    const val EVENT_COMMAND_REJECTED = 6
    const val EVENT_EVENTS_LOST = 7

    const val CONNECTION_ESTABLISHING = 1
    const val CONNECTION_ACTIVE = 2
    const val CONNECTION_CLOSED = 3
    const val CONNECTION_FAILED = 4

    const val DIRECTION_OUTBOUND = 1
    const val TRANSFER_ACCEPTED = 1
    const val TRANSFER_TERMINAL = 6

    const val OUTCOME_RECEIPT_CONFIRMED = 2
    const val OUTCOME_PARTIAL = 4
    const val OUTCOME_CANCELLED = 6
    const val OUTCOME_UNCONFIRMED = 7

    const val REASON_NONE = 0
    const val REASON_TIMEOUT = 1
    const val REASON_NOT_CONNECTED = 2
    const val REASON_REMOTE_REFUSED = 4
    const val REASON_STOPPED = 5
    const val REASON_CANCEL_BEFORE_RENDER = 7
    const val REASON_RETRIES_EXHAUSTED = 19
    const val REASON_CONNECTION_ENDED = 20
    const val REASON_REMOTE_CLOSE = 22

    const val LIFECYCLE_STOPPED = 0
    const val LIFECYCLE_FAILED = 4

    fun outcome(outcome: Int, reason: Int): SoundMessenger.Outcome =
        when (outcome) {
            OUTCOME_RECEIPT_CONFIRMED -> SoundMessenger.Outcome.Delivered
            OUTCOME_UNCONFIRMED -> SoundMessenger.Outcome.Unconfirmed
            // Also when this end disconnects. What was already played may have arrived.
            OUTCOME_CANCELLED ->
                if (reason == REASON_CANCEL_BEFORE_RENDER) SoundMessenger.Outcome.Cancelled else SoundMessenger.Outcome.Unconfirmed
            OUTCOME_PARTIAL ->
                SoundMessenger.Outcome.NotDelivered(if (reason == REASON_NONE) SoundMessenger.Reason.Incomplete else reason(reason))
            else -> SoundMessenger.Outcome.NotDelivered(reason(reason))
        }

    fun reason(reason: Int): SoundMessenger.Reason =
        when (reason) {
            REASON_TIMEOUT, REASON_NOT_CONNECTED, REASON_STOPPED, REASON_CONNECTION_ENDED, REASON_REMOTE_CLOSE ->
                SoundMessenger.Reason.ConnectionEnded
            REASON_REMOTE_REFUSED -> SoundMessenger.Reason.Refused
            REASON_RETRIES_EXHAUSTED -> SoundMessenger.Reason.Incomplete
            else -> SoundMessenger.Reason.Other(reason)
        }
}
