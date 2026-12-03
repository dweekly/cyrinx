package com.dweekly.cyrinx.audio

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** The Kotlin side of the JNI array layouts in cyrinx_audio_jni.c. */
class MappingTest {
    private fun frameMeta(blocks: Long = 4, payloadBytes: Long = 1024) = LongArray(19).also {
        it[0] = RxEvent.KIND_FRAME; it[1] = 0; it[2] = 8; it[3] = 1; it[4] = 1; it[5] = blocks; it[6] = 3
        it[7] = 0; it[8] = 2; it[9] = 5; it[10] = 1000; it[11] = 148648; it[12] = 744; it[13] = 148904
        it[16] = payloadBytes; it[17] = 7; it[18] = 1
    }

    @Test
    fun frameEventMapsEveryField() {
        val payload = ByteArray(2048) { (it % 256).toByte() }
        val mask = byteArrayOf(1, 0, 1, 1, 9, 9)
        val identity = ByteArray(32) { it.toByte() }
        val event = RxEvent.fromNative(frameMeta(), doubleArrayOf(0.1, 0.2, Double.POSITIVE_INFINITY), payload, mask, identity)
        event as RxEvent.Frame
        assertEquals(5L, event.sequence)
        assertEquals(2, event.generation)
        assertEquals(8, event.profileId)
        assertEquals(SelectedReceiver.MRC, event.selectedReceiver)
        assertEquals(SelectionReason.MRC_IMPROVED, event.selectionReason)
        assertEquals(4, event.blocksTotal)
        assertEquals(3, event.blocksOk)
        assertEquals(1000L, event.frameStartSample)
        assertEquals(148648L, event.frameEndSample)
        assertEquals(744L, event.windowStartSample)
        assertEquals(148904L, event.windowEndSample)
        assertEquals(7, event.clippingEvidence)
        assertEquals(1, event.nonfiniteEvidence)
        assertEquals(0.2, event.primaryHoldoutPilotRms, 0.0)
        assertTrue(event.mrcHoldoutPilotRms.isInfinite())
        assertEquals("1011", event.maskString)
        assertEquals(1024, event.payload.size)
        assertArrayEquals(identity, event.profileIdentitySha256)
        // Valid blocks 0, 2 and 3, in payload order.
        val valid = event.validBytes()
        assertEquals(768, valid.size)
        assertArrayEquals(payload.copyOfRange(0, 256), valid.copyOfRange(0, 256))
        assertArrayEquals(payload.copyOfRange(512, 1024), valid.copyOfRange(256, 768))
    }

    @Test
    fun frameEventCopiesBuffers() {
        val payload = ByteArray(1024)
        val mask = byteArrayOf(1, 1, 1, 1)
        val event = RxEvent.fromNative(frameMeta(), DoubleArray(3), payload, mask, ByteArray(32)) as RxEvent.Frame
        payload[0] = 42
        mask[0] = 0
        assertEquals(0.toByte(), event.payload[0])
        assertTrue(event.blockValidity[0])
    }

    @Test
    fun gapEventMapsCauses() {
        val meta = LongArray(19).also {
            it[0] = RxEvent.KIND_GAP; it[7] = RxEvent.GAP_OVERFLOW or RxEvent.GAP_DECLARED; it[9] = 3
            it[14] = 100; it[15] = 580
        }
        val gap = RxEvent.fromNative(meta, DoubleArray(3), ByteArray(0), ByteArray(0), ByteArray(32)) as RxEvent.Gap
        assertEquals(100L, gap.startSample)
        assertEquals(580L, gap.endSample)
        assertTrue(gap.overflow)
        assertTrue(gap.declared)
    }

