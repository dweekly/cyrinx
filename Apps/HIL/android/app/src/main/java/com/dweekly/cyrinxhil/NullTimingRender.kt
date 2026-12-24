package com.dweekly.cyrinxhil

import com.dweekly.cyrinx.audio.PcmEncoding
import com.dweekly.cyrinx.audio.PcmRender
import org.json.JSONObject
import java.nio.ByteBuffer

/**
 * A render sink that discards samples and times the transmit writer loop (C3-10 gate evidence,
 * bench tool only). Each write records the time since the previous write returned: one pass of
 * [com.dweekly.cyrinx.audio.TransmitStream]'s writer loop, that is the C render through JNI plus
 * the loop's own bookkeeping, excluding this sink's pacing sleep. The first pass is timed from
 * the writer thread's first call, which opens its loop. Writes are paced at [pace]
 * times real time so the control thread keeps frames prepared, as it would against a device.
 *
 * Not audio: no AudioTrack, no callback deadline imposed by hardware. The numbers bound the
 * work the writer does per buffer, not the latency of a live output callback.
 */
class NullTimingRender(
    override val sampleRate: Int,
    private val pace: Double,
    capacity: Int = 2_000_000,
) : PcmRender {
    override val encoding = PcmEncoding.FLOAT
    override val bufferFrames = 0
    private val intervals = LongArray(capacity)
    private val carriesSignal = BooleanArray(capacity)
    private var count = 0
    private var dropped = 0L
    private var written = 0L
    private var startNanos = 0L
    private var lastReturn = 0L
    private var passOpen = false

    override fun start() {
        startNanos = System.nanoTime()
        passOpen = false
    }

    override fun write(buffer: ByteBuffer, frames: Int): Int {
        val now = System.nanoTime()
        if (passOpen) {
            if (count < intervals.size) {
                intervals[count] = now - lastReturn
                var signal = false
                for (i in 0 until frames) {
                    if (buffer.getFloat(i * 4) != 0f) {
                        signal = true
                        break
                    }
                }
                carriesSignal[count] = signal
                count += 1
            } else {
                dropped += 1
            }
        }
        written += frames
        if (pace > 0.0) {
            val due = startNanos + (written * 1_000_000_000.0 / (sampleRate * pace)).toLong()
            val wait = due - System.nanoTime()
            if (wait > 0) Thread.sleep(wait / 1_000_000, (wait % 1_000_000).toInt())
        }
        lastReturn = System.nanoTime()
        passOpen = true
        return frames
    }

    override fun framePosition(): Long = written

    override fun underrunCount(): Int = -1

    /** The writer loop asks this at the start of every pass, so the first call opens the first pass. */
    override fun consumeRouteChange(): Boolean {
        if (!passOpen) {
            lastReturn = System.nanoTime()
            passOpen = true
        }
        return false
    }

    /** Writer-loop passes timed so far. */
    val passes: Int get() = count

    override fun stop() {}

    override fun release() {}

    override fun describe(): Map<String, String> = mapOf(
        "kind" to "null_timing",
        "sample_rate" to sampleRate.toString(),
        "encoding" to encoding.name,
        "channels" to "1",
        "pace" to pace.toString(),
    )

    /** Percentiles (nearest rank) of the recorded writer-loop intervals, all and signal-carrying. */
    fun timing(writeFrames: Int): JSONObject {
        val deadline = writeFrames * 1e9 / sampleRate
        fun stats(values: LongArray): JSONObject {
            values.sort()
            fun rank(p: Double) = if (values.isEmpty()) 0L else values[maxOf(0, Math.ceil(p / 100 * values.size).toInt() - 1)]
            return JSONObject()
                .put("calls", values.size)
                .put("median_ns", rank(50.0))
                .put("p95_ns", rank(95.0))
                .put("p999_ns", rank(99.9))
                .put("max_ns", if (values.isEmpty()) 0L else values.last())
                .put("p95_over_deadline", rank(95.0) / deadline)
                .put("max_over_deadline", (if (values.isEmpty()) 0L else values.last()) / deadline)
        }
        val all = intervals.copyOf(count)
        val signal = LongArray(carriesSignal.take(count).count { it })
        var j = 0
        for (i in 0 until count) if (carriesSignal[i]) signal[j++] = intervals[i]
        return JSONObject()
            .put("write_frames", writeFrames)
            .put("deadline_ns", deadline)
            .put("pace", pace)
            .put("intervals_dropped", dropped)
            .put("samples_written", written)
            .put("all", stats(all))
            .put("signal", stats(signal))
    }
}
