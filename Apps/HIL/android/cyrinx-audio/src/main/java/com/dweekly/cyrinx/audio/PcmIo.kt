package com.dweekly.cyrinx.audio

import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.channels.FileChannel

/**
 * A PCM source the capture thread reads. Implementations: [AudioRecordCapture] (the
 * microphone) and [FilePcmCapture] (a float32 file, for parity and throughput tests without
 * audio). [read] and [framePosition] run on the capture thread and must not allocate.
 */
interface PcmCapture {
    val channels: Int
    val sampleRate: Int
    val encoding: PcmEncoding

    /** Platform buffer size in frames (bounds the overrun estimate); 0 when not applicable. */
    val bufferFrames: Int

    fun start()

    /**
     * Read up to [frames] interleaved frames into [buffer] from position 0. Returns the frames
     * read, [END_OF_INPUT] when a finite source is exhausted, or a negative platform error.
     */
    fun read(buffer: ByteBuffer, frames: Int): Int

    /** Frames the platform has captured since start, at its latest timestamp, or -1. */
    fun framePosition(): Long

    /** True once after the platform reported one or more routing changes. */
    fun consumeRouteChange(): Boolean

    fun stop()

    fun release()

    /** Realized configuration, for the record. Not called on the capture loop. */
    fun describe(): Map<String, String>

    companion object {
        const val END_OF_INPUT = Int.MIN_VALUE
    }
}

/**
 * A PCM sink the render thread writes. Implementations: [AudioTrackRender] (the speaker) and
 * [FilePcmRender]. [write], [framePosition], [underrunCount] and [consumeRouteChange] run on the
 * render thread and must not allocate.
 */
interface PcmRender {
    val sampleRate: Int
    val encoding: PcmEncoding

    /** Most frames the platform holds between a write and the speaker; 0 when not applicable. */
    val bufferFrames: Int

    fun start()

    /** Write [frames] mono frames from [buffer] position 0. Returns frames written or a negative error. */
    fun write(buffer: ByteBuffer, frames: Int): Int

    /** Frames the platform has presented, at its latest timestamp, or -1. */
    fun framePosition(): Long

    /** The platform's cumulative underrun count, or -1. */
    fun underrunCount(): Int

    /** True once after the platform reported one or more routing changes. */
    fun consumeRouteChange(): Boolean

    /** Stop at once. [AudioTrackRender] discards sound it has accepted but not yet played. */
    fun stop()

    fun release()

    fun describe(): Map<String, String>
}

/**
 * Float32 little-endian interleaved PCM from a file. [pace] 0 reads as fast as the stream's
 * backpressure allows; otherwise it sleeps so that audio is delivered at pace x real time.
 * [shortReadEvery] > 0 makes every n-th read return half the requested frames, to exercise the
 * short-read path.
 */
class FilePcmCapture(
    private val file: File,
    override val channels: Int,
    override val sampleRate: Int,
    private val pace: Double = 0.0,
    private val shortReadEvery: Int = 0,
) : PcmCapture {
    override val encoding = PcmEncoding.FLOAT
    override val bufferFrames = 0
    private var channel: FileChannel? = null
    private var stream: FileInputStream? = null
    private var framesRead = 0L
    private var reads = 0L
    private var startNanos = 0L

    val totalFrames: Long = file.length() / (4L * channels)

    override fun start() {
        release()
        framesRead = 0
        reads = 0
        stream = FileInputStream(file)
        channel = stream!!.channel
        startNanos = System.nanoTime()
    }

    override fun read(buffer: ByteBuffer, frames: Int): Int {
        val ch = channel ?: return -1
        reads += 1
        var want = frames
        if (shortReadEvery > 0 && reads % shortReadEvery == 0L) want = maxOf(1, frames / 2)
        if (pace > 0.0) {
            val due = startNanos + ((framesRead + want) * 1_000_000_000.0 / (sampleRate * pace)).toLong()
            val wait = due - System.nanoTime()
            if (wait > 0) Thread.sleep(wait / 1_000_000, (wait % 1_000_000).toInt())
        }
        val bytes = want * channels * 4
        buffer.clear()
        buffer.limit(bytes)
        var got = 0
        while (got < bytes) {
            val n = ch.read(buffer)
            if (n < 0) break
            got += n
        }
        val whole = got / (channels * 4)
        if (whole == 0) return PcmCapture.END_OF_INPUT
        framesRead += whole
        return whole
    }

    override fun framePosition(): Long = -1

    override fun consumeRouteChange(): Boolean = false

    override fun stop() {}

    override fun release() {
        channel?.close()
        stream?.close()
        channel = null
        stream = null
    }

    override fun describe(): Map<String, String> = mapOf(
        "kind" to "file",
        "path" to file.path,
        "channels" to channels.toString(),
        "sample_rate" to sampleRate.toString(),
        "encoding" to encoding.name,
        "frames" to totalFrames.toString(),
        "pace" to pace.toString(),
        "short_read_every" to shortReadEvery.toString(),
    )
}

/**
 * Mono PCM written to a file, float32 little-endian or PCM16 little-endian as rendered. [pace]
 * 0 writes as fast as the render thread runs; otherwise it sleeps to pace x real time.
 */
class FilePcmRender(
    private val file: File,
    override val sampleRate: Int,
    override val encoding: PcmEncoding = PcmEncoding.FLOAT,
    private val pace: Double = 4.0,
) : PcmRender {
    override val bufferFrames = 0
    private var out: FileOutputStream? = null
    private var channel: FileChannel? = null
    private var written = 0L
    private var startNanos = 0L

    override fun start() {
        out = FileOutputStream(file)
        channel = out!!.channel
        startNanos = System.nanoTime()
    }

    override fun write(buffer: ByteBuffer, frames: Int): Int {
        val ch = channel ?: return -1
        if (pace > 0.0) {
            val due = startNanos + (written * 1_000_000_000.0 / (sampleRate * pace)).toLong()
            val wait = due - System.nanoTime()
            if (wait > 0) Thread.sleep(wait / 1_000_000, (wait % 1_000_000).toInt())
        }
        buffer.clear()
        buffer.limit(frames * encoding.bytesPerSample)
        while (buffer.hasRemaining()) ch.write(buffer)
        written += frames
        return frames
    }

    override fun framePosition(): Long = written

    override fun underrunCount(): Int = -1

    override fun consumeRouteChange(): Boolean = false

    override fun stop() {}

    override fun release() {
        channel?.close()
        out?.close()
        channel = null
        out = null
    }

    override fun describe(): Map<String, String> = mapOf(
        "kind" to "file",
        "path" to file.path,
        "sample_rate" to sampleRate.toString(),
        "encoding" to encoding.name,
        "channels" to "1",
        "pace" to pace.toString(),
    )
}
