package com.dweekly.cyrinx.audio

import java.lang.ref.Reference
import java.nio.ByteBuffer
import java.nio.ByteOrder
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Kotlin classes over the real C code, through the JNI layer built for this computer (build.gradle.kts,
 * hostNative). Most of the layer copies C fields into arrays by position, so each value is compared with what
 * it must be, and not only with its neighbour in Kotlin. SIMULATED: no microphone or speaker.
 */
class NativeLibraryTest {
    /** One link and its two buffers. [step] is 10 ms. */
    private class End(txProfile: Int, seed: Long, val encoding: PcmEncoding, channels: Int = 1) : AutoCloseable {
        val link = LiveLink(LinkConfig(txProfile, 26 - txProfile, channels, seed, secondRxProfile = txProfile))
        val heard = direct(STEP * channels * encoding.bytesPerSample)
        val played = direct(STEP * encoding.bytesPerSample)
        val events = ArrayList<LinkEvent>()

        init {
            link.bindCapture(heard, encoding, STEP)
            link.bindRender(played, encoding, STEP)
        }

        fun sample(i: Int) = if (encoding == PcmEncoding.FLOAT) played.getFloat(i * 4) else played.getShort(i * 2) / 32768f

        fun hear(i: Int, sample: Float) {
            for (c in 0 until link.channels) {
                val at = i * link.channels + c
                if (encoding == PcmEncoding.FLOAT) heard.putFloat(at * 4, sample) else heard.putShort(at * 2, (sample * 32767).toInt().toShort())
            }
        }

        fun work() {
            assertEquals(CyrinxStatus.OK, link.service())
            while (true) events += link.pollEvent() ?: break
        }

        fun event(kind: Int, state: Int, direction: Int = 0) =
            events.firstOrNull { it.kind == kind && it.state == state && it.direction == direction }

        override fun close() = link.close()
    }

    private var steps = 0L

    /** Carries sound between the ends until [done], for at most two minutes of the links' time. */
    private fun run(a: End, b: End, done: () -> Boolean) {
        repeat(12_000) {
            if (done()) return
            for (end in listOf(a, b)) assertEquals(CyrinxStatus.OK, end.link.render(STEP))
            for (i in 0 until STEP) {
                val (fromA, fromB) = a.sample(i) to b.sample(i)
                a.hear(i, fromB)
                b.hear(i, fromA)
            }
            for (end in listOf(a, b)) assertEquals(CyrinxStatus.OK, end.link.push(STEP))
            steps += 1
            a.work()
            b.work()
        }
        throw AssertionError("not done in two minutes of sound: ${a.events} ${b.events}")
    }

    @Test
    fun aMessageCrossesAndEveryFieldSaysWhatHappened() =
        End(14, 5, PcmEncoding.PCM16, channels = 2).use { a ->
            End(12, 6, PcmEncoding.FLOAT).use { b ->
                assertEquals(CyrinxStatus.OK, a.link.start())
                assertEquals(CyrinxStatus.OK, b.link.start())
                val active = { end: End -> end.events.lastOrNull { it.kind == LinkEvent.CONNECTION && it.state == LinkEvent.CONNECTION_ACTIVE } }
                run(a, b) { active(a) != null && active(b) != null }
                // The second connection to the same peer, so that the two numbers differ.
                a.link.disconnect()
                run(a, b) { active(a)?.connection == 2L && active(b)?.connection == 2L }
                val (atA, atB) = active(a)!! to active(b)!!
                assertNotEquals(0L, atA.localWireId)
                assertNotEquals(atA.localWireId, atA.peerWireId)
                assertEquals(atA.localWireId to atA.peerWireId, atB.peerWireId to atB.localWireId)
                assertEquals(setOf(1, 2), setOf(atA.role, atB.role))
                assertEquals(1L to 1L, atA.peer to atB.peer)

                val message = ByteArray(2_000) { (it * 7).toByte() }
                val command = a.link.send(message, connection = atA.connection)
                run(a, b) { b.link.snapshot()["mailbox_count"] == 1L }
                val entry = b.link.mailboxPeek()!!
                assertEquals(Triple(message.size, 2L, 1L), Triple(entry.length, entry.connection, entry.peer))
                assertEquals(atA.localWireId, entry.peerWireId)
                val received = b.events.last { it.outcome == LinkEvent.OUTCOME_RECEIVED }
                assertEquals(Triple(entry.transfer, 2L, 1L), Triple(received.transfer, received.connection, received.peer))
                assertEquals(message.size.toLong() to sha256Hex(message), received.bytes to received.sha256)
                assertEquals(LinkEvent.DIRECTION_INBOUND, received.direction)
                assertNull(b.link.claim(entry.transfer + 1))
                assertArrayEquals(message, b.link.claim(entry.transfer))
                assertNull(b.link.claim(entry.transfer))
                assertNull(b.link.mailboxPeek())

                val ended = { a.event(LinkEvent.TRANSFER, LinkEvent.TRANSFER_TERMINAL, LinkEvent.DIRECTION_OUTBOUND) }
                run(a, b) { ended() != null }
                val sent = ended()!!
                assertEquals(LinkEvent.OUTCOME_RECEIPT_CONFIRMED to command, sent.outcome to sent.command)
                assertEquals(sha256Hex(message) to message.size.toLong(), sent.sha256 to sent.bytes)
                assertTrue(sent.fragmentsTotal > 1)
                assertEquals(sent.fragmentsTotal, sent.fragmentsValid)
                assertEquals((1L shl sent.fragmentsTotal) - 1, sent.fragmentMask)
                for (end in listOf(a, b)) assertEquals((1L..end.events.size).toList(), end.events.map { it.sequence })

                assertEquals(CyrinxStatus.OK, a.link.render(STEP)) // once more than it heard
                val s = a.link.snapshot()
                assertEquals(LiveLink.SNAPSHOT_FIELDS.toSet(), s.keys)
                val expected = mapOf(
                    "lifecycle" to 2L, "connection_state" to 2L, "role" to atA.role.toLong(),
                    "local_wire_id" to atA.localWireId, "peer_wire_id" to atA.peerWireId, "mailbox_count" to 0L,
                    "tick" to steps * 10, "captured_samples" to steps * STEP, "rendered_samples" to (steps + 1) * STEP,
                    "events_dropped" to 0L, "receiver_overflows" to 0L, "render_underruns" to 0L, "transfers_started" to 1L,
                )
                assertEquals(expected, s.filterKeys { it in expected })
                assertEquals(1L, b.link.snapshot()["transfers_started"])
            }
        }

