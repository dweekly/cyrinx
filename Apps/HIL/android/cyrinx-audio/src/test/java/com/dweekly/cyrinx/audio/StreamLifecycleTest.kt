package com.dweekly.cyrinx.audio

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.nio.ByteBuffer
import java.util.Collections
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * The adapter threads against fake engines and fake audio: which thread makes which C call,
 * what a short read, a read error and the end of input do, stop and restart, and that a full
 * event queue loses nothing.
 */
class StreamLifecycleTest {
    private val cpu: () -> Long = { System.nanoTime() }

    /** Records calls; one FRAME event per [framesPerEvent] pushed frames. */
    private class FakeRxEngine(override val channels: Int = 1, val framesPerEvent: Long = 960, val tail: Long = 0) :
        RxEngine {
        val calls = ConcurrentLinkedQueue<String>()
        val threads = Collections.synchronizedMap(HashMap<String, MutableSet<String>>())
        val pushed = AtomicLong(0)
        val producer = AtomicLong(0)
        var consumer = 0L
        var sequence = 0L
        var generation = 0
        val pending = ArrayDeque<RxEvent>()
        val gaps = AtomicInteger(0)
        var bound = false
        var destroyed = false

        /** With one event slot, process() hands out one event at a time and takes no gap while it is taken. */
        var oneSlot = false
        private var heldBack: Pair<Long, Long>? = null // a gap declared while the one record was in use

        private fun note(name: String) {
            calls += name
            threads.getOrPut(name) { Collections.synchronizedSet(HashSet()) }.add(Thread.currentThread().name)
        }

        override fun bind(buffer: ByteBuffer, encoding: PcmEncoding, capacityFrames: Int) {
            bound = true
        }

        override fun push(frames: Int): Int {
            note("push")
            if (frames == 0 && !publishHeldBack()) return CyrinxStatus.BUSY
            pushed.addAndGet(frames.toLong())
            producer.addAndGet(frames.toLong())
            return CyrinxStatus.OK
        }

        @Synchronized
        override fun declareGap(missingFrames: Long): Int {
            note("declareGap")
            gaps.incrementAndGet()
            val start = producer.get()
            producer.addAndGet(missingFrames)
            val gap = start to producer.get()
            heldBack = heldBack?.copy(second = gap.second) ?: gap
            return if (publishHeldBack()) CyrinxStatus.OK else CyrinxStatus.BUSY
        }

        private fun publishHeldBack(): Boolean {
            val gap = heldBack ?: return true
            if (oneSlot && pendingGaps.isNotEmpty()) return false
            pendingGaps += gap
            heldBack = null
            return true
        }

        private val pendingGaps = Collections.synchronizedList(ArrayList<Pair<Long, Long>>())

        override fun process(): Int {
            note("process")
            if (oneSlot) return processOne()
            synchronized(pendingGaps) {
                val end = pendingGaps.firstOrNull()?.first ?: Long.MIN_VALUE
                while (tail > 0 && consumer + framesPerEvent <= end) {
                    consumer += framesPerEvent
                    pending += frame(consumer)
                }
                pendingGaps.forEach { (s, e) -> pending += gap(s, e) }
                pendingGaps.clear()
            }
            val target = producer.get()
            while (consumer + framesPerEvent + tail <= target) {
                consumer += framesPerEvent
                pending += frame(consumer)
            }
            return CyrinxStatus.OK
        }

        private fun processOne(): Int {
            if (pending.isNotEmpty()) return CyrinxStatus.BUSY
            val end = pendingGaps.firstOrNull()?.first
            if (consumer + framesPerEvent + (if (end == null) tail else 0) <= (end ?: producer.get())) {
                consumer += framesPerEvent
                pending += frame(consumer)
            } else if (end != null) {
                val (s, e) = pendingGaps.removeAt(0)
                pending += gap(s, e)
            }
            return CyrinxStatus.OK
        }

        private fun gap(s: Long, e: Long): RxEvent {
            val meta = LongArray(19).also {
                it[0] = RxEvent.KIND_GAP; it[7] = RxEvent.GAP_DECLARED; it[8] = generation.toLong()
                it[9] = sequence++; it[14] = s; it[15] = e
            }
            return RxEvent.fromNative(meta, DoubleArray(3), ByteArray(0), ByteArray(0), ByteArray(32))
        }

        private fun frame(end: Long): RxEvent {
            val meta = LongArray(19).also {
                it[0] = RxEvent.KIND_FRAME; it[5] = 1; it[6] = 1; it[8] = generation.toLong(); it[9] = sequence++
                it[10] = end - framesPerEvent; it[11] = end; it[16] = 4
            }
            return RxEvent.fromNative(meta, DoubleArray(3), ByteArray(4) { 7 }, byteArrayOf(1), ByteArray(32))
        }

        override fun drain(): RxEvent? {
            note("drain")
            return pending.removeFirstOrNull()
        }

        override fun snapshot(): RxSnapshot {
            note("snapshot")
            val v = LongArray(CyrinxNative.RX_SNAPSHOT_LONGS)
            v[3] = generation.toLong(); v[4] = pending.size.toLong(); v[8] = producer.get()
            v[9] = maxOf(consumer, producer.get() - producer.get() % framesPerEvent).coerceAtMost(producer.get())
            // Everything pushed is consumed once process has run.
            v[9] = producer.get()
            return RxSnapshot.fromNative(v)
        }

        override fun reset() {
            note("reset")
            generation += 1
            sequence = 0
            consumer = 0
            producer.set(0)
            pending.clear()
        }

        override fun destroy() {
            note("destroy")
            destroyed = true
        }
    }