    @Test
    fun malformedEventsAreRejected() {
        val unknown = LongArray(19).also { it[0] = 9 }
        expectFailure { RxEvent.fromNative(unknown, DoubleArray(3), ByteArray(1), ByteArray(1), ByteArray(32)) }
        // A mask buffer shorter than the event's block count is a binding bug, not data.
        expectFailure { RxEvent.fromNative(frameMeta(blocks = 8), DoubleArray(3), ByteArray(2048), ByteArray(4), ByteArray(32)) }
        expectFailure { RxEvent.fromNative(frameMeta(payloadBytes = 4096), DoubleArray(3), ByteArray(2048), ByteArray(4), ByteArray(32)) }
    }

    @Test
    fun receiverAndReasonCodes() {
        assertEquals(SelectedReceiver.PRIMARY, SelectedReceiver.of(0))
        assertEquals(SelectedReceiver.UNKNOWN, SelectedReceiver.of(7))
        assertEquals(SelectionReason.SECOND_UNAVAILABLE, SelectionReason.of(6))
        assertEquals(SelectedReceiver.SECONDARY, SelectedReceiver.of(2))
        assertEquals(SelectionReason.SECONDARY_IMPROVED, SelectionReason.of(7))
        assertEquals(SelectionReason.MRC_ON_SECONDARY_IMPROVED, SelectionReason.of(8))
        assertEquals(SelectionReason.UNKNOWN, SelectionReason.of(-1))
        assertEquals("BUSY", CyrinxStatus.name(-6))
        assertEquals("NOT_BOUND", CyrinxStatus.name(CyrinxNative.BINDING_NOT_BOUND))
    }

    @Test
    fun snapshotLayout() {
        val v = LongArray(CyrinxNative.RX_SNAPSHOT_LONGS) { it.toLong() + 100 }
        v[1] = 1
        v[26] = 120_000_000
        val s = RxSnapshot.fromNative(v)
        assertEquals(100, s.acquisitionState)
        assertTrue(s.reacquiring)
        assertEquals(108L, s.producerPosition)
        assertEquals(109L, s.consumerPosition)
        assertEquals(113L, s.overflowDroppedSamples)
        assertEquals(125L, s.processBlocked)
        assertEquals(0.12, s.detectionThreshold, 1e-12)
        assertEquals(127L, s.suppressedCandidates)
        assertEquals(128L, s.suppressedDuplicates)
        assertEquals(29, CyrinxNative.RX_SNAPSHOT_LONGS)
    }

    @Test
    fun transmitterLayouts() {
        val e = TxEvent.fromNative(longArrayOf(4, 8, 3, 9, 1000, 400, 147648, 147648, 1, 24000, 6144, 4800))
        assertEquals(TxEvent.Kind.COMPLETED, e.kind)
        assertTrue(e.kind.terminal)
        assertFalse(TxEvent.Kind.FIRST_SAMPLE.terminal)
        assertEquals(3L, e.message)
        assertEquals(400L, e.renderedFirst)
        assertEquals(147648L, e.renderedCount)
        assertEquals(24000, e.preSamples)
        val s = TxSnapshot.fromNative(LongArray(19) { it.toLong() })
        assertEquals(2L, s.samplesRendered)
        assertEquals(16, s.maxPayloadBytes)
    }

    @Test
    fun profileLayout() {
        val p = CyrinxProfile.fromNative(8, longArrayOf(48000, 147648, 27392, 107, 1, 2048, 96, 64), ByteArray(32) { 1 })
        assertEquals(48000, p.sampleRate)
        assertEquals(147648L, p.frameSamples)
        assertEquals(27392, p.payloadBytes)
        assertEquals(107, p.blockCount)
        assertEquals("01".repeat(32), p.identityHex)
    }

    @Test
    fun hex() {
        assertEquals("00ff10", byteArrayOf(0, -1, 16).toHex())
        assertEquals("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", sha256Hex(ByteArray(0)))
    }

    private fun expectFailure(block: () -> Unit) {
        try {
            block()
        } catch (_: IllegalArgumentException) {
            return
        }
        fail("expected IllegalArgumentException")
    }
}
