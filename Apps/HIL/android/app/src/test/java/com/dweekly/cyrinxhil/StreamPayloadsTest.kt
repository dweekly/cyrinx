package com.dweekly.cyrinxhil

import com.dweekly.cyrinx.audio.sha256Hex
import com.dweekly.cyrinx.audio.toHex
import org.junit.Assert.assertEquals
import org.junit.Test

/** The vectors come from scripts/android_stream.py's payload(), so phone and host agree. */
class StreamPayloadsTest {
    @Test
    fun matchesHostGenerator() {
        assertEquals(
            "a6c0088490225df25d2a9e529a5d6a5a64eeb76dca6cc796dcd5f3b7022d1c7bda72896a043e8794",
            StreamPayloads.generate(1, 0, 40).toHex(),
        )
        assertEquals(
            "3a392d7223310a3b4185bb61bc81999004ea0f11b68c64efd5c7adebae07553f",
            sha256Hex(StreamPayloads.generate(7, 3, 1000)),
        )
    }

    @Test
    fun lengthIsExact() {
        assertEquals(0, StreamPayloads.generate(1, 0, 0).size)
        assertEquals(27392, StreamPayloads.generate(1, 0, 27392).size)
    }
}
