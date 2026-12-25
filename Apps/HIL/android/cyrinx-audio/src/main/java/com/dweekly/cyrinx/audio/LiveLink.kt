package com.dweekly.cyrinx.audio

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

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

        const val CONNECTION_ESTABLISHING = 1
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

/** A received message waiting for [LiveLink.claim], and where it came from. */
data class LinkMailboxEntry(
    val transfer: Long,
    /** The connection it arrived on, which may have ended since. */
    val connection: Long,
    val peer: Long,
    /** The sender's 4-byte id. Nothing proves who is using it. */
    val peerWireId: Long,
    val length: Int,
)

/**
 * Settings of one link. Both devices need the same [bearerMfsk] and [geometry]: they do not negotiate them,
 * and two that differ do not hear each other's greetings. Leave both alone unless you need another sound.
 */
data class LinkConfig(
    /**
     * The signal format this device prefers for long data sounds: 14 on a phone, 12 on a Mac. The link may also
     * send a shorter or a sturdier one that the other device listens for.
     */
    val txProfile: Int,
    /** A format to listen for. Name the other of the two in [secondRxProfile], to hear Macs and phones. */
    val rxProfile: Int,
    /** Microphone channels: 1, or 2 with the primary first. */
    val channels: Int,
    /** Any number but 0, drawn at random for each link: it decides how this device identifies itself. */
    val seed: Long,
    /**
     * How greetings, turns and receipts travel: null for the C library's default, the control bearer, whose
     * default sound takes 0.6 to 1.2 seconds. False is the default used until 2026-12-24, whole frames of about
     * 4 seconds. True names the control bearer explicitly.
     */
    val bearerMfsk: Boolean? = null,
    /** The control bearer's sound, by its number in cyrinx_control.h, or 0 for the C library's default. */
    val geometry: Int = 0,
    /** The largest message to send or accept, from 1 to 65,536 bytes. */
    val maxMessageBytes: Int = 32768,
    /** A second profile to listen for, or 0 for none. */
    val secondRxProfile: Int = 0,
)

/** What the audio threads need of a link: [LiveLink] in production, a fake in tests. */
interface LinkPcm {
    val channels: Int

    fun bindCapture(buffer: ByteBuffer, encoding: PcmEncoding, frames: Int)

    fun bindRender(buffer: ByteBuffer, encoding: PcmEncoding, frames: Int)

    fun push(frames: Int): Int

    fun declareGap(missing: Long): Int

    fun render(frames: Int): Int

    /** One more user: the native link is not freed before every user has called [release]. */
    fun retain()

    fun release()
}

