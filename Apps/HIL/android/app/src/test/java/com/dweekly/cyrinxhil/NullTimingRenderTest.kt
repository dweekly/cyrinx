package com.dweekly.cyrinxhil

import org.junit.Assert.assertEquals
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

class NullTimingRenderTest {
    private val buffer = ByteBuffer.allocateDirect(480 * 4).order(ByteOrder.nativeOrder())

    /** The order TransmitStream's writer loop calls the sink in. */
    private fun pass(sink: NullTimingRender) {
        sink.consumeRouteChange()
        assertEquals(480, sink.write(buffer, 480))
    }

    @Test
    fun everyPassIsTimedTheFirstIncluded() {
        val sink = NullTimingRender(sampleRate = 48_000, pace = 0.0)
        sink.start()
        repeat(3) { pass(sink) }
        assertEquals(3, sink.passes)
    }

    @Test
    fun aRestartTimesItsOwnFirstPass() {
        val sink = NullTimingRender(sampleRate = 48_000, pace = 0.0)
        repeat(2) {
            sink.start()
            pass(sink)
        }
        assertEquals(2, sink.passes)
    }
}
