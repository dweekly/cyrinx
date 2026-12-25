package com.dweekly.cyrinx.messaging

import android.content.Context
import android.os.Build
import com.dweekly.cyrinx.audio.AudioRecordCapture
import com.dweekly.cyrinx.audio.AudioTrackRender
import com.dweekly.cyrinx.audio.CaptureRequest
import com.dweekly.cyrinx.audio.CaptureSource
import com.dweekly.cyrinx.audio.CaptureUnavailableException
import com.dweekly.cyrinx.audio.LiveLink
import com.dweekly.cyrinx.audio.LiveLinkAudio
import com.dweekly.cyrinx.audio.PcmEncoding
import com.dweekly.cyrinx.audio.RenderRequest
import com.dweekly.cyrinx.messaging.SoundMessenger.StartException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.yield
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.concurrent.thread

/** What carries a messenger's sound: a phone's microphone and speaker, or the joined pair. */
internal interface MessengerSound {
    /** Whether the messenger has to serve its link by itself, against the real clock. */
    val needsPump: Boolean

    /** Opens the sound and a link on it. Whatever was opened is closed again when it throws. */
    fun open(configuration: SoundMessenger.Configuration): MessengerLink

    /** Why the sound can't go on, or null. */
    fun problem(): String?
}

/** Takes every step, also after one has failed, and then throws the first failure. */
internal fun doAll(steps: List<() -> Any?>) {
    var first: Throwable? = null
    for (step in steps) {
        try {
            step()
        } catch (t: Throwable) {
            first = first ?: t
        }
    }
    first?.let { throw it }
}

/**
 * Stops the audio threads with [stop], which says whether they ended in the given milliseconds, and only then
 * takes the steps of [release], since a thread may be using its device. One that is stuck is waited for in the
 * background, and both devices stay taken until it ends.
 */
internal fun closeSound(stop: (Long) -> Boolean, release: List<() -> Any?>) {
    var trouble: Throwable? = null
    val ended = try {
        stop(5_000)
    } catch (t: Throwable) {
        trouble = t
        stop(5_000) // the devices were told to stop; this only waits for the threads
    }
    if (ended) {
        doAll(release)
    } else {
        thread(name = "cyrinx-messaging-close", isDaemon = true) {
            runCatching {
                while (!stop(60_000)) Unit
                doAll(release)
            }
        }
        trouble = trouble ?: IllegalStateException("an audio thread is stuck")
    }
    trouble?.let { throw it }
}

internal class PhoneSound(private val context: Context) : MessengerSound {
    override val needsPump = true

    @Volatile private var audio: LiveLinkAudio? = null

    override fun open(configuration: SoundMessenger.Configuration): MessengerLink {
        // cyrinx-audio describes the microphone in use with AudioDeviceInfo.getAddress.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            throw StartException(StartException.Reason.NOT_SUPPORTED_HERE, "Live sound needs Android 9 or newer.")
        }
        val opened = ArrayList<() -> Unit>() // to undo, last one first
        fun undo(why: Throwable) = try {
            doAll(opened.asReversed())
        } catch (t: Throwable) {
            why.addSuppressed(t)
        }
        try {
            val capture = AudioRecordCapture.open(context, CaptureRequest(48_000, CHANNELS, CaptureSource.UNPROCESSED, true))
            opened += capture::release
            val render = AudioTrackRender.open(RenderRequest(48_000))
            opened += render::release
            val link = LiveLink(LiveMessengerLink.config(configuration, CHANNELS))
            opened += link::close
            val audio = LiveLinkAudio(link, capture, render)
            val closeAudio = { closeSound(audio::stop, listOf(render::release, capture::release)) }
            opened.clear()
            opened += listOf(link::close, closeAudio)
            audio.start()
            this.audio = audio
            return LiveMessengerLink(link, closeAudio)
        } catch (e: CaptureUnavailableException) {
            undo(e)
            val refused = e.reason == CaptureUnavailableException.Reason.PERMISSION_DENIED
            throw StartException(
                if (refused) StartException.Reason.MICROPHONE_REFUSED else StartException.Reason.SOUND_UNAVAILABLE,
                if (refused) "The app may not use the microphone. Ask for RECORD_AUDIO first." else "The microphone can't be used: ${e.message}",
            )
        } catch (t: Throwable) {
            undo(t)
            throw t
        }
    }

    override fun problem(): String? = audio?.failure

    private companion object {
        /** Two microphones, which receive better than one. */
        const val CHANNELS = 2
    }
}

/**
 * The perfect, silent air of [SoundMessenger.pair]: each end hears exactly what the other plays, without
 * delay, in steps of 10 ms. One coroutine carries the sound and serves both messengers in turn, so
 * how fast the machine is does not matter. It ends when both have stopped.
 */
internal class JoinedAir {
    private class Side(val link: LiveLink) {
        val played: ByteBuffer = buffer()
        val heard: ByteBuffer = buffer()

        init {
            link.bindRender(played, PcmEncoding.FLOAT, STEP)
            link.bindCapture(heard, PcmEncoding.FLOAT, STEP)
        }

        private fun buffer() = ByteBuffer.allocateDirect(STEP * 4).order(ByteOrder.nativeOrder())
    }

    /** Guards the rest. Held while a link plays or hears, and by [detach] before a link is freed. */
    private val lock = Any()
    private val sides = arrayOfNulls<Side>(2)
    private val started = booleanArrayOf(false, false)
    private var running = false
    private lateinit var messengers: List<SoundMessenger>

    inner class End(private val index: Int) : MessengerSound {
        override val needsPump = false

        override fun open(configuration: SoundMessenger.Configuration): MessengerLink {
            val link = LiveLink(LiveMessengerLink.config(configuration, channels = 1))
            attach(index, Side(link))
            return LiveMessengerLink(link) { detach(index) }
        }

        override fun problem(): String? = null
    }

    fun connect(a: SoundMessenger, b: SoundMessenger) {
        messengers = listOf(a, b)
    }

    private fun attach(index: Int, side: Side) {
        synchronized(lock) {
            sides[index] = side
            started[index] = true
            if (running) return
            running = true
        }
        CoroutineScope(SupervisorJob() + Dispatchers.Default).launch {
            while (step()) {
                for (messenger in messengers) messenger.update()
                // Alone, one end would only race through its waiting time. Without the yield, a few pairs at
                // once would keep every thread and starve their readers.
                if (synchronized(lock) { started[0] && started[1] }) yield() else delay(10)
            }
        }
    }

    private fun detach(index: Int) = synchronized(lock) { sides[index] = null }

    /** Carries 10 ms of sound. False when both ends are gone. */
    private fun step(): Boolean =
        synchronized(lock) {
            for (side in sides) side?.link?.render(STEP)
            for ((index, side) in sides.withIndex()) {
                if (side == null) continue
                val other = sides[1 - index]
                for (offset in 0 until STEP * 4 step 4) side.heard.putInt(offset, other?.played?.getInt(offset) ?: 0)
                side.link.push(STEP)
            }
            running = sides.any { it != null }
            running
        }

    private companion object {
        const val STEP = 480 // 10 ms
    }
}