    /** Serves a script of read results: a positive count, a negative error or END_OF_INPUT. */
    private class ScriptedCapture(script: List<Int>, val tailBlocking: Boolean = false) : PcmCapture {
        override val channels = 1
        override val sampleRate = 48000
        override val encoding = PcmEncoding.FLOAT
        override val bufferFrames = 0
        private val original = script
        private var steps = ArrayDeque(script)
        @Volatile var stopped = false
        var starts = 0

        override fun start() {
            starts += 1
            steps = ArrayDeque(original)
            stopped = false
        }

        override fun read(buffer: ByteBuffer, frames: Int): Int {
            val next = steps.removeFirstOrNull()
            if (next == null) {
                if (!tailBlocking) return PcmCapture.END_OF_INPUT
                while (!stopped) Thread.sleep(1)
                return 0
            }
            return if (next > 0) minOf(next, frames) else next
        }

        override fun framePosition() = -1L
        override fun consumeRouteChange() = false
        override fun stop() {
            stopped = true
        }
        override fun release() {}
        override fun describe() = mapOf("kind" to "scripted")
    }

    private fun options(queue: Int = 64) = ReceiveOptions(
        readFrames = 480, eventQueueCapacity = queue, captureThreadPriority = null, threadCpuNanos = cpu,
        workerIdleMillis = 1,
    )

    private fun collect(stream: ReceiveStream): List<RxEvent> {
        val events = ArrayList<RxEvent>()
        while (true) {
            val event = stream.poll(20)
            if (event != null) {
                events += event
                continue
            }
            if (stream.awaitWorker(0)) {
                while (true) events += stream.poll(0) ?: break
                return events
            }
        }
    }

    @Test
    fun callsStayOnTheirThreadsAndEndOfInputFinishes() {
        val engine = FakeRxEngine()
        val stream = ReceiveStream(engine, ScriptedCapture(List(10) { 480 }), options())
        assertTrue(engine.bound)
        stream.start()
        val events = collect(stream)
        stream.close()
        assertEquals(5, events.count { it is RxEvent.Frame })
        assertEquals(4800L, stream.framesRead)
        assertTrue(stream.endOfInput)
        assertEquals(ReceiveStream.State.CLOSED, stream.state)
        assertTrue(engine.destroyed)
        // Producer calls on the capture thread; the worker makes only its zero-frame flush
        // after the capture thread ended.
        assertEquals(setOf("cyrinx-rx-capture", "cyrinx-rx-worker"), engine.threads["push"])
        assertEquals(setOf("cyrinx-rx-worker"), engine.threads["process"])
        assertEquals(setOf("cyrinx-rx-worker"), engine.threads["drain"])
        assertEquals(setOf("cyrinx-rx-worker"), engine.threads["snapshot"])
    }

