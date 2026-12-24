package com.dweekly.cyrinx.audio

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/** Tuning of the adapter threads; the C limits are in [RxLimits]. */
data class ReceiveOptions(
    /** Frames per read on the capture thread (480 is 10 ms at 48 kHz). */
    val readFrames: Int = 480,
    /** Kotlin event queue capacity. When it is full the worker stops draining the C queue, so
     * the C queue fills and process stops; capture continues into the C ingress ring, whose
     * overflow is an exact gap. No event is dropped while capture runs; after it ends, see
     * [ReceiveStream.stop]. */
    val eventQueueCapacity: Int = 64,
    val discontinuityCapacity: Int = 256,
    /** Discontinuity records retained for the report; later ones are counted only. */
    val discontinuityLogLimit: Int = 1000,
    val workerIdleMillis: Long = 5,
    /** File sources only: hold reads while more than this many pushed frames await the
     * worker (0 never holds). A live microphone cannot be held, so it is left 0 there. */
    val backpressureFrames: Long = 0,
    /** Platform thread priority for the capture thread, or null to leave it. */
    val captureThreadPriority: Int? = -19, // THREAD_PRIORITY_URGENT_AUDIO
    /** Thread CPU clock in nanoseconds; android.os.Debug.threadCpuTimeNanos on a device. */
    val threadCpuNanos: () -> Long = { android.os.Debug.threadCpuTimeNanos() },
    /** Consecutive read errors after which the stream fails. */
    val maxConsecutiveReadErrors: Int = 10,
)

/**
 * A running receive path: one capture thread that reads PCM and calls the C producer
 * functions, and one worker thread that calls process and drain and hands events to a bounded
 * queue. The modem decisions, frame payloads, block validity and receiver selection all come
 * from the C core; this class moves samples and events.
 *
 * Capture thread loop, after start, allocates nothing and creates no JNI object: one direct
 * buffer was bound to the native handle before the thread starts, and counters are primitives.
 */
