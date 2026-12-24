package com.dweekly.cyrinx.audio

import java.util.concurrent.atomic.AtomicLong

/** Something the adapter observed that breaks or may break sample continuity. */
enum class DiscontinuityKind(val code: Long) {
    /** A blocking read returned fewer frames than requested. */
    SHORT_READ(1),

    /** A read returned an error code (detail). */
    READ_ERROR(2),

    /** The audio timestamp shows the platform captured more frames than were read, beyond the
     * buffer; missingFrames is a lower bound on the frames lost. */
    OVERRUN_ESTIMATE(3),

    /** The platform reported a routing change. */
    ROUTE_CHANGE(4),

    /** A blocking write accepted fewer frames than rendered; missingFrames were not played. */
    SHORT_WRITE(5),

    /** A write returned an error code (detail). */
    WRITE_ERROR(6),

    /** AudioTrack's underrun count rose by detail. */
    OUTPUT_UNDERRUN(7),

    /** The C producer call returned BUSY: the ingress ring was full and the C receiver recorded
     * an overflow gap with the exact range. */
    INGRESS_OVERFLOW(8),
    ;

    companion object {
        fun of(code: Long): DiscontinuityKind? = values().firstOrNull { it.code == code }
    }
}

/**
 * One record: [kind] at adapter frame [atFrame] (frames read, or rendered for playback, so far),
 * with [missingFrames] lost or unplayed (0 when unknown or none) and a kind-specific [detail].
 */
data class Discontinuity(val kind: DiscontinuityKind, val atFrame: Long, val missingFrames: Long, val detail: Long)

/**
 * A bounded single-producer single-consumer ring of discontinuity records in primitive storage,
 * so the capture and render threads can record without allocating. When it is full the record
 * is counted in [dropped] and discarded; the C receiver's own gap events are unaffected.
 */
class DiscontinuityRing(val capacity: Int) {
    private val storage = LongArray(capacity * 4)
    private val head = AtomicLong(0) // next write, producer-owned
    private val tail = AtomicLong(0) // next read, consumer-owned
    private val droppedCount = AtomicLong(0)
    private val recordedCount = AtomicLong(0)

    init {
        require(capacity > 0)
    }

    val dropped: Long get() = droppedCount.get()
    val recorded: Long get() = recordedCount.get()

    /** Producer side; allocation-free. Returns false when the ring was full. */
    fun record(kind: DiscontinuityKind, atFrame: Long, missingFrames: Long, detail: Long): Boolean {
        recordedCount.incrementAndGet()
        val h = head.get()
        if (h - tail.get() >= capacity) {
            droppedCount.incrementAndGet()
            return false
        }
        val base = (h % capacity).toInt() * 4
        storage[base] = kind.code
        storage[base + 1] = atFrame
        storage[base + 2] = missingFrames
        storage[base + 3] = detail
        head.set(h + 1) // publishes the four writes above
        return true
    }

    /** Consumer side: remove every published record. */
    fun drainTo(out: MutableList<Discontinuity>): Int {
        var t = tail.get()
        val h = head.get()
        var n = 0
        while (t < h) {
            val base = (t % capacity).toInt() * 4
            val kind = DiscontinuityKind.of(storage[base])
            if (kind != null) out.add(Discontinuity(kind, storage[base + 1], storage[base + 2], storage[base + 3]))
            t += 1
            n += 1
        }
        tail.set(t)
        return n
    }
}

/**
 * Lower-bound overrun estimate from audio timestamps, allocation-free.
 *
 * The platform's frame position P (frames captured since start, at the timestamp's instant) and
 * the frames read R, the read that [update] follows included, satisfy (P - P0) - (R - R0) = lost + buffered(now) - buffered(start), where
 * buffered frames lie in [0, bufferFrames]. So lost >= excess - bufferFrames. [update] returns
 * the frames not yet declared by that bound, after [slackFrames] of tolerance, or 0. The break
 * in continuity is therefore reported; the count it gives is a lower bound, never an
 * overstatement.
 *
 * Both counts are since the same start. A timestamp may be older than the read, which only lowers
 * P. For P0 that would raise the estimate, so P0 is at least R0: the platform had captured what
 * was read.
 */
class OverrunEstimator(private val bufferFrames: Long, private val slackFrames: Long) {
    private var baseline = false
    private var p0 = 0L
    private var r0 = 0L
    private var declared = 0L

    val declaredFrames: Long get() = declared

    fun update(framePosition: Long, framesRead: Long): Long {
        if (!baseline) {
            baseline = true
            p0 = maxOf(framePosition, framesRead)
            r0 = framesRead
            return 0
        }
        val excess = (framePosition - p0) - (framesRead - r0)
        val lowerBound = excess - bufferFrames
        if (lowerBound - declared > slackFrames) {
            val add = lowerBound - declared
            declared = lowerBound
            return add
        }
        return 0
    }

    fun reset() {
        baseline = false
        declared = 0
    }
}