    @Test
    fun aShortReadDeclaresABreakOnlyWhenSamplesFollow() {
        val engine = FakeRxEngine()
        val stream = ReceiveStream(engine, ScriptedCapture(listOf(480, 200, 480, 480, 100)), options())
        stream.start()
        val events = collect(stream)
        stream.close()
        assertEquals(2L, stream.shortReads)
        // The short read of 200 is followed by samples: one zero-length break at 680. The final
        // short read of 100 ends the input: the mark for the receiver is not reported as a gap.
        assertEquals(1L, stream.declaredGaps)
        assertEquals(2, engine.gaps.get())
        val gaps = events.filterIsInstance<RxEvent.Gap>()
        assertEquals(1, gaps.size)
        assertEquals(680L, gaps[0].startSample)
        assertEquals(680L, gaps[0].endSample)
        assertTrue(gaps[0].declared)
        val kinds = stream.discontinuities().map { it.kind }
        assertEquals(listOf(DiscontinuityKind.SHORT_READ, DiscontinuityKind.SHORT_READ), kinds)
    }

    @Test
    fun readErrorsDeclareBreaksAndADeadRouteFails() {
        val engine = FakeRxEngine()
        val stream = ReceiveStream(engine, ScriptedCapture(listOf(480, -3, 480, ReceiveStream.ERROR_DEAD_OBJECT, 480)), options())
        stream.start()
        collect(stream)
        assertEquals(ReceiveStream.State.FAILED, stream.state)
        assertTrue(stream.failure!!.contains("-6"))
        assertEquals(2L, stream.readErrors)
        assertEquals(2L, stream.declaredGaps)
        stream.close()
        assertEquals(ReceiveStream.State.CLOSED, stream.state)
    }

    @Test
    fun aFullEventQueueLosesNothing() {
        val engine = FakeRxEngine(framesPerEvent = 480)
        val stream = ReceiveStream(engine, ScriptedCapture(List(40) { 480 }), options(queue = 1))
        stream.start()
        val events = ArrayList<RxEvent>()
        while (events.size < 40) {
            val event = stream.poll(1000) ?: break
            events += event
            Thread.sleep(2)
        }
        assertTrue(stream.awaitWorker(5000))
        stream.close()
        assertEquals(40, events.size)
        assertEquals((0L until 40L).toList(), events.map { it.sequence })
        assertTrue(stream.eventQueueFullPasses > 0)
    }

    @Test
    fun stopThenRestartResetsTheReceiver() {
        val engine = FakeRxEngine()
        val capture = ScriptedCapture(List(4) { 480 }, tailBlocking = true)
        val stream = ReceiveStream(engine, capture, options())
        stream.start()
        Thread.sleep(100)
        stream.stop()
        assertEquals(ReceiveStream.State.STOPPED, stream.state)
        val first = ArrayList<RxEvent>()
        while (true) first += stream.poll(0) ?: break
        stream.restart()
        Thread.sleep(100)
        stream.stop()
        val second = ArrayList<RxEvent>()
        while (true) second += stream.poll(0) ?: break
        stream.close()
        assertEquals(2, capture.starts)
        assertEquals(1, engine.calls.count { it == "reset" })
        assertTrue(first.isNotEmpty() && first.all { it.generation == 0 })
        assertTrue(second.isNotEmpty() && second.all { it.generation == 1 })
        assertEquals(0L, second.first().sequence)
    }

    @Test
    fun aFrameThatEndsWithTheInputIsDecoded() {
        for (stopped in listOf(false, true)) {
            // The receiver holds a frame until 512 samples of tail, or a break, follow it.
            val engine = FakeRxEngine(tail = 512)
            val stream = ReceiveStream(engine, ScriptedCapture(List(4) { 480 }, tailBlocking = stopped), options())
            stream.start()
            if (stopped) {
                Thread.sleep(100)
                stream.stop()
            }
            val events = collect(stream)
            stream.close()
            assertEquals(listOf(960L, 1920L), events.map { (it as RxEvent.Frame).frameEndSample })
            assertEquals(0L, stream.gapsDelivered)
        }
    }