    @Test
    fun whatTheLinkRefusesReachesTheCaller() {
        assertThrows(CyrinxException::class.java) { LiveLink(LinkConfig(99, 12, 1, 5)) }
        End(14, 7, PcmEncoding.FLOAT).use { end ->
            val link = end.link
            assertThrows(CyrinxException::class.java) { link.send(ByteArray(link.config.maxMessageBytes + 1)) }
            assertThrows(CyrinxException::class.java) { link.bindCapture(direct(STEP * 4 - 1), PcmEncoding.FLOAT, STEP) }
            assertThrows(CyrinxException::class.java) { link.bindRender(ByteBuffer.allocate(STEP * 4), PcmEncoding.FLOAT, STEP) }
            assertEquals(CyrinxStatus.INVALID_ARGUMENT, link.push(STEP + 1))
            assertEquals(CyrinxStatus.INVALID_ARGUMENT, link.render(STEP + 1))
            // A full queue is told from a message that can never be sent: only the first is worth trying again.
            var accepted = 0
            val refusal = assertThrows(CyrinxException::class.java) {
                while (accepted < 1_000) {
                    link.send(byteArrayOf(1))
                    accepted += 1
                }
            }
            assertEquals(CyrinxStatus.BUSY, refusal.status)
            assertTrue("$accepted", accepted > 0)
        }
        LiveLink(LinkConfig(14, 12, 1, 8)).use {
            assertEquals(CyrinxStatus.NOT_BOUND, it.push(STEP))
            assertEquals(CyrinxStatus.NOT_BOUND, it.render(STEP))
        }
    }

    @Test
    fun aMessageWithoutAConnectionIsRejectedByNumber() =
        End(14, 9, PcmEncoding.FLOAT).use { end ->
            end.link.start()
            end.work()
            val command = end.link.send(byteArrayOf(1, 2, 3))
            end.work()
            val rejected = end.events.single { it.kind == LinkEvent.COMMAND_REJECTED }
            assertEquals(command, rejected.command)
            assertNotEquals(CyrinxStatus.OK, rejected.status)
        }

    @Test
    fun aFramePassesFromTheTransmitterToTheReceiver() {
        val profile = CyrinxProfiles.get(14)
        assertEquals(14, profile.id)
        assertEquals(48_000, profile.sampleRate)
        assertEquals(profile.blockCount * 256, profile.payloadBytes)
        val buffer = direct(STEP * 2)
        val tx = NativeTxEngine()
        val rx = NativeRxEngine(profile, channels = 1)
        try {
            tx.bind(buffer, PcmEncoding.PCM16, STEP)
            rx.bind(buffer, PcmEncoding.PCM16, STEP)
            val payload = ByteArray(profile.payloadBytes) { (it * 31).toByte() }
            val message = tx.enqueue(profile.id, payload)
            assertEquals(message, tx.prepare())
            assertNull(tx.prepare())
            val sent = ArrayList<TxEvent>()
            var frame: RxEvent.Frame? = null
            val pushed = (profile.frameSamples / STEP).toInt() + 200
            repeat(pushed) {
                assertEquals(CyrinxStatus.OK, tx.render(STEP))
                assertEquals(CyrinxStatus.OK, rx.push(STEP))
                rx.process()
                while (true) sent += tx.pollEvent() ?: break
                frame = frame ?: rx.drain() as RxEvent.Frame?
            }
            val got = frame!!
            assertArrayEquals(payload, got.payload)
            assertTrue(got.blockValidity.all { it })
            assertEquals(profile.blockCount to profile.blockCount, got.blocksTotal to got.blocksOk)
            assertEquals(profile.identityHex, got.profileIdentitySha256.toHex())
            assertEquals(TxEvent.Kind.COMPLETED, sent.last().kind)
            assertEquals(message to profile.frameSamples, sent.last().message to sent.last().frameSamples)
            val s = rx.snapshot()
            assertEquals(pushed.toLong() * STEP to 1L, s.producerPosition to s.framesDelivered)
            assertEquals(pushed.toLong() * STEP, tx.snapshot().samplesRendered)
        } finally {
            tx.destroy()
            rx.destroy()
            Reference.reachabilityFence(buffer) // the C code knows only its address
        }
    }

    private companion object {
        const val STEP = 480

        fun direct(bytes: Int): ByteBuffer = ByteBuffer.allocateDirect(bytes).order(ByteOrder.nativeOrder())
    }
}
