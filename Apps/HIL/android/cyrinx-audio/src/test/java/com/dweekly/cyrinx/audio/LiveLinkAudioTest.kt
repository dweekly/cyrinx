package com.dweekly.cyrinx.audio

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * The live link's audio threads against a fake link and fake audio: every rendered sample
 * reaches the speaker in order, lost microphone samples are declared, a device that fails is
 * reported, and stopping leaves no thread inside a freed link.
 */
class LiveLinkAudioTest {
    /** Renders 0, 1, 2, ... and records what the capture thread calls. */
    private class FakeLink : LinkPcm {
        override val channels = 1
        val calls = ConcurrentLinkedQueue<String>()
        val users = AtomicInteger(1)
        private lateinit var out: ByteBuffer
        private var next = 0

        override fun bindCapture(buffer: ByteBuffer, encoding: PcmEncoding, frames: Int) = Unit

        override fun bindRender(buffer: ByteBuffer, encoding: PcmEncoding, frames: Int) {
            out = buffer
        }

        override fun push(frames: Int): Int {
            calls += "push $frames"
            return CyrinxStatus.OK
        }

        override fun declareGap(missing: Long): Int {
            calls += "gap $missing"
            return CyrinxStatus.OK
        }

        override fun render(frames: Int): Int {
            for (i in 0 until frames) out.putFloat(i * 4, (next++).toFloat())
            return CyrinxStatus.OK
        }

        override fun retain() {
            users.incrementAndGet()
        }

        override fun release() {
            users.decrementAndGet()
        }
    }

    /** Plays back [reads] as (result, frame position, route change), then waits for the stop. */
    private class FakeCapture(private val reads: List<Triple<Int, Long, Boolean>> = emptyList()) : PcmCapture {
        override val channels = 1
        override val sampleRate = 48_000
        override val encoding = PcmEncoding.FLOAT
        override val bufferFrames = 1000
        val stopped = CountDownLatch(1)
        val done = CountDownLatch(1)
        private var index = -1

        override fun start() = Unit

        override fun read(buffer: ByteBuffer, frames: Int): Int {
            index += 1
            if (index < reads.size) return reads[index].first
            done.countDown()
            stopped.await()
            return -3
        }

        override fun framePosition(): Long = reads[index].second

        override fun consumeRouteChange(): Boolean = reads[index].third

        override fun stop() = stopped.countDown()

        override fun release() = Unit

        override fun describe(): Map<String, String> = emptyMap()
    }

    /** Takes what [take] says of each write, up to [limit] frames, then waits for the stop. */
    private class FakeRender(private val limit: Int = 0, private val take: (Int, Int) -> Int) : PcmRender {
        override val sampleRate = 48_000
        override val encoding = PcmEncoding.FLOAT
        override val bufferFrames = 0
        val played = ArrayList<Float>()
        val stopped = CountDownLatch(1)
        val done = CountDownLatch(1)
        private var writes = 0

        override fun start() = Unit

        override fun write(buffer: ByteBuffer, frames: Int): Int {
            if (played.size >= limit) {
                done.countDown()
                stopped.await()
                return -3
            }
            buffer.clear()
            buffer.limit(frames * 4)
            val n = take(writes++, frames)
            for (i in 0 until n) played += buffer.getFloat(i * 4)
            return n
        }

        override fun framePosition(): Long = -1

        override fun underrunCount(): Int = -1

        override fun consumeRouteChange(): Boolean = false

        override fun stop() = stopped.countDown()

        override fun release() = Unit

        override fun describe(): Map<String, String> = emptyMap()
    }

    private val silent get() = FakeRender { _, n -> n }

    private fun audio(link: FakeLink, capture: PcmCapture, render: PcmRender) =
        LiveLinkAudio(link, capture, render, chunkFrames = 480, threadPriority = null)

    @Test(timeout = 20_000)
    fun aSpeakerThatTakesPartOfAChunkGetsTheRestNext() {
        val render = FakeRender(limit = 4800) { write, frames ->
            when (write % 4) {
                0 -> 100
                1 -> -1 // a transient error keeps the samples
                2 -> 0
                else -> frames
            }
        }
        val link = FakeLink()
        val audio = audio(link, FakeCapture(), render)
        audio.start()
        assertTrue(render.done.await(10, TimeUnit.SECONDS))
        assertTrue(audio.stop())
        assertEquals((0 until 4800).map { it.toFloat() }, render.played)
        assertEquals(4800L, audio.framesRendered)
        assertNull(audio.failure)
    }

