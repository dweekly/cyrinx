package com.dweekly.cyrinx.audio

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackQueueTest {
    @Test
    fun staysAtTheStartWithoutUnderruns() {
        val queue = PlaybackQueuePolicy(startFrames = 7_696, stepFrames = 3_848, capacityFrames = 15_392)
        repeat(1_000) { assertFalse(queue.onUnderrunCount(0)) }
        assertEquals(7_696, queue.limitFrames)
        assertEquals(0, queue.raises)
    }

    @Test
    fun growsOneStepPerEpisodeAndStopsAtCapacity() {
        val queue = PlaybackQueuePolicy(startFrames = 200, stepFrames = 100, capacityFrames = 350)
        assertTrue(queue.onUnderrunCount(1))
        assertEquals(300, queue.limitFrames)
        assertFalse("the same total again is not a new underrun", queue.onUnderrunCount(1))
        assertTrue("several at once are one step", queue.onUnderrunCount(4))
        assertEquals("the last step is cut at the allocated space", 350, queue.limitFrames)
        assertFalse(queue.onUnderrunCount(5))
        assertEquals(350, queue.limitFrames)
        assertEquals(2, queue.raises)
    }

    @Test
    fun startingAtCapacityNeverGrows() {
        val queue = PlaybackQueuePolicy(startFrames = 400, stepFrames = 100, capacityFrames = 400)
        assertFalse(queue.onUnderrunCount(3))
        assertEquals(400, queue.limitFrames)
    }

    @Test
    fun anUnavailableCountIsNotAnUnderrun() {
        val queue = PlaybackQueuePolicy(startFrames = 200, stepFrames = 100, capacityFrames = 400)
        assertFalse(queue.onUnderrunCount(-1))
        assertEquals(200, queue.limitFrames)
    }

    @Test
    fun refusesAStartOutsideTheAllocatedSpace() {
        assertThrows(IllegalArgumentException::class.java) { PlaybackQueuePolicy(401, 100, 400) }
        assertThrows(IllegalArgumentException::class.java) { PlaybackQueuePolicy(0, 100, 400) }
        assertThrows(IllegalArgumentException::class.java) { PlaybackQueuePolicy(200, 0, 400) }
    }

    @Test
    fun aWriterBlockMayFillAtMostHalfTheQueue() {
        PlaybackQueuePolicy.requireBlockFits(480, 960)
        PlaybackQueuePolicy.requireBlockFits(48_000, 0) // a file has no queue
        assertThrows(IllegalArgumentException::class.java) { PlaybackQueuePolicy.requireBlockFits(481, 960) }
    }
}
