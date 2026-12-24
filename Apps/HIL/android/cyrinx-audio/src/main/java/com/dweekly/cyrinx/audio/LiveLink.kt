package com.dweekly.cyrinx.audio

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

/** One event of the C live link (cyrinx_link.h, cyrinx_link_event_t). */
data class LinkEvent(
    /** What happened: [LIFECYCLE], [PEER_FOUND] and so on. The other fields depend on it. */
    val kind: Int,
    /** For a refused command, why; otherwise [CyrinxStatus.OK]. */
    val status: Int,
    val state: Int,
    /**
     * Why. For lifecycle and lost-peer events it is a `CYRINX_SESSION_REASON_*` code
     * (cyrinx_session.h), for the others a `CYRINX_LINK_REASON_*` code (cyrinx_link.h).
     */
    val reason: Int,
    /** How a finished message ended: an index into [OUTCOMES]. */
    val outcome: Int,
    val direction: Int,
    val role: Int,
    /** The other device's 4-byte id. Nothing proves who is using it. */
    val peerWireId: Long,
    val localWireId: Long,
    /** Pieces the message was cut into, or 0 when not known. */
    val fragmentsTotal: Int,
    /** Pieces sent (or, for a reliable message, acknowledged), or held when receiving. */
    val fragmentsValid: Int,
    val fragmentMask: Long,
    /** Event number, from 1. */
    val sequence: Long,
    /** The link's clock in milliseconds. It counts audio samples, not real time. */
    val tick: Long,
    /**
     * The id of the request that led to this event, or 0 when none. For a message this device sent,
     * it is what [LiveLink.send] returned.
     */
    val command: Long,
    /**
     * The id of the message on this link; 0 when none. Pass it to [LiveLink.cancel] for a message
     * being sent, or to [LiveLink.claim] for one that arrived whole.
     */
    val transfer: Long,
    val connection: Long,
    val peer: Long,
    /** Length of the message when known. */
    val bytes: Long,
    val sampleFirst: Long,
    val sampleEnd: Long,
    val value: Long,
    /** Hex SHA-256 of the message when the link has all of it, else null. */
    val sha256: String?,
) {
    val kindName: String get() = KINDS.getOrElse(kind) { kind.toString() }

    companion object {
        const val LIFECYCLE = 1
        const val PEER_FOUND = 2
        const val PEER_LOST = 3
        const val CONNECTION = 4
        const val TRANSFER = 5
        const val COMMAND_REJECTED = 6
        const val EVENTS_LOST = 7

        const val CONNECTION_ACTIVE = 2
        const val DIRECTION_OUTBOUND = 1
        const val DIRECTION_INBOUND = 2
        const val TRANSFER_TERMINAL = 6
        const val OUTCOME_RECEIPT_CONFIRMED = 2
        const val OUTCOME_RECEIVED = 3
        const val LIFECYCLE_STOPPED = 0

        val KINDS = listOf("none", "lifecycle", "peer-found", "peer-lost", "connection", "transfer", "rejected", "events-lost")
        val LIFECYCLES = listOf("stopped", "starting", "running", "stopping", "failed")
        val CONNECTIONS = listOf("none", "establishing", "active", "closed", "failed")
        val ROLES = listOf("none", "initiator", "responder")
        val TRANSFER_STATES = listOf("none", "accepted", "rendering", "rendered", "awaiting-receipt", "receiving", "terminal")
        val OUTCOMES = listOf("none", "best-effort-complete", "receipt-confirmed", "received", "partial", "failed", "cancelled", "unconfirmed")
    }
}

/** Settings of one link; zero or null selects the C default. */
data class LinkConfig(
    val txProfile: Int,
    val rxProfile: Int,
    val channels: Int,
    val seed: Long,
    val bearerMfsk: Boolean = false,
    val geometry: Int = 0,
    val maxMessageBytes: Int = 32768,
)

/**
 * A handle on one C live link. Thread rules follow the C header: [push], [declareGap] and
 * [render] belong to the capture and render threads (through [LiveLinkAudio]); every other call
 * must come from one worker thread. [close] only after the audio threads have stopped.
 *
 * To use it: start a [LiveLinkAudio] on it, or make the same calls yourself. The link's clock counts
 * the samples captured and played, so without them nothing happens. Then, on the worker thread, call
 * [start], and over and over call [service] and read [pollEvent] until it returns null. The link
 * looks for another device and connects by itself. Once a [LinkEvent.CONNECTION] event says it is
 * active, call [send].
 *
 * [start], [stop], [send] and [cancel] only queue a request, which the next [service] carries out.
 * Check what they return, since the queue can be full, and then the events for what came of it.
 * Events not read in time are dropped, and [LinkEvent.EVENTS_LOST] says so.
 */
class LiveLink(val config: LinkConfig) : AutoCloseable {
    private val handle: Long
    private val eventLongs = LongArray(LinkNative.EVENT_LONGS)
    private val eventSha = ByteArray(32)
    private val closed = AtomicBoolean(false)