    @Test
    fun theEndMarkWaitsForAFreeRecordAndIsGivenOnce() {
        // The reader fell behind, so the receiver's one gap record is in use when the input ends: by the short
        // read at 2,400, declared when samples followed it.
        val engine = FakeRxEngine(framesPerEvent = 480, tail = 512).also { it.oneSlot = true }
        val stream = ReceiveStream(
            engine, ScriptedCapture(List(4) { 480 } + listOf(240, 480, 240, 480)), options(queue = 1),
        )
        stream.start()
        Thread.sleep(200)
        val events = collect(stream)
        stream.close()
        assertEquals(2, stream.gapsDelivered.toInt())
        assertEquals(3, engine.gaps.get()) // two short reads and the end
        assertEquals(7, events.filterIsInstance<RxEvent.Frame>().size)
    }

    @Test
    fun lifecycleMisuseIsRefused() {
        val stream = ReceiveStream(FakeRxEngine(), ScriptedCapture(emptyList()), options())
        stream.stop() // before start: no-op
        expectIllegalState { stream.restart() }
        stream.start()
        expectIllegalState { stream.start() }
        stream.close()
        stream.close()
        expectIllegalState { stream.start() }
    }

    @Test
    fun channelMismatchIsRefused() {
        try {
            ReceiveStream(FakeRxEngine(channels = 2), ScriptedCapture(emptyList()), options())
            fail("expected a channel mismatch")
        } catch (_: IllegalArgumentException) {
        }
    }

    private class FakeTxEngine(val capacity: Int = 2) : TxEngine {
        val threads = Collections.synchronizedMap(HashMap<String, MutableSet<String>>())
        private val queued = ArrayDeque<Long>()
        private var next = 1L
        private val events = ArrayDeque<TxEvent>()
        val rendered = AtomicLong(0)

        private fun note(name: String) {
            threads.getOrPut(name) { Collections.synchronizedSet(HashSet()) }.add(Thread.currentThread().name)
        }

        override fun bind(buffer: ByteBuffer, encoding: PcmEncoding, capacityFrames: Int) {}
        override fun render(frames: Int): Int {
            note("render")
            rendered.addAndGet(frames.toLong())
            return CyrinxStatus.OK
        }

        override fun enqueue(profileId: Int, payload: ByteArray): Long {
            note("enqueue")
            if (queued.size >= capacity) throw CyrinxException(CyrinxStatus.BUSY, "transmitter enqueue")
            val handle = next++
            queued += handle
            events += TxEvent.fromNative(longArrayOf(1, profileId.toLong(), handle, handle, 0, 0, 0, 0, 0, 0, 0, 0))
            return handle
        }

        override fun prepare(): Long? {
            note("prepare")
            return null
        }

        override fun cancel(message: Long) = CyrinxStatus.OK
        override fun flush(): Int {
            note("flush")
            return CyrinxStatus.OK
        }
        override fun pollEvent(): TxEvent? {
            note("poll")
            return events.removeFirstOrNull()
        }

        override fun snapshot(): TxSnapshot {
            note("snapshot")
            return TxSnapshot.fromNative(LongArray(19))
        }

        override fun reset() = CyrinxStatus.OK
        override fun destroy() {}
    }

    /** Counts one underrun as soon as it plays, before anything was written. */
    private class ShortRender(val shortEvery: Int) : PcmRender {
        override val sampleRate = 48000
        override val encoding = PcmEncoding.FLOAT
        override val bufferFrames = 0
        private var writes = 0
        private var underruns = 0
        override fun start() {
            underruns = 1
        }
        override fun write(buffer: ByteBuffer, frames: Int): Int {
            writes += 1
            Thread.sleep(1)
            return if (writes % shortEvery == 0) frames / 2 else frames
        }
        override fun framePosition() = -1L
        override fun underrunCount() = underruns
        override fun consumeRouteChange() = false
        override fun stop() {}
        override fun release() {}
        override fun describe() = mapOf("kind" to "fake")
    }