    @Test(timeout = 20_000)
    fun lostMicrophoneSamplesAreDeclaredBeforeTheNextOnes() {
        val capture = FakeCapture(
            listOf(
                Triple(480, 480L, false),
                Triple(480, 960L, false),
                Triple(480, 11_440L, false), // 10,000 frames beyond the reads, 1,000 may be buffered
                Triple(200, 11_640L, false),
                Triple(480, 12_120L, false), // after a short read
                Triple(480, 12_600L, true), // after a route change
            ),
        )
        val link = FakeLink()
        val audio = audio(link, capture, silent)
        audio.start()
        assertTrue(capture.done.await(10, TimeUnit.SECONDS))
        assertTrue(audio.stop())
        assertEquals(
            listOf("push 480", "push 480", "gap 9000", "push 480", "push 200", "gap 0", "push 480", "gap 0", "push 480"),
            link.calls.toList(),
        )
        assertEquals(9000L, audio.framesLost)
        assertEquals(2600L, audio.framesCaptured)
    }

    @Test(timeout = 20_000)
    fun aDeadDeviceIsReportedInsteadOfRetriedForever() {
        val dead = ReceiveStream.ERROR_DEAD_OBJECT
        val microphone = audio(FakeLink(), FakeCapture(listOf(Triple(dead, -1L, false))), silent)
        val speaker = audio(FakeLink(), FakeCapture(), FakeRender(limit = 1) { _, _ -> dead })
        for (audio in listOf(microphone, speaker)) {
            audio.start()
            while (audio.failure == null) Thread.sleep(2)
            assertTrue(audio.stop())
        }
        assertTrue(microphone.failure!!.startsWith("microphone read error -6"))
        assertTrue(speaker.failure!!.startsWith("speaker write error -6"))
        assertEquals(1L, speaker.renderErrors)
    }

    @Test(timeout = 20_000)
    fun anInterruptedCallerStillWaitsForBothThreads() {
        val link = FakeLink()
        val slow = object : PcmCapture by FakeCapture() {
            override fun read(buffer: ByteBuffer, frames: Int): Int {
                val until = System.nanoTime() + 300_000_000
                while (System.nanoTime() < until) Thread.yield()
                return 480
            }

            override fun framePosition(): Long = -1

            override fun consumeRouteChange(): Boolean = false
        }
        val audio = audio(link, slow, silent)
        audio.start()
        Thread.sleep(50)
        Thread.currentThread().interrupt()
        val ended = audio.stop()
        assertTrue("the caller stays interrupted", Thread.interrupted())
        assertTrue(ended)
        assertEquals(1, link.users.get())
    }

    /** Reads of different lengths: the estimate counts the read that the position includes. */
    @Test(timeout = 20_000)
    fun aShortFirstReadDoesNotOverstateTheLoss() {
        // 680 of 11,680 frames read and at most 1,000 more in the platform's buffer: 10,000 lost.
        val capture = FakeCapture(listOf(Triple(200, 200L, false), Triple(480, 11_680L, false)))
        val link = FakeLink()
        val audio = audio(link, capture, silent)
        audio.start()
        assertTrue(capture.done.await(10, TimeUnit.SECONDS))
        assertTrue(audio.stop())
        assertEquals(10_000L, audio.framesLost)
    }

    @Test(timeout = 20_000)
    fun aThreadThatCannotBeCreatedLeavesNothingBehind() {
        val capture = FakeCapture()
        val link = FakeLink()
        val audio = LiveLinkAudio(link, capture, silent, chunkFrames = 480, threadPriority = null) { body, name ->
            if (name.endsWith("render")) throw OutOfMemoryError("no memory for a thread")
            Thread(body, name)
        }
        assertTrue(runCatching { audio.start() }.exceptionOrNull() is OutOfMemoryError)
        assertEquals("the microphone is stopped", 0L, capture.stopped.count)
        assertEquals("only the owner holds the link", 1, link.users.get())
    }

    @Test(timeout = 20_000)
    fun aThreadThatCannotStartLeavesNothingBehind() {
        val capture = FakeCapture()
        val link = FakeLink()
        val audio = LiveLinkAudio(link, capture, silent, chunkFrames = 480, threadPriority = null) { body, name ->
            object : Thread(body, name) {
                override fun start() {
                    if (name.endsWith("render")) throw OutOfMemoryError("unable to create native thread")
                    super.start()
                }
            }
        }
        val refused = runCatching { audio.start() }.exceptionOrNull()
        assertTrue("$refused", refused is OutOfMemoryError)
        assertEquals("the microphone is stopped", 0L, capture.stopped.count)
        assertEquals("only the owner holds the link", 1, link.users.get())
    }

    @Test(timeout = 20_000)
    fun aStuckThreadKeepsTheLinkUntilItReturns() {
        val reading = CountDownLatch(1)
        val unstick = CountDownLatch(1)
        val stuck = object : PcmCapture by FakeCapture() {
            override fun read(buffer: ByteBuffer, frames: Int): Int {
                reading.countDown()
                unstick.await()
                return PcmCapture.END_OF_INPUT
            }
        }
        val link = FakeLink()
        val audio = audio(link, stuck, silent)
        audio.start()
        reading.await()
        assertFalse(audio.stop(joinMillis = 100))
        link.release() // what LiveLink.close does
        assertEquals("the stuck thread still holds the link", 1, link.users.get())
        unstick.countDown()
        while (link.users.get() != 0) Thread.sleep(2)
    }
}
