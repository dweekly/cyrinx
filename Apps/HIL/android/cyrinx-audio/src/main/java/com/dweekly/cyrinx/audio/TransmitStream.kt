package com.dweekly.cyrinx.audio

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

data class TransmitOptions(
    /** Frames per render and write (480 is 10 ms at 48 kHz). */
    val writeFrames: Int = 480,
    /** Kotlin event queue capacity. When it is full, events wait in the C transmitter, which keeps
     * a message's queue slot until they are read: a caller that never polls ends up with
     * [TransmitStream.send] refusing messages as BUSY. */
    val eventQueueCapacity: Int = 256,
    val commandQueueCapacity: Int = 64,
    val discontinuityCapacity: Int = 256,
    val discontinuityLogLimit: Int = 1000,
    val controlIdleMillis: Long = 5,
    val renderThreadPriority: Int? = -19, // THREAD_PRIORITY_URGENT_AUDIO
    val threadCpuNanos: () -> Long = { android.os.Debug.threadCpuTimeNanos() },
)

/**
 * A running transmit path: a control thread that owns every C control call (enqueue, prepare,
 * poll_event, snapshot), and a writer thread that calls the C render and writes the samples to
 * the sink. The waveform is the C transmitter's; this class moves samples and events.
 *
 * The writer loop, after start, allocates nothing and creates no JNI object.
 */