    @Test
    fun transmitCallsStayOnTheirThreadsAndAFullQueueIsReported() {
        val engine = FakeTxEngine(capacity = 2)
        val stream = TransmitStream(
            engine, ShortRender(shortEvery = 3),
            TransmitOptions(renderThreadPriority = null, threadCpuNanos = cpu, controlIdleMillis = 1),
        )
        stream.start()
        assertEquals(1L, stream.send(8, ByteArray(4)))
        assertEquals(2L, stream.send(8, ByteArray(4)))
        try {
            stream.send(8, ByteArray(4))
            fail("expected BUSY")
        } catch (e: CyrinxException) {
            assertEquals(CyrinxStatus.BUSY, e.status)
        }
        val accepted = listOfNotNull(stream.poll(1000), stream.poll(1000))
        assertEquals(listOf(TxEvent.Kind.ACCEPTED, TxEvent.Kind.ACCEPTED), accepted.map { it.kind })
        Thread.sleep(50)
        stream.stop()
        stream.close()
        assertEquals(1L, (stream.report()["output_underruns"] as Number).toLong())
        assertEquals(setOf("cyrinx-tx-control"), engine.threads["enqueue"])
        assertEquals(setOf("cyrinx-tx-control"), engine.threads["prepare"])
        assertEquals(setOf("cyrinx-tx-control"), engine.threads["poll"])
        assertEquals(setOf("cyrinx-tx-writer"), engine.threads["render"])
        assertTrue(stream.shortWrites > 0)
        assertEquals(stream.framesRendered, engine.rendered.get())
        assertTrue(stream.discontinuities().any { it.kind == DiscontinuityKind.SHORT_WRITE && it.missingFrames == 240L })
    }

    @Test
    fun aSendThatMeetsStopIsRefusedAtOnce() {
        // stop() waits for the writer, which is inside a write that takes a while; the state is still
        // RUNNING then, so send() lets the message through to the control thread.
        val engine = FakeTxEngine(capacity = 100)
        val writing = CountDownLatch(1)
        val goOn = CountDownLatch(1)
        val render = object : PcmRender by ShortRender(shortEvery = 1000) {
            override fun write(buffer: ByteBuffer, frames: Int): Int {
                writing.countDown()
                goOn.await()
                return frames
            }
        }
        val stream = TransmitStream(
            engine, render,
            TransmitOptions(renderThreadPriority = null, threadCpuNanos = cpu, controlIdleMillis = 1),
        )
        stream.start()
        writing.await()
        assertEquals(1L, stream.send(8, ByteArray(4)))
        val stopping = Thread { stream.stop() }.also { it.start() }
        while (stopping.state != Thread.State.TIMED_WAITING) Thread.sleep(1)
        assertEquals(TransmitStream.State.RUNNING, stream.state)
        expectIllegalState { stream.send(8, ByteArray(4)) }
        goOn.countDown()
        stopping.join()
        expectIllegalState { stream.send(8, ByteArray(4)) }
        stream.close()
    }

    @Test
    fun aSendAfterStopRunsNothingOfTheTransmitter() {
        // The flush reaches the queue after the control thread's last look; a late send then clears the queue.
        val engine = FakeTxEngine()
        val stream = TransmitStream(
            engine, ShortRender(shortEvery = 1000),
            TransmitOptions(renderThreadPriority = null, threadCpuNanos = cpu, controlIdleMillis = 1),
        )
        stream.start()
        stream.flush()
        Thread.sleep(50)
        stream.stop()
        stream.flush()
        // send() refuses a stopped stream before it gets that far: put it back to the moment before.
        TransmitStream::class.java.getDeclaredField("state").also { it.isAccessible = true }
            .set(stream, TransmitStream.State.RUNNING)
        expectIllegalState { stream.send(8, ByteArray(4)) }
        assertEquals(setOf("cyrinx-tx-control"), engine.threads["flush"])
        stream.close()
    }

    private fun expectIllegalState(block: () -> Unit) {
        try {
            block()
            fail("expected IllegalStateException")
        } catch (_: IllegalStateException) {
        }
    }
}
