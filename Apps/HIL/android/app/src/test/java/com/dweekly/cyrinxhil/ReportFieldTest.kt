package com.dweekly.cyrinxhil

import org.junit.Assert.assertEquals
import org.junit.Test

class ReportFieldTest {
    /** What the other end reads back, in tenths. */
    private fun carried(value: Float): Int = reportField(value).toShort().toInt()

    @Test
    fun aMeasurementThatFitsIsCarriedInTenths() {
        assertEquals(185, carried(18.5f))
        assertEquals(-125, carried(-12.5f))
    }

    /** 4000 Hz used to arrive as -2553.6 Hz. */
    @Test
    fun oneThatDoesNotFitIsHeldAtTheLimit() {
        assertEquals(32767, carried(4000f))
        assertEquals(-32768, carried(-4000f))
        assertEquals(32767, carried(Float.POSITIVE_INFINITY))
        assertEquals(0, carried(Float.NaN))
    }
}
