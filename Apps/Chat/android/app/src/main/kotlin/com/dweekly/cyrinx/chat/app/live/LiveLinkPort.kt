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
import com.dweekly.cyrinx.audio.LinkMailboxEntry
import com.dweekly.cyrinx.audio.LiveLink
import com.dweekly.cyrinx.audio.LiveLinkAudio
import com.dweekly.cyrinx.audio.RenderRequest
import java.security.SecureRandom
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Semaphore

/**
 * A [LinkPort] over one cyrinx-audio [LiveLink]. [shutdown] runs [beforeDestroy] (stop the audio,
 * or detach from a simulated channel) and then closes the link.
 */
class LiveLinkPort(
    val link: LiveLink,
    private val lostFrames: (() -> Long)? = null,
    private val describeMicrophone: () -> Map<String, String> = { emptyMap() },
    private val beforeDestroy: () -> Unit = {},
) : LinkPort {
    private var destroyed = false

    override val maxMessageBytes: Int = link.config.maxMessageBytes

    override fun start(): Boolean = link.start() == LinkCodes.STATUS_OK

    override fun stop(): Boolean = link.stop() == LinkCodes.STATUS_OK

    override fun disconnect(): Boolean = link.disconnect() == LinkCodes.STATUS_OK

    override fun send(payload: ByteArray, connection: Long): LinkSendResult =
        try {
            LinkSendResult.Accepted(link.send(payload, connection = connection))
        } catch (e: CyrinxException) {
            if (e.status == CyrinxStatus.BUSY) LinkSendResult.Busy else LinkSendResult.Refused(e.status)
        }

    override fun cancel(transfer: Long): Boolean = link.cancel(transfer) == LinkCodes.STATUS_OK

    override fun service() {
        link.service()
    }

    override fun pollEvent(): LinkEvent? = link.pollEvent()

    override fun mailboxPeek(): LinkMailboxEntry? = link.mailboxPeek()

    override fun claim(transfer: Long): ByteArray? = link.claim(transfer)

    override fun counters(): Map<String, Long> =
        lostFrames?.let { link.snapshot() + (LinkCodes.LOST_FRAMES to it()) } ?: link.snapshot()

    override fun microphone(): Map<String, String> = describeMicrophone()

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
         * could not open. Everything opened is released if a later step fails. It lets an earlier session
         * finish first; cancelled meanwhile, it opens nothing.
         */
        suspend fun open(context: Context, channels: Int = 2): LiveLinkPort {
            // An earlier session may still be telling its device that it ended: two at once would talk over
            // each other. One that never lets go must not keep the person from chatting, so the wait ends.
            var alone = soundInUse.tryAcquire()
            var waitedMs = 0L
            while (!alone && waitedMs < 20_000) {
                delay(50)
                waitedMs += 50
                alone = soundInUse.tryAcquire()
            }
            val release = { if (alone) soundInUse.release() }
            try {
                return openAudio(context, channels, release)
            } catch (t: Throwable) {
                release()
                throw t
            }
        }

        private val soundInUse = Semaphore(1)

        private fun openAudio(context: Context, channels: Int, onClosed: () -> Unit): LiveLinkPort {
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
                        return LiveLinkPort(link, { audio.framesLost }, capture::describe) {
                            try {
                                audio.stop()
                                render.release()
                                capture.release()
                            } finally {
                                onClosed()
                            }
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