    init {
        CyrinxNative.load()
        val out = LongArray(1)
        checkStatus(
            LinkNative.linkCreate(
                if (config.bearerMfsk) 2 else 1, config.txProfile, config.rxProfile, config.channels,
                config.geometry, config.seed, config.maxMessageBytes, out,
            ),
            "link create",
        )
        handle = out[0]
    }

    internal val nativeHandle: Long get() = handle

    /** Asks to start listening and looking for another device. Returns a [CyrinxStatus] code. */
    fun start(): Int = LinkNative.linkStart(handle)

    /** Asks to stop. The other device may not be told and can go on waiting until it times out. */
    fun stop(): Int = LinkNative.linkStop(handle)

    /**
     * Queues a message and returns the command id its events will carry. By default the link asks
     * the other device for a receipt and sends lost pieces again, a limited number of times, so a
     * message can still end as failed or unconfirmed. With [bestEffort] it is sent once and no
     * receipt is asked for.
     *
     * Throws [CyrinxException] when the message is too long or the queue is full. Other refusals,
     * such as an empty message or no connection, arrive later as [LinkEvent.COMMAND_REJECTED].
     */
    fun send(payload: ByteArray, bestEffort: Boolean = false): Long {
        val out = LongArray(1)
        checkStatus(LinkNative.linkSend(handle, payload, if (bestEffort) 1 else 0, out), "link send")
        return out[0]
    }

    /** Asks to stop sending a message. Sound already handed to the audio device may still play. */
    fun cancel(transfer: Long): Int = LinkNative.linkCancel(handle, transfer)

    /** Does everything that is due, decoding included. Call it often; never from an audio thread. */
    fun service(): Int = LinkNative.linkService(handle)

    /** The oldest unread event, or null when there is none or the call failed. */
    fun pollEvent(): LinkEvent? {
        if (LinkNative.linkPollEvent(handle, eventLongs, eventSha) != CyrinxStatus.OK) return null
        val v = eventLongs
        val sha = if (eventSha.all { it.toInt() == 0 }) null else eventSha.toHex()
        return LinkEvent(
            v[0].toInt(), v[1].toInt(), v[2].toInt(), v[3].toInt(), v[4].toInt(), v[5].toInt(), v[6].toInt(),
            v[7], v[8], v[9].toInt(), v[10].toInt(), v[11], v[12], v[13], v[14], v[15], v[16], v[17], v[18],
            v[19], v[20], v[21], sha,
        )
    }

    /**
     * Takes a received message out of the mailbox. Null when it is not there, was already taken, or
     * the call failed.
     */
    fun claim(transfer: Long): ByteArray? {
        val length = IntArray(1)
        var buffer = ByteArray(0)
        var status = LinkNative.linkClaim(handle, transfer, buffer, length)
        if (status == CyrinxStatus.BUFFER_TOO_SMALL) {
            buffer = ByteArray(length[0])
            status = LinkNative.linkClaim(handle, transfer, buffer, length)
        }
        return if (status == CyrinxStatus.OK) buffer.copyOf(length[0]) else null
    }

    /** Counters, by name (cyrinx_link_snapshot_t). */
    fun snapshot(): Map<String, Long> {
        val out = LongArray(LinkNative.SNAPSHOT_LONGS)
        if (LinkNative.linkSnapshot(handle, out) != CyrinxStatus.OK) return emptyMap()
        return SNAPSHOT_FIELDS.zip(out.toList()).toMap()
    }

    // Real-time entry points, for LiveLinkAudio and the in-process self-test.
    fun bindCapture(buffer: ByteBuffer, encoding: PcmEncoding, frames: Int) =
        checkStatus(LinkNative.linkBindCapture(handle, buffer, encoding.nativeCode, frames), "link bind capture")

    fun bindRender(buffer: ByteBuffer, encoding: PcmEncoding, frames: Int) =
        checkStatus(LinkNative.linkBindRender(handle, buffer, encoding.nativeCode, frames), "link bind render")

    /**
     * Hands over [frames] sample frames from the bound capture buffer. [CyrinxStatus.BUSY] means some
     * were lost because the link had fallen behind. Its clock has moved on all the same, so do not
     * push that buffer again.
     */
    fun push(frames: Int): Int = LinkNative.linkPush(handle, frames)

    /** Says that [missing] sample frames were lost before the next [push]; 0 when the number is unknown. */
    fun declareGap(missing: Long): Int = LinkNative.linkDeclareGap(handle, missing)

    /**
     * Fills the bound render buffer with the next [frames] samples to play, or silence. Check the
     * status: after a failure the buffer may hold old sound, so clear it before playing it.
     */
    fun render(frames: Int): Int = LinkNative.linkRender(handle, frames)

    /**
     * Frees the C link. Call it only when no other thread is inside this object or will call it
     * again, the audio threads included. Do not use the object afterwards.
     */
    override fun close() {
        if (closed.compareAndSet(false, true)) LinkNative.linkDestroy(handle)
    }