class TransmitStream(
    val engine: TxEngine,
    val render: PcmRender,
    val options: TransmitOptions = TransmitOptions(),
) {
    enum class State { NEW, RUNNING, STOPPED, FAILED, CLOSED }

    @Volatile
    var state: State = State.NEW
        private set

    private val closing = Any()

    @Volatile
    var failure: String? = null
        private set

    private val events = ArrayBlockingQueue<TxEvent>(options.eventQueueCapacity)
    /**
     * Work for the control thread, the only one that may call the C transmitter. A command that comes too
     * late for that thread is refused instead, which any thread may do.
     */
    private class Command(val run: () -> Unit, val refuse: () -> Unit)

    private val commands = ArrayBlockingQueue<Command>(options.commandQueueCapacity)
    private val ring = DiscontinuityRing(options.discontinuityCapacity)
    private val buffer: ByteBuffer =
        ByteBuffer.allocateDirect(options.writeFrames * render.encoding.bytesPerSample).order(ByteOrder.nativeOrder())
    private val running = AtomicBoolean(false)
    private var writerThread: Thread? = null
    private var controlThread: Thread? = null
    private var controlDone = CountDownLatch(0)
    private val discontinuityLog = ArrayList<Discontinuity>()

    @Volatile var framesRendered = 0L
        private set
    @Volatile var framesWritten = 0L
        private set
    @Volatile var shortWrites = 0L
        private set
    @Volatile var writeErrors = 0L
        private set
    @Volatile var outputUnderruns = 0L
        private set
    @Volatile var routeChanges = 0L
        private set
    @Volatile var firstFramePosition = -1L
        private set
    @Volatile var lastFramePosition = -1L
        private set
    @Volatile var renderCpuNanos = 0L
        private set
    @Volatile var controlCpuNanos = 0L
        private set
    @Volatile var prepared = 0L
        private set
    @Volatile var lastSnapshot: TxSnapshot? = null
        private set

    init {
        engine.bind(buffer, render.encoding, options.writeFrames)
    }

    private var underrunsAtStart = -1

    /** Start playback and both threads. From NEW only: a stopped stream cannot be started again. */
    @Synchronized
    fun start() {
        check(state == State.NEW) { "start from $state" }
        running.set(true)
        controlDone = CountDownLatch(1)
        state = State.RUNNING
        controlThread = Thread(::controlLoop, "cyrinx-tx-control").also { it.start() }
        // Before playback starts: an underrun ahead of the first write counts too.
        underrunsAtStart = render.underrunCount()
        render.start()
        writerThread = Thread(::writerLoop, "cyrinx-tx-writer").also { it.start() }
    }

    /**
     * Queue one payload for [profileId] on the control thread and wait for the C answer, not for
     * the sound. Returns the message handle, which [poll]'s events carry; throws
     * [CyrinxException] with BUSY when the command queue or the C queue is full, and
     * [IllegalStateException] once [stop] has begun. A
     * [java.util.concurrent.TimeoutException] means only that no answer came in time: the message
     * may still be sent, so leave [payload] unchanged, since it is copied on the control thread.
     * [timeoutMillis] applies to each of the two waits, for the command queue and for the answer.
     * Must not be called on the control thread.
     */
    fun send(profileId: Int, payload: ByteArray, timeoutMillis: Long = 5_000): Long {
        check(state == State.RUNNING) { "send in $state" }
        check(Thread.currentThread() !== controlThread) { "send from the control thread would deadlock" }
        val result = CompletableFuture<Long>()
        val command = Command(
            run = {
                try {
                    check(running.get()) { "send after stop" } // the writer has ended: it would never play
                    result.complete(engine.enqueue(profileId, payload.copyOf()))
                } catch (t: Throwable) {
                    result.completeExceptionally(t)
                }
            },
            refuse = { result.completeExceptionally(IllegalStateException("send after stop")) },
        )
        if (!commands.offer(command, timeoutMillis, TimeUnit.MILLISECONDS)) {
            throw CyrinxException(CyrinxStatus.BUSY, "transmit command queue full")
        }
        // Once the control thread is done nobody else answers the command.
        if (controlDone.count == 0L) refuseLeftCommands()
        try {
            return result.get(timeoutMillis, TimeUnit.MILLISECONDS)
        } catch (e: ExecutionException) {
            throw e.cause ?: e
        }
    }

    /**
     * Request cancellation of every unfinished message (cyrinx_stream_tx_flush), without waiting.
     * The request is lost if the command queue is full, or if the stream stops before it is reached.
     */
    fun flush() {
        commands.offer(Command(run = { engine.flush() }, refuse = {}))
    }

    /** Next event, waiting up to [timeoutMillis]; null on timeout. Once the control
     * thread has ended, returns only what had already reached the Kotlin queue. */
    fun poll(timeoutMillis: Long): TxEvent? = events.poll(timeoutMillis, TimeUnit.MILLISECONDS)

    /**
     * Stop without waiting for queued messages: ask the writer to end and wait for it, stop the
     * sink, then wait for the control thread. Each wait is at most [joinMillis]; if a thread is
     * still running after both, the state is FAILED. Messages not yet played are abandoned,
     * and [AudioTrackRender] discards the sound still in its buffer. To let a
     * message finish, wait for its COMPLETED event and then for the platform buffer to play out:
     * COMPLETED means the samples were rendered, not that they were heard.
     */
    @Synchronized
    fun stop(joinMillis: Long = 10_000) {
        if (state != State.RUNNING && state != State.FAILED) return
        running.set(false)
        writerThread?.join(joinMillis)
        try {
            render.stop()
        } catch (t: Throwable) {
            fail("render stop: ${t.javaClass.simpleName}: ${t.message}")
        }
        controlThread?.join(joinMillis)
        if (writerThread?.isAlive == true || controlThread?.isAlive == true) {
            fail("threads did not stop within $joinMillis ms")
        } else if (state != State.FAILED) {
            state = State.STOPPED
        }
    }

    /** Stop if needed and release the sink, and the native context if both threads have ended. */
    @Synchronized
    fun close() {
        if (state == State.CLOSED) return
        stop()
        val stuck = writerThread?.isAlive == true || controlThread?.isAlive == true
        if (!stuck) engine.destroy()
        render.release()
        synchronized(closing) { state = State.CLOSED }
    }

    fun discontinuities(): List<Discontinuity> = synchronized(discontinuityLog) { discontinuityLog.toList() }

    private fun fail(reason: String) {
        if (failure == null) failure = reason
        // A thread that outlived close() changes nothing. Not this object's own lock: stop() holds it while
        // it waits for the thread that may be failing.
        synchronized(closing) { if (state != State.CLOSED) state = State.FAILED }
        running.set(false)
    }

    private fun writerLoop() {
        options.renderThreadPriority?.let {
            try {
                android.os.Process.setThreadPriority(it)
            } catch (_: Throwable) {
            }
        }
        val cpu = options.threadCpuNanos
        val cpuStart = cpu()
        val frames = options.writeFrames
        var lastUnderruns = underrunsAtStart
        try {
            while (running.get()) {
                if (render.consumeRouteChange()) {
                    routeChanges += 1
                    ring.record(DiscontinuityKind.ROUTE_CHANGE, framesRendered, 0, 0)
                }
                val status = engine.render(frames)
                if (status != CyrinxStatus.OK) {
                    fail("render returned ${CyrinxStatus.name(status)}")
                    break
                }
                framesRendered += frames
                val n = render.write(buffer, frames)
                if (n < 0) {
                    writeErrors += 1
                    ring.record(DiscontinuityKind.WRITE_ERROR, framesRendered, frames.toLong(), n.toLong())
                    if (n == ERROR_DEAD_OBJECT) {
                        fail("render write error $n")
                        break
                    }
                    continue
                }
                framesWritten += n
                if (n < frames) {
                    shortWrites += 1
                    ring.record(DiscontinuityKind.SHORT_WRITE, framesRendered, (frames - n).toLong(), 0)
                }
                val position = render.framePosition()
                if (position >= 0) {
                    if (firstFramePosition < 0) firstFramePosition = position
                    lastFramePosition = position
                }
                val underruns = render.underrunCount()
                if (underruns >= 0) {
                    if (lastUnderruns >= 0 && underruns > lastUnderruns) {
                        outputUnderruns += (underruns - lastUnderruns)
                        ring.record(DiscontinuityKind.OUTPUT_UNDERRUN, framesRendered, 0, (underruns - lastUnderruns).toLong())
                    }
                    lastUnderruns = underruns
                }
            }
        } catch (t: Throwable) {
            fail("writer thread: ${t.javaClass.simpleName}: ${t.message}")
        } finally {
            renderCpuNanos = cpu() - cpuStart
        }
    }

    private fun controlLoop() {
        val cpu = options.threadCpuNanos
        val cpuStart = cpu()
        try {
            while (true) {
                val writerRunning = writerThread?.isAlive == true || running.get()
                val command = commands.poll(options.controlIdleMillis, TimeUnit.MILLISECONDS)
                command?.run?.invoke()
                while (true) {
                    engine.prepare() ?: break
                    prepared += 1
                }
                while (events.remainingCapacity() > 0) {
                    val event = engine.pollEvent() ?: break
                    events.offer(event)
                }
                lastSnapshot = engine.snapshot()
                synchronized(discontinuityLog) {
                    val before = discontinuityLog.size
                    ring.drainTo(discontinuityLog)
                    if (discontinuityLog.size > options.discontinuityLogLimit) {
                        discontinuityLog.subList(maxOf(before, options.discontinuityLogLimit), discontinuityLog.size)
                            .clear()
                    }
                }
                if (!writerRunning) break
            }
        } catch (t: Throwable) {
            fail("control thread: ${t.javaClass.simpleName}: ${t.message}")
        } finally {
            controlCpuNanos = cpu() - cpuStart
            controlDone.countDown()
            refuseLeftCommands() // one queued before the count changed; send() sees to any later one
        }
    }

    /** Sends that arrived after stop are refused at once, not left waiting. */
    private fun refuseLeftCommands() {
        while (true) (commands.poll() ?: break).refuse()
    }

    fun report(): Map<String, Any?> = linkedMapOf(
        "state" to state.name,
        "failure" to failure,
        "render" to render.describe(),
        "write_frames" to options.writeFrames,
        "frames_rendered" to framesRendered,
        "frames_written" to framesWritten,
        "short_writes" to shortWrites,
        "write_errors" to writeErrors,
        "output_underruns" to outputUnderruns,
        "route_changes" to routeChanges,
        "first_frame_position" to firstFramePosition,
        "last_frame_position" to lastFramePosition,
        "prepared" to prepared,
        "render_cpu_ns" to renderCpuNanos,
        "control_cpu_ns" to controlCpuNanos,
        "discontinuities_recorded" to ring.recorded,
        "discontinuities_dropped_from_ring" to ring.dropped,
        "snapshot" to lastSnapshot,
    )

    companion object {
        const val ERROR_DEAD_OBJECT = -6
    }
}