/**
 * A handle on one C live link. Thread rules follow the C header: [push], [declareGap] and
 * [render] belong to the capture and render threads (through [LiveLinkAudio]); every other call
 * is the worker's: one at a time, from one thread or from several under one lock. Make no call
 * after [close]. If an audio thread is still inside the link then, the native link is freed when
 * that thread ends.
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
class LiveLink(val config: LinkConfig) : LinkPcm, AutoCloseable {
    private val handle: Long
    private val eventLongs = LongArray(LinkNative.EVENT_LONGS)
    private val eventSha = ByteArray(32)
    private val closed = AtomicBoolean(false)
    private val users = AtomicInteger(1) // the owner, until close

    override val channels: Int get() = config.channels

    init {
        CyrinxNative.load()
        val out = LongArray(1)
        checkStatus(
            LinkNative.linkCreate(
                when (config.bearerMfsk) { null -> 0; true -> 2; false -> 1 }, config.txProfile, config.rxProfile,
                config.secondRxProfile, config.channels,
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

    /** Asks to close the connection once this end may speak and has sent any receipt it still owes. */
    fun disconnect(): Int = LinkNative.linkDisconnect(handle)

    /**
     * Queues a message and returns the command id its events will carry. By default the link asks
     * the other device for a receipt and sends lost pieces again, a limited number of times, so a
     * message can still end as failed or unconfirmed. With [bestEffort] it is sent once and no
     * receipt is asked for.
     *
     * Throws [CyrinxException] when the message is too long or the queue is full. Other refusals,
     * such as an empty message or no connection, arrive later as [LinkEvent.COMMAND_REJECTED].
     *
     * With [connection], the [LinkEvent.connection] of an active connection, the message goes out only
     * on that one. If it has ended by the time [service] gets to the message, the message is refused,
     * even when another device has connected since. Without it, the message goes to whoever is connected.
     */
    fun send(payload: ByteArray, bestEffort: Boolean = false, connection: Long? = null): Long {
        require(connection == null || connection > 0) { "connection ids start at 1" }
        val out = LongArray(1)
        checkStatus(LinkNative.linkSend(handle, connection ?: 0, payload, if (bestEffort) 1 else 0, out), "link send")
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
     * The oldest received message still in the mailbox, or null when there is none. It finds a message
     * even when the event that announced it was lost, so read the mailbox with this after each [service].
     * Throws [CyrinxException] when the call failed.
     */
    fun mailboxPeek(): LinkMailboxEntry? {
        val v = LongArray(LinkNative.MAILBOX_LONGS)
        val status = LinkNative.linkMailboxPeek(handle, v)
        if (status == CyrinxStatus.NOT_FOUND) return null
        checkStatus(status, "link mailbox peek")
        return LinkMailboxEntry(v[0], v[1], v[2], v[3], v[4].toInt())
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
    override fun bindCapture(buffer: ByteBuffer, encoding: PcmEncoding, frames: Int) =
        checkStatus(LinkNative.linkBindCapture(handle, buffer, encoding.nativeCode, frames), "link bind capture")

    override fun bindRender(buffer: ByteBuffer, encoding: PcmEncoding, frames: Int) =
        checkStatus(LinkNative.linkBindRender(handle, buffer, encoding.nativeCode, frames), "link bind render")

    /**
     * Hands over [frames] sample frames from the bound capture buffer. [CyrinxStatus.BUSY] means some
     * were lost because the link had fallen behind. Its clock has moved on all the same, so do not
     * push that buffer again.
     */
    override fun push(frames: Int): Int = LinkNative.linkPush(handle, frames)

    /** Says that [missing] sample frames were lost before the next [push]; 0 when the number is unknown. */
    override fun declareGap(missing: Long): Int = LinkNative.linkDeclareGap(handle, missing)

    /**
     * Fills the bound render buffer with the next [frames] samples to play, or silence. Check the
     * status: after a failure the buffer may hold old sound, so clear it before playing it.
     */
    override fun render(frames: Int): Int = LinkNative.linkRender(handle, frames)

    override fun retain() {
        users.incrementAndGet()
    }

    override fun release() {
        if (users.decrementAndGet() == 0) LinkNative.linkDestroy(handle)
    }

    /**
     * Frees the C link, or leaves that to an audio thread of [LiveLinkAudio] that is still inside it.
     * Call it only when no other thread is using this object, and do not use it afterwards.
     */
    override fun close() {
        if (closed.compareAndSet(false, true)) release()
    }

    companion object {
        val SNAPSHOT_FIELDS = listOf(
            "lifecycle", "connection_state", "role", "local_wire_id", "peer_wire_id", "mailbox_count", "tick",
            "captured_samples", "rendered_samples", "frames_received", "control_received", "self_frames_gated",
            "self_frames_by_id", "frames_unparsed", "fragments_damaged", "frames_ignored", "events_dropped",
            "receiver_overflows", "transmissions", "engine_control_rejected", "carrier_deferrals",
            "render_underruns", "transfers_started", "heard_least_cdb", "heard_most_cdb",
        )
    }
}

/**
 * A capture thread and a render thread moving PCM between the platform and a [LiveLink]. They
 * only read or write PCM and call the link's real-time entry points; the caller services the
 * link on its own worker thread and watches [failure].
 *
 * Microphone samples the platform dropped are declared to the link as a gap, so it never joins
 * audio from before and after a break. A rendered chunk is written until the platform has taken
 * all of it, so no part of a frame is skipped.
 */
class LiveLinkAudio(
    private val link: LinkPcm,
    private val capture: PcmCapture,
    private val render: PcmRender,
    private val chunkFrames: Int = 480,
    private val threadPriority: Int? = -19, // THREAD_PRIORITY_URGENT_AUDIO
    /** Consecutive read or write errors after which that direction gives up. */
    private val maxConsecutiveErrors: Int = 10,
    private val newThread: (Runnable, String) -> Thread = { body, name -> Thread(body, name) },
) {
    private val running = AtomicBoolean(false)
    private val captureBuffer: ByteBuffer =
        ByteBuffer.allocateDirect(chunkFrames * capture.channels * capture.encoding.bytesPerSample)
            .order(ByteOrder.nativeOrder())
    private val renderBuffer: ByteBuffer =
        ByteBuffer.allocateDirect(chunkFrames * render.encoding.bytesPerSample).order(ByteOrder.nativeOrder())
    private val estimator = OverrunEstimator(capture.bufferFrames.toLong(), chunkFrames.toLong())
    private var framesBefore = 0L // captured before this start: the platform's count starts at 0
    private val threads = ArrayList<Thread>()

    @Volatile var captureErrors = 0L
        private set

    @Volatile var renderErrors = 0L
        private set

    @Volatile var framesCaptured = 0L
        private set

    @Volatile var framesRendered = 0L
        private set

    /** Lower bound on the microphone frames the platform dropped, all declared to the link. */
    @Volatile var framesLost = 0L
        private set

    /** Why the microphone or the speaker gave up, or null. The link cannot go on without it. */
    @Volatile var failure: String? = null
        private set

    init {
        require(capture.channels == link.channels) { "capture has ${capture.channels} channels, link ${link.channels}" }
        link.bindCapture(captureBuffer, capture.encoding, chunkFrames)
        link.bindRender(renderBuffer, render.encoding, chunkFrames)
    }

    fun start() {
        check(running.compareAndSet(false, true)) { "already running" }
        estimator.reset()
        framesBefore = framesCaptured
        try {
            capture.start()
            render.start()
            launch("cyrinx-link-capture", ::captureLoop)
            launch("cyrinx-link-render", ::renderLoop)
        } catch (t: Throwable) {
            try {
                stop() // whatever did start
            } catch (s: Throwable) {
                t.addSuppressed(s)
            }
            throw t
        }
    }

    private fun launch(name: String, loop: () -> Unit) {
        val body = Runnable {
            try {
                prioritize()
                loop()
            } catch (t: Throwable) {
                fail("$name: ${t.javaClass.simpleName}: ${t.message}")
            } finally {
                link.release()
            }
        }
        val thread = newThread(body, name)
        threads += thread // known to stop() before it runs; one that never ran is not alive
        link.retain()
        try {
            thread.start()
        } catch (t: Throwable) {
            link.release() // the body never runs
            throw t
        }
    }

    /**
     * Stops both threads and waits for them, also when the calling thread is interrupted (it
     * stays interrupted). Returns false when one is still stuck in a platform call after
     * [joinMillis]; the native link then outlives [LiveLink.close] until that thread returns.
     */
    fun stop(joinMillis: Long = 5_000): Boolean {
        if (running.compareAndSet(true, false)) {
            try {
                capture.stop()
            } finally {
                render.stop()
            }
        }
        val deadline = System.nanoTime() + joinMillis * 1_000_000
        var interrupted = false
        for (thread in threads) {
            while (thread.isAlive) {
                val left = (deadline - System.nanoTime()) / 1_000_000
                if (left <= 0) break
                try {
                    thread.join(left)
                } catch (_: InterruptedException) {
                    interrupted = true
                }
            }
        }
        if (interrupted) Thread.currentThread().interrupt()
        return threads.none { it.isAlive }
    }

    private fun fail(reason: String) {
        if (running.get() && failure == null) failure = reason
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
        var consecutiveErrors = 0
        var shortRead = false
        while (running.get()) {
            val n = capture.read(captureBuffer, chunkFrames)
            if (n == PcmCapture.END_OF_INPUT) return
            if (n < 0) {
                if (!running.get()) return
                captureErrors += 1
                consecutiveErrors += 1
                link.declareGap(0) // a break in continuity; the lost length is unknown
                if (n == ReceiveStream.ERROR_DEAD_OBJECT || consecutiveErrors >= maxConsecutiveErrors) {
                    fail("microphone read error $n after $consecutiveErrors in a row")
                    return
                }
                Thread.sleep(5)
                continue
            }
            if (n == 0) continue
            consecutiveErrors = 0
            // As in ReceiveStream: a route change or a short read breaks continuity before the
            // samples that follow it, and the platform's frame count, which includes this read,
            // shows what it dropped.
            if (capture.consumeRouteChange() || shortRead) link.declareGap(0)
            shortRead = n < chunkFrames
            val position = capture.framePosition()
            val lost = if (position >= 0) estimator.update(position, framesCaptured + n - framesBefore) else 0L
            if (lost > 0) {
                framesLost += lost
                link.declareGap(lost)
            }
            link.push(n)
            framesCaptured += n
        }
    }

    private fun renderLoop() {
        while (running.get()) {
            if (link.render(chunkFrames) != CyrinxStatus.OK) {
                for (i in 0 until renderBuffer.capacity()) renderBuffer.put(i, 0)
            }
            if (!writeChunk()) return
        }
    }

    /** Write the whole chunk, in as many calls as the platform needs. False ends the thread. */
    private fun writeChunk(): Boolean {
        val frameBytes = render.encoding.bytesPerSample
        var left = chunkFrames
        var consecutiveErrors = 0
        while (left > 0 && running.get()) {
            val n = render.write(renderBuffer, left)
            if (n > 0) {
                consecutiveErrors = 0
                framesRendered += n
                left -= n
                if (left > 0) {
                    // The sink writes from the start of the buffer: move the rest there.
                    renderBuffer.limit((n + left) * frameBytes)
                    renderBuffer.position(n * frameBytes)
                    renderBuffer.compact()
                    renderBuffer.clear()
                }
                continue
            }
            if (n < 0) {
                if (!running.get()) return false
                renderErrors += 1
                consecutiveErrors += 1
                if (n == ReceiveStream.ERROR_DEAD_OBJECT || consecutiveErrors >= maxConsecutiveErrors) {
                    fail("speaker write error $n after $consecutiveErrors in a row")
                    return false
                }
            }
            Thread.sleep(5)
        }
        // Absolute reads and writes of the whole buffer need its full limit.
        renderBuffer.clear()
        return running.get()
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
