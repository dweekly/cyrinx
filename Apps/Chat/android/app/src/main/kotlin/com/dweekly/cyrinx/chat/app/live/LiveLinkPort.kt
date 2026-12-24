package com.dweekly.cyrinx.chat.app.live

import android.content.Context
import com.dweekly.cyrinx.audio.AudioRecordCapture
import com.dweekly.cyrinx.audio.AudioTrackRender
import com.dweekly.cyrinx.audio.CaptureRequest
import com.dweekly.cyrinx.audio.CaptureSource
import com.dweekly.cyrinx.audio.CyrinxException
import com.dweekly.cyrinx.audio.CyrinxStatus
import com.dweekly.cyrinx.audio.LinkConfig
import com.dweekly.cyrinx.audio.LinkEvent
import com.dweekly.cyrinx.audio.LiveLink
import com.dweekly.cyrinx.audio.LiveLinkAudio
import com.dweekly.cyrinx.audio.RenderRequest
import java.security.SecureRandom

/**
 * A [LinkPort] over one cyrinx-audio [LiveLink]. [shutdown] runs [beforeDestroy] (stop the audio,
 * or detach from a simulated channel) and then closes the link.
 *
 * The Kotlin binding has no `cyrinx_link_mailbox_peek`, so [mailboxPeek] lists the transfers whose
 * `received` events this port has seen; a message whose events were lost to a full event queue
 * stays in the link's mailbox (Apps/Chat/LIVE.md lists this gap).
 */
class LiveLinkPort(
    val link: LiveLink,
    private val beforeDestroy: () -> Unit = {},
) : LinkPort {
    private val received = ArrayDeque<Pair<Long, Int>>()
    private var destroyed = false

    override val maxMessageBytes: Int = link.config.maxMessageBytes

    override fun start(): Boolean = link.start() == LinkCodes.STATUS_OK

    override fun stop(): Boolean = link.stop() == LinkCodes.STATUS_OK

    override fun send(payload: ByteArray): LinkSendResult =
        try {
            LinkSendResult.Accepted(link.send(payload))
        } catch (e: CyrinxException) {
            if (e.status == CyrinxStatus.BUSY) LinkSendResult.Busy else LinkSendResult.Refused(e.status)
        }

    override fun cancel(transfer: Long): Boolean = link.cancel(transfer) == LinkCodes.STATUS_OK

    override fun service() {
        link.service()
    }

    override fun pollEvent(): LinkEvent? {
        val event = link.pollEvent() ?: return null
        if (event.kind == LinkCodes.EVENT_TRANSFER && event.direction == LinkCodes.DIRECTION_INBOUND &&
            event.state == LinkCodes.TRANSFER_TERMINAL && event.outcome == LinkCodes.OUTCOME_RECEIVED
        ) {
            received.addLast(event.transfer to event.bytes.toInt())
        }
        return event
    }

    override fun mailboxPeek(): Pair<Long, Int>? = received.firstOrNull()

    override fun claim(transfer: Long): ByteArray? {
        received.removeAll { it.first == transfer }
        return link.claim(transfer)
    }

    override fun counters(): Map<String, Long> = link.snapshot()

    override fun lifecycle(): Int = link.snapshot()["lifecycle"]?.toInt() ?: LinkCodes.LIFECYCLE_FAILED

    override fun shutdown() {
        if (destroyed) return
        destroyed = true
        beforeDestroy()
        link.close()
    }

    companion object {
        /**
         * The phone sends profile 14 and a Mac 12 (cyrinx-air-link). Each listens for both, so two
         * phones can also find each other (issue #230).
         */
        const val TX_PROFILE = 14
        const val RX_PROFILE = 12
        const val SECOND_RX_PROFILE = 14

        /** Room for the largest chat envelope, a picture part of 32,139 bytes. */
        const val CHAT_MAX_MESSAGE_BYTES = 32_768

        fun chatConfig(
            channels: Int,
            seed: Long,
            txProfile: Int = TX_PROFILE,
            rxProfile: Int = RX_PROFILE,
            secondRxProfile: Int = SECOND_RX_PROFILE,
        ): LinkConfig =
            LinkConfig(
                txProfile, rxProfile, channels, seed, maxMessageBytes = CHAT_MAX_MESSAGE_BYTES,
                secondRxProfile = secondRxProfile,
            )

        /** What the Mac chat uses (`ChatLinkProfiles.mac` in CLinkPort.swift), for a simulated Mac. */
        fun macConfig(channels: Int, seed: Long): LinkConfig = chatConfig(channels, seed, 12, 14, 12)

        fun randomSeed(): Long {
            var seed = 0L
            while (seed == 0L) seed = SecureRandom().nextLong()
            return seed
        }

        /**
         * Opens the microphone (stereo, unprocessed source, as the HIL `link` command does) and the
         * speaker, creates the link and starts the audio threads. The caller must hold
         * RECORD_AUDIO; [com.dweekly.cyrinx.audio.CaptureUnavailableException] says why capture
         * could not open. Everything opened is released if a later step fails.
         */
        fun open(context: Context, channels: Int = 2): LiveLinkPort {
            // cyrinx-audio describes the capture route with AudioDeviceInfo.getAddress (API 28).
            check(android.os.Build.VERSION.SDK_INT >= 28) { "live audio needs API 28" }
            val capture =
                AudioRecordCapture.open(context, CaptureRequest(48_000, channels, CaptureSource.UNPROCESSED, true))
            try {
                val render = AudioTrackRender.open(RenderRequest(48_000))
                try {
                    val link = LiveLink(chatConfig(channels, randomSeed()))
                    try {
                        val audio = LiveLinkAudio(link, capture, render)
                        audio.start()
                        return LiveLinkPort(link) {
                            audio.stop()
                            render.release()
                            capture.release()
                        }
                    } catch (t: Throwable) {
                        link.close()
                        throw t
                    }
                } catch (t: Throwable) {
                    render.release()
                    throw t
                }
            } catch (t: Throwable) {
                capture.release()
                throw t
            }
        }
    }
}
