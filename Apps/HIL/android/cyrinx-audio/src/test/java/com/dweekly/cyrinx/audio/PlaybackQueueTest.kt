package com.dweekly.cyrinx.audio

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class PlaybackQueueTest {
    /** Starts like an AudioTrack, with the queue as long as the space there is. */
    private class FakeDevice(override var capacityFrames: Int) : PlaybackQueueDevice {
        override var underrunCount = 0
        override var queueFrames = capacityFrames
        var refuse = false
        var grantLess = 0
        val requests = ArrayList<Int>()

        override fun requestQueueFrames(frames: Int) {
            requests += frames
            if (!refuse) queueFrames = minOf(frames - grantLess, capacityFrames)
        }
    }

    private fun queue(device: FakeDevice, start: Int = 200, step: Int = 100, max: Int = 400) =
        PlaybackQueue(device, startFrames = start, stepFrames = step, maxFrames = max)

    @Test
    fun startsShortAndStaysThereWithoutUnderruns() {
        val device = FakeDevice(400)
        val queue = queue(device)
        repeat(1_000) { queue.beforeWrite() }
        assertEquals(200, device.queueFrames)
        assertEquals(200, queue.framesAtStart)
        assertEquals("nothing is asked for again", listOf(200), device.requests)
        assertEquals(0, queue.raises)
    }

    @Test
    fun growsOneStepPerEpisodeAndStopsAtTheLimit() {
        val device = FakeDevice(1_000)
        val queue = queue(device, max = 350)
        device.underrunCount = 1
        queue.beforeWrite()
        assertEquals(300, device.queueFrames)
        queue.beforeWrite()
        assertEquals("the same total again is not a new underrun", 300, device.queueFrames)
        device.underrunCount = 4
        queue.beforeWrite()
        assertEquals("several at once are one step, cut at the limit", 350, device.queueFrames)
        device.underrunCount = 5
        queue.beforeWrite()
        assertEquals("more space than asked for is not used", 350, device.queueFrames)
        assertEquals(2, queue.raises)
    }

    @Test
    fun neverShortensAQueueThePlatformLengthened() {
        val device = FakeDevice(400)
        val queue = queue(device)
        device.queueFrames = 400 // a new route: the platform made the track again
        device.underrunCount = 1
        queue.beforeWrite()
        assertEquals(400, device.queueFrames)
        assertEquals(0, queue.raises)
    }

    @Test
    fun aRefusedStepIsNotCountedAndIsTriedAgain() {
        val device = FakeDevice(400)
        val queue = queue(device)
        device.refuse = true
        device.underrunCount = 1
        queue.beforeWrite()
        assertEquals(0, queue.raises)
        device.refuse = false
        device.underrunCount = 2
        queue.beforeWrite()
        assertEquals(300, device.queueFrames)
        assertEquals(1, queue.raises)
    }

    @Test
    fun stepsFromWhatWasGranted() {
        val device = FakeDevice(400).apply { grantLess = 8 }
        val queue = queue(device)
        assertEquals(192, queue.framesAtStart)
        device.underrunCount = 1
        queue.beforeWrite()
        assertEquals(listOf(200, 292), device.requests)
    }

    @Test
    fun aFixedQueueStaysFixed() {
        val device = FakeDevice(1_000)
        val queue = queue(device, start = 400)
        device.underrunCount = 3
        queue.beforeWrite()
        assertEquals(400, device.queueFrames)
    }

    @Test
    fun anUnavailableCountIsNotAnUnderrun() {
        val device = FakeDevice(400).apply { underrunCount = -1 }
        queue(device).beforeWrite()
        assertEquals(200, device.queueFrames)
    }

    @Test
    fun refusesAStartOverTheLimit() {
        assertThrows(IllegalArgumentException::class.java) { queue(FakeDevice(400), start = 401) }
        assertThrows(IllegalArgumentException::class.java) { queue(FakeDevice(400), start = 0) }
        assertThrows(IllegalArgumentException::class.java) { queue(FakeDevice(400), step = 0) }
    }

    @Test
    fun theDefaultRequestIsShortAndLowLatency() {
        val request = RenderRequest(48_000)
        assertEquals(2, request.bufferMultiple)
        assertEquals(4, request.maxBufferMultiple)
        assertEquals("AudioTrack.PERFORMANCE_MODE_LOW_LATENCY", 1, request.performanceMode)
        assertThrows(IllegalArgumentException::class.java) { request.copy(maxBufferMultiple = 1) }
        assertThrows(IllegalArgumentException::class.java) { request.copy(maxBufferMultiple = 65) }
    }
}