    companion object {
        val SNAPSHOT_FIELDS = listOf(
            "lifecycle", "connection_state", "role", "local_wire_id", "peer_wire_id", "mailbox_count", "tick",
            "captured_samples", "rendered_samples", "frames_received", "control_received", "self_frames_gated",
            "self_frames_by_id", "frames_unparsed", "fragments_damaged", "frames_ignored", "events_dropped",
            "receiver_overflows", "transmissions", "engine_control_rejected", "carrier_deferrals",
            "render_underruns", "transfers_started",
        )
    }
}

/**
 * A capture thread and a render thread moving PCM between the platform and a [LiveLink]. They
 * only read or write PCM and call the link's real-time entry points; the caller services the
 * link on its own worker thread.
 */
class LiveLinkAudio(
    private val link: LiveLink,
    private val capture: PcmCapture,
    private val render: PcmRender,
    private val chunkFrames: Int = 480,
    private val threadPriority: Int? = -19, // THREAD_PRIORITY_URGENT_AUDIO
) {
    private val running = AtomicBoolean(false)
    private val captureBuffer: ByteBuffer =
        ByteBuffer.allocateDirect(chunkFrames * capture.channels * capture.encoding.bytesPerSample)
            .order(ByteOrder.nativeOrder())
    private val renderBuffer: ByteBuffer =
        ByteBuffer.allocateDirect(chunkFrames * render.encoding.bytesPerSample).order(ByteOrder.nativeOrder())
    private var captureThread: Thread? = null
    private var renderThread: Thread? = null

    @Volatile var captureErrors = 0L
        private set

    @Volatile var framesCaptured = 0L
        private set

    @Volatile var framesRendered = 0L
        private set

    init {
        require(capture.channels == link.config.channels) { "capture has ${capture.channels} channels, link ${link.config.channels}" }
        PlaybackQueuePolicy.requireBlockFits(chunkFrames, render.bufferFrames)
        link.bindCapture(captureBuffer, capture.encoding, chunkFrames)
        link.bindRender(renderBuffer, render.encoding, chunkFrames)
    }

    fun start() {
        check(running.compareAndSet(false, true)) { "already running" }
        capture.start()
        render.start()
        captureThread = Thread(::captureLoop, "cyrinx-link-capture").also { it.start() }
        renderThread = Thread(::renderLoop, "cyrinx-link-render").also { it.start() }
    }

    /**
     * Stops both threads, waiting up to 5 seconds for each. It does not report a thread that is still
     * running after that, for example one stuck in the audio device, which could still call the link.
     */
    fun stop() {
        if (!running.compareAndSet(true, false)) return
        capture.stop()
        render.stop()
        captureThread?.join(5_000)
        renderThread?.join(5_000)
    }

    private fun prioritize() {
        threadPriority?.let {
            try {
                android.os.Process.setThreadPriority(it)
            } catch (_: Throwable) {
            }
        }
    }

    private fun captureLoop() {
        prioritize()
        while (running.get()) {
            val n = capture.read(captureBuffer, chunkFrames)
            when {
                n > 0 -> {
                    link.push(n)
                    framesCaptured += n
                }
                n == PcmCapture.END_OF_INPUT -> return
                n < 0 -> {
                    captureErrors += 1
                    link.declareGap(0) // a break in continuity; the lost length is unknown
                    Thread.sleep(5)
                }
            }
        }
    }

    private fun renderLoop() {
        prioritize()
        while (running.get()) {
            if (link.render(chunkFrames) != CyrinxStatus.OK) {
                renderBuffer.clear()
                for (i in 0 until renderBuffer.capacity()) renderBuffer.put(i, 0)
            }
            val n = render.write(renderBuffer, chunkFrames)
            if (n < 0) {
                Thread.sleep(5)
            } else {
                framesRendered += n
            }
        }
    }
}

/**
 * Peer-supplied text made safe for a log line or terminal: C0 controls and DEL, C1 controls
 * (U+0080 to U+009F, including the one-character CSI) and bidirectional marks and overrides are
 * written as visible escapes, and a backslash is doubled so no escape can be forged. Invalid
 * UTF-8 becomes U+FFFD.
 */
object LinkText {
    fun terminalSafe(bytes: ByteArray): String = terminalSafe(String(bytes, Charsets.UTF_8))

    fun terminalSafe(text: String): String {
        val out = StringBuilder(text.length)
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            i += Character.charCount(cp)
            val bidi = cp == 0x061C || cp == 0x200E || cp == 0x200F || cp in 0x202A..0x202E || cp in 0x2066..0x2069
            when {
                cp == 0x5C -> out.append("\\\\")
                cp < 0x20 || cp == 0x7F -> out.append("\\x").append(String.format(java.util.Locale.ROOT, "%02x", cp))
                cp in 0x80..0x9F || bidi -> out.append("\\u{").append(String.format(java.util.Locale.ROOT, "%04x", cp)).append('}')
                else -> out.appendCodePoint(cp)
            }
        }
        return out.toString()
    }
}