class ReceiveStream(
    val engine: RxEngine,
    val capture: PcmCapture,
    val options: ReceiveOptions = ReceiveOptions(),
) {
    enum class State { NEW, RUNNING, STOPPED, FAILED, CLOSED }

    @Volatile
    var state: State = State.NEW
        private set

    private val closing = Any()

    @Volatile
    var failure: String? = null
        private set

    private val events = ArrayBlockingQueue<RxEvent>(options.eventQueueCapacity)
    private val ring = DiscontinuityRing(options.discontinuityCapacity)
    private val buffer: ByteBuffer =
        ByteBuffer.allocateDirect(options.readFrames * capture.channels * capture.encoding.bytesPerSample)
            .order(ByteOrder.nativeOrder())
    private val estimator = OverrunEstimator(capture.bufferFrames.toLong(), options.readFrames.toLong())
    private val running = AtomicBoolean(false)
    private val captureAlive = AtomicBoolean(false)
    private val consumedPosition = AtomicLong(0)
    private var framesBefore = 0L // read before this start: the platform's count starts at 0
    private var captureThread: Thread? = null
    private var workerThread: Thread? = null
    private var workerDone = CountDownLatch(0)
    private val discontinuityLog = ArrayList<Discontinuity>()

    // Capture-thread counters (written by one thread, read by others).
    @Volatile var framesRead = 0L
        private set
    @Volatile var reads = 0L
        private set
    @Volatile var shortReads = 0L
        private set
    @Volatile var readErrors = 0L
        private set
    @Volatile var pushBusy = 0L
        private set
    @Volatile var declaredGaps = 0L
        private set
    @Volatile var declaredGapFrames = 0L
        private set
    @Volatile var routeChanges = 0L
        private set
    @Volatile var firstFramePosition = -1L
        private set
    @Volatile var lastFramePosition = -1L
        private set
    @Volatile var endOfInput = false
        private set

    // Worker-thread counters.
    @Volatile var processCalls = 0L
        private set
    @Volatile var eventsDelivered = 0L
        private set
    @Volatile var framesDelivered = 0L
        private set
    @Volatile var gapsDelivered = 0L
        private set
    @Volatile var eventQueueFullPasses = 0L
        private set
    @Volatile var workerCpuNanos = 0L
        private set
    @Volatile var processCpuNanos = 0L
        private set
    @Volatile var firstPushWallNanos = 0L
        private set
    @Volatile var lastEventWallNanos = 0L
        private set
    @Volatile var lastSnapshot: RxSnapshot? = null
        private set

    init {
        engine.bind(buffer, capture.encoding, options.readFrames)
        require(engine.channels == capture.channels) {
            "receiver has ${engine.channels} channels, capture has ${capture.channels}"
        }
    }

    /** Start capture and both threads. From NEW only; use [restart] after [stop]. */
    @Synchronized
    fun start() {
        check(state == State.NEW) { "start from $state" }
        launch()
    }

    /**
     * Reset the C receiver (generation + 1) and start again. From STOPPED only. Events already in
     * the Kotlin queue stay ahead of the new ones. The counts of reads, errors and events here go
     * on; the C receiver's own counters start again from zero.
     */
    @Synchronized
    fun restart() {
        check(state == State.STOPPED) { "restart from $state" }
        engine.reset()
        estimator.reset()
        consumedPosition.set(0)
        pushedFrames = 0
        endOfInput = false
        launch()
    }

    private fun launch() {
        framesBefore = framesRead
        capture.start()
        running.set(true)
        captureAlive.set(true)
        workerDone = CountDownLatch(1)
        state = State.RUNNING
        captureThread = Thread(::captureLoop, "cyrinx-rx-capture").also { it.start() }
        workerThread = Thread(::workerLoop, "cyrinx-rx-worker").also { it.start() }
    }

    /** Next event, waiting up to [timeoutMillis]; null on timeout. Once the worker has
     * ended, returns only what had already reached the Kotlin queue. */
    fun poll(timeoutMillis: Long): RxEvent? = events.poll(timeoutMillis, TimeUnit.MILLISECONDS)

    /** Wait until the worker has finished after the input ended or [stop]. */
    fun awaitWorker(timeoutMillis: Long): Boolean = workerDone.await(timeoutMillis, TimeUnit.MILLISECONDS)

    /**
     * Stop capture, let the worker consume what was pushed, and join both threads, waiting up to
     * [joinMillis] for each. If one is still running then, the state is FAILED.
     *
     * A frame whose end was captured is still decoded. If the Kotlin event queue has been full for
     * over 2 seconds, counting time before the stop, the worker gives up on what is still in the C
     * receiver: poll from another thread meanwhile.
     */
    @Synchronized
    fun stop(joinMillis: Long = 10_000) {
        if (state != State.RUNNING && state != State.FAILED) return
        running.set(false)
        try {
            capture.stop()
        } catch (t: Throwable) {
            fail("capture stop: ${t.javaClass.simpleName}: ${t.message}")
        }
        captureThread?.join(joinMillis)
        workerThread?.join(joinMillis)
        if (captureThread?.isAlive == true || workerThread?.isAlive == true) {
            fail("threads did not stop within $joinMillis ms")
        } else if (state != State.FAILED) {
            state = State.STOPPED
        }
    }

    /** Stop if needed and release the native context and the capture. */
    @Synchronized
    fun close() {
        if (state == State.CLOSED) return
        stop()
        val stuck = captureThread?.isAlive == true || workerThread?.isAlive == true
        if (!stuck) engine.destroy() // a thread still inside the context would use freed memory
        capture.release()
        synchronized(closing) { state = State.CLOSED }
    }

    fun discontinuities(): List<Discontinuity> = synchronized(discontinuityLog) { discontinuityLog.toList() }

    val discontinuitiesRecorded: Long get() = ring.recorded
    val discontinuitiesDroppedFromRing: Long get() = ring.dropped

    private fun fail(reason: String) {
        if (failure == null) failure = reason
        // A thread that outlived close() changes nothing. Not this object's own lock: stop() holds it while
        // it waits for the thread that may be failing.
        synchronized(closing) { if (state != State.CLOSED) state = State.FAILED }
        running.set(false)
    }

    @Volatile private var pushedFrames = 0L

    /** Hand the receiver a gap it still holds back. False while it has no record free: process, then retry. */
    private fun gapsAreIn(): Boolean = engine.push(0) != CyrinxStatus.BUSY

    private fun declare(missing: Long) {
        engine.declareGap(missing)
        declaredGaps += 1
        declaredGapFrames += missing
    }

    private fun captureLoop() {
        options.captureThreadPriority?.let {
            try {
                android.os.Process.setThreadPriority(it)
            } catch (_: Throwable) {
            }
        }
        val readFrames = options.readFrames
        var consecutiveErrors = 0
        var pendingShortRead = false
        try {
            while (running.get()) {
                if (options.backpressureFrames > 0) {
                    while (running.get() && pushedFrames - consumedPosition.get() > options.backpressureFrames) {
                        Thread.sleep(1)
                    }
                }
                if (capture.consumeRouteChange()) {
                    routeChanges += 1
                    ring.record(DiscontinuityKind.ROUTE_CHANGE, framesRead, 0, 0)
                    declare(0)
                }
                val n = capture.read(buffer, readFrames)
                if (n == PcmCapture.END_OF_INPUT) {
                    endOfInput = true
                    break
                }
                if (n <= 0 && !running.get()) break // stopping; samples already read still count
                reads += 1
                if (n < 0) {
                    readErrors += 1
                    consecutiveErrors += 1
                    ring.record(DiscontinuityKind.READ_ERROR, framesRead, 0, n.toLong())
                    declare(0)
                    if (n == ERROR_DEAD_OBJECT || consecutiveErrors >= options.maxConsecutiveReadErrors) {
                        fail("capture read error $n after $consecutiveErrors consecutive errors")
                        break
                    }
                    continue
                }
                consecutiveErrors = 0
                if (n == 0) continue
                if (pendingShortRead) {
                    // A short read breaks continuity before the next samples; it is declared
                    // only when samples follow, so the end of a finite input is not a break.
                    declare(0)
                    pendingShortRead = false
                }
                val position = capture.framePosition()
                if (position >= 0) {
                    if (firstFramePosition < 0) firstFramePosition = position
                    lastFramePosition = position
                    val lost = estimator.update(position, framesRead + n - framesBefore)
                    if (lost > 0) {
                        ring.record(DiscontinuityKind.OVERRUN_ESTIMATE, framesRead, lost, position)
                        declare(lost)
                    }
                }
                if (firstPushWallNanos == 0L) firstPushWallNanos = System.nanoTime()
                val status = engine.push(n)
                if (status == CyrinxStatus.BUSY) {
                    pushBusy += 1
                    ring.record(DiscontinuityKind.INGRESS_OVERFLOW, framesRead, 0, 0)
                } else if (status != CyrinxStatus.OK) {
                    fail("push returned ${CyrinxStatus.name(status)}")
                    break
                }
                framesRead += n
                pushedFrames += n
                if (n < readFrames) {
                    shortReads += 1
                    ring.record(DiscontinuityKind.SHORT_READ, framesRead, 0, (readFrames - n).toLong())
                    pendingShortRead = true
                }
            }
        } catch (t: Throwable) {
            fail("capture thread: ${t.javaClass.simpleName}: ${t.message}")
        } finally {
            captureAlive.set(false)
        }
    }

    private fun workerLoop() {
        val cpu = options.threadCpuNanos
        val cpuStart = cpu()
        var inputEnded = false
        var endDeclared = false
        var endMark = -1L // where the end was declared, until that comes back as an event
        var fullSinceNanos = 0L
        try {
            while (true) {
                val captureDone = !captureAlive.get()
                val t0 = cpu()
                val status = engine.process()
                processCalls += 1
                if (status != CyrinxStatus.OK && status != CyrinxStatus.BUSY) {
                    fail("process returned ${CyrinxStatus.name(status)}")
                    break
                }
                var drained = 0
                while (events.remainingCapacity() > 0) {
                    val event = engine.drain() ?: break
                    if (event is RxEvent.Gap && event.startSample == endMark && event.endSample == endMark) {
                        endMark = -1L // ours, and nothing was lost
                        continue
                    }
                    events.offer(event)
                    drained += 1
                    eventsDelivered += 1
                    when (event) {
                        is RxEvent.Frame -> framesDelivered += 1
                        is RxEvent.Gap -> gapsDelivered += 1
                    }
                    lastEventWallNanos = System.nanoTime()
                }
                val snapshot = engine.snapshot()
                consumedPosition.set(snapshot.consumerPosition)
                lastSnapshot = snapshot
                val spent = cpu() - t0
                processCpuNanos += spent
                synchronized(discontinuityLog) {
                    val before = discontinuityLog.size
                    ring.drainTo(discontinuityLog)
                    if (discontinuityLog.size > options.discontinuityLogLimit) {
                        discontinuityLog.subList(maxOf(before, options.discontinuityLogLimit), discontinuityLog.size)
                            .clear()
                    }
                }
                val queueFull = events.remainingCapacity() == 0
                if (queueFull) {
                    eventQueueFullPasses += 1
                    if (fullSinceNanos == 0L) fullSinceNanos = System.nanoTime()
                } else {
                    fullSinceNanos = 0L
                }
                if (captureDone) {
                    if (!endDeclared && gapsAreIn()) {
                        // Say that the input has ended, so the receiver decodes a last frame at once instead of
                        // waiting for the samples after it. Once only: when no record is free, it keeps the mark.
                        engine.declareGap(0)
                        endMark = engine.snapshot().producerPosition
                        endDeclared = true
                    }
                    if (endDeclared && !inputEnded && gapsAreIn()) {
                        inputEnded = true
                        continue
                    }
                    val idle = inputEnded && status == CyrinxStatus.OK && snapshot.queuedEvents == 0 &&
                        snapshot.consumerPosition >= snapshot.producerPosition
                    val abandoned = queueFull && System.nanoTime() - fullSinceNanos > 2_000_000_000L
                    if (idle || abandoned || state == State.FAILED) break
                }
                if (drained == 0 && status == CyrinxStatus.OK) Thread.sleep(options.workerIdleMillis)
            }
        } catch (t: Throwable) {
            fail("worker thread: ${t.javaClass.simpleName}: ${t.message}")
        } finally {
            workerCpuNanos = cpu() - cpuStart
            workerDone.countDown()
        }
    }

    /** A flat record of the stream for logs and result files. */
    fun report(): Map<String, Any?> {
        val s = lastSnapshot
        return linkedMapOf(
            "state" to state.name,
            "failure" to failure,
            "capture" to capture.describe(),
            "read_frames" to options.readFrames,
            "frames_read" to framesRead,
            "reads" to reads,
            "short_reads" to shortReads,
            "read_errors" to readErrors,
            "push_busy" to pushBusy,
            "declared_gaps" to declaredGaps,
            "declared_gap_frames" to declaredGapFrames,
            "route_changes" to routeChanges,
            "first_frame_position" to firstFramePosition,
            "last_frame_position" to lastFramePosition,
            "overrun_lower_bound_frames" to estimator.declaredFrames,
            "end_of_input" to endOfInput,
            "process_calls" to processCalls,
            "events_delivered" to eventsDelivered,
            "frames_delivered" to framesDelivered,
            "gaps_delivered" to gapsDelivered,
            "event_queue_capacity" to options.eventQueueCapacity,
            "event_queue_full_passes" to eventQueueFullPasses,
            "worker_cpu_ns" to workerCpuNanos,
            "process_cpu_ns" to processCpuNanos,
            "discontinuities_recorded" to ring.recorded,
            "discontinuities_dropped_from_ring" to ring.dropped,
            "snapshot" to s,
        )
    }

    companion object {
        /** AudioRecord.ERROR_DEAD_OBJECT: the route or server died; capture must be reopened. */
        const val ERROR_DEAD_OBJECT = -6
    }
}
