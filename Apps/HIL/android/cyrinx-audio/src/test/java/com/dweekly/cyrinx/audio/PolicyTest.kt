package com.dweekly.cyrinx.audio

import android.content.ContextWrapper
import android.content.pm.PackageManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class PolicyTest {
    @Test
    fun unprocessedFirstThenDocumentedFallbacks() {
        val order = CaptureSourcePolicy.candidates(CaptureSource.UNPROCESSED, true, true)
        assertEquals(
            listOf(CaptureSource.UNPROCESSED, CaptureSource.VOICE_RECOGNITION, CaptureSource.MIC),
            order.map { it.source },
        )
        assertTrue(order.all { it.skipReason == null })
    }

    @Test
    fun unsupportedUnprocessedIsSkippedWithAReason() {
        val order = CaptureSourcePolicy.candidates(CaptureSource.UNPROCESSED, true, false)
        assertEquals(CaptureSource.UNPROCESSED, order[0].source)
        assertTrue(order[0].skipReason!!.contains("unsupported"))
        assertNull(order[1].skipReason)
    }

    @Test
    fun noFallbackMeansOneCandidate() {
        assertEquals(
            listOf(CaptureSource.CAMCORDER),
            CaptureSourcePolicy.candidates(CaptureSource.CAMCORDER, false, null).map { it.source },
        )
        assertEquals(CaptureSource.CAMCORDER, CaptureSourcePolicy.candidates(CaptureSource.CAMCORDER, true, null)[0].source)
    }

    @Test
    fun sourceNamesAndPlatformValues() {
        assertEquals(CaptureSource.UNPROCESSED, CaptureSource.parse("Unprocessed"))
        assertEquals(9, CaptureSource.UNPROCESSED.platformValue)
        assertEquals(6, CaptureSource.VOICE_RECOGNITION.platformValue)
        assertNull(CaptureSource.parse("speaker"))
    }

    private class FakeVolume(var index: Int, val maxIndex: Int = 15, val ignoreSets: Boolean = false) : VolumeControl {
        val history = ArrayList<Int>()
        override fun current() = index
        override fun max() = maxIndex
        override fun set(index: Int) {
            history += index
            if (!ignoreSets) this.index = index
        }
    }

    @Test
    fun volumeIsAppliedConfirmedAndRestored() {
        val volume = FakeVolume(5)
        val transaction = VolumeTransaction(volume)
        assertEquals(5, transaction.apply(11))
        assertEquals(11, volume.index)
        assertEquals(11, transaction.appliedIndex)
        assertEquals(5, transaction.restore())
        assertEquals(5, volume.index)
        assertNull(transaction.restore())
        assertEquals(listOf(11, 5), volume.history)
    }

    @Test
    fun volumeThatDoesNotStickIsRestoredAndReported() {
        val volume = FakeVolume(5, ignoreSets = true)
        val transaction = VolumeTransaction(volume)
        try {
            transaction.apply(11)
            fail("expected a mismatch")
        } catch (e: IllegalStateException) {
            assertTrue(e.message!!.contains("reads back 5"))
        }
        assertNull(transaction.appliedIndex)
        assertEquals(listOf(11, 5), volume.history)
    }

    @Test
    fun volumeOutOfRangeChangesNothing() {
        val volume = FakeVolume(5)
        try {
            VolumeTransaction(volume).apply(16)
            fail("expected a range error")
        } catch (_: IllegalArgumentException) {
        }
        assertTrue(volume.history.isEmpty())
    }

    @Test
    fun captureRefusesWithoutPermission() {
        val denied = object : ContextWrapper(null) {
            override fun checkSelfPermission(permission: String) = PackageManager.PERMISSION_DENIED
        }
        try {
            AudioRecordCapture.open(denied, CaptureRequest(48000, 2))
            fail("expected PERMISSION_DENIED")
        } catch (e: CaptureUnavailableException) {
            assertEquals(CaptureUnavailableException.Reason.PERMISSION_DENIED, e.reason)
        }
    }

    @Test
    fun discontinuityRingIsBoundedAndCountsDrops() {
        val ring = DiscontinuityRing(2)
        assertTrue(ring.record(DiscontinuityKind.SHORT_READ, 10, 0, 240))
        assertTrue(ring.record(DiscontinuityKind.ROUTE_CHANGE, 20, 0, 0))
        assertFalse(ring.record(DiscontinuityKind.READ_ERROR, 30, 0, -3))
        assertEquals(1L, ring.dropped)
        val out = ArrayList<Discontinuity>()
        assertEquals(2, ring.drainTo(out))
        assertEquals(Discontinuity(DiscontinuityKind.SHORT_READ, 10, 0, 240), out[0])
        assertEquals(DiscontinuityKind.ROUTE_CHANGE, out[1].kind)
        assertTrue(ring.record(DiscontinuityKind.READ_ERROR, 30, 0, -3))
        assertEquals(1, ring.drainTo(out))
        assertEquals(3L, ring.recorded - ring.dropped)
    }

    @Test
    fun overrunEstimateIsALowerBound() {
        val estimator = OverrunEstimator(bufferFrames = 1920, slackFrames = 480)
        assertEquals(0L, estimator.update(framePosition = 500, framesRead = 0)) // baseline
        // Platform ahead by up to a buffer: nothing lost.
        assertEquals(0L, estimator.update(2_400, 480))
        assertEquals(0L, estimator.update(10_000, 8_000))
        // 6,000 frames dropped by the platform: excess 6,000 + buffered, bound 6,000 + buffered - 1,920.
        val lost = estimator.update(20_000 + 6_000, 18_000)
        assertEquals(6_000L - 1_920 + 1_500, lost)
        // Already declared: no second report for the same loss.
        assertEquals(0L, estimator.update(30_000 + 6_000, 28_000))
        assertEquals(lost, estimator.declaredFrames)
    }

    /** A first timestamp older than the first read must not raise the estimate. */
    @Test
    fun anOldFirstTimestampDoesNotOverstateTheLoss() {
        val estimator = OverrunEstimator(bufferFrames = 1_000, slackFrames = 480)
        assertEquals(0L, estimator.update(framePosition = 200, framesRead = 480))
        // 10,000 frames lost and 800 still buffered: 680 + 10,000 + 800.
        val lost = estimator.update(11_480, 680)
        assertTrue("$lost", lost in 1..10_000)
    }
}
