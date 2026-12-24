package com.dweekly.cyrinxhil

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

/** Each tone codec reads back its own waveform with silence around it. */
class ToneCodecRoundTripTest {
    private val config = SessionConfig(
        role = Role.MASTER,
        bandStartHz = 1_200,
        bandEndHz = 2_400,
        txGainCap = 0.2f,
        dcssSymbolSamples = 240,
    )

    private fun payload(count: Int) = ByteArray(count) { (it * 37 + 11).toByte() }

    /** The start of the message must not have to fall on a convenient sample. */
    private fun check(encode: (ByteArray) -> FloatArray, decode: (FloatArray) -> List<ByteArray>) {
        for (count in listOf(0, 1, 5)) {
            for (lead in 300..1_300 step 250) {
                val decoded = decode(FloatArray(lead) + encode(payload(count)) + FloatArray(2_000))
                assertEquals("messages found for $count bytes after $lead silent samples", 1, decoded.size)
                assertArrayEquals(payload(count), decoded[0])
            }
        }
    }

    /** The decoder used to read every byte one place late, so only an empty message passed. */
    @Test
    fun basic() = check(BasicToneCodec(config)::encode) { BasicToneCodec(config).ingest(it) }

    @Test
    fun basicInPieces() {
        for (lead in listOf(700, 9_000)) {
            val codec = BasicToneCodec(config)
            val samples = FloatArray(lead) + codec.encode(payload(5)) + FloatArray(2_000)
            val decoded = samples.toList().chunked(2_048).flatMap { codec.ingest(it.toFloatArray()) }
            assertEquals("messages found after $lead silent samples", 1, decoded.size)
            assertArrayEquals(payload(5), decoded[0])
        }
    }

    /** The two codecs start alike, so only the marker byte tells them apart. */
    @Test
    fun basicIgnoresReverseBurst() {
        val samples = ReverseBurstCodec(config).encode(payload(5)) + FloatArray(2_000) +
            BasicToneCodec(config).encode(payload(5)) + FloatArray(700)
        val decoded = BasicToneCodec(config).ingest(samples)
        assertEquals(1, decoded.size)
        assertArrayEquals(payload(5), decoded[0])
    }

    @Test
    fun nibble() = check(NibbleToneCodec(config)::encode) { NibbleToneCodec(config).ingest(it) }

    /** The decoder used to miss clean recordings, depending on where the message began. */
    @Test
    fun dtmf() = check(DTMFCodec(config)::encode) { DTMFCodec(config).ingest(it) }

    @Test
    fun ook() = check(OOKToneCodec(config)::encode) { OOKToneCodec(config).ingest(it) }

    @Test
    fun morse() = check(MorseToneCodec(config)::encode) { MorseToneCodec(config).ingest(it) }

    @Test
    fun reverseBurst() = check(ReverseBurstCodec(config)::encode) { ReverseBurstCodec(config).ingest(it) }
}
