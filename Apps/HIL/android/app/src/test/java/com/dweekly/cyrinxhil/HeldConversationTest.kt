package com.dweekly.cyrinxhil

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class HeldConversationTest {
    @Test
    fun textsAlternateAndEachWaitsTheThinkingTime() {
        val a = HeldConversation(3, first = true, thinkMs = 3000)
        val b = HeldConversation(3, first = false, thinkMs = 3000)
        b.opened(0)
        assertEquals("only the first end opens", 0, b.due(10_000))
        a.opened(1000)
        a.opened(3500) // reported again: the wait does not start over
        assertEquals(0, a.due(3999))
        assertEquals(1, a.due(4000))
        assertEquals("sent once", 0, a.due(9000))
        b.received(HeldConversation.text(1), 5000)
        assertEquals(0, b.due(7999))
        assertEquals(2, b.due(8000))
        a.received(HeldConversation.text(2), 9000)
        assertFalse(a.done)
        assertEquals(3, a.due(12_000))
        b.received(HeldConversation.text(3), 13_000)
        assertTrue(a.done && b.done)
        assertEquals("nothing after the last", 0, b.due(99_000))
    }

    @Test
    fun otherTextsAndRepeatsAreLeftAlone() {
        val b = HeldConversation(9, first = false, thinkMs = 0)
        b.received("hello", 0)
        b.received(HeldConversation.text(2), 0) // number 1 never came
        assertEquals(0, b.due(0))
        b.received(HeldConversation.text(1), 0)
        b.received(HeldConversation.text(1), 0)
        assertEquals(2, b.due(0))
        b.received(HeldConversation.text(1), 0)
        assertEquals(0, b.due(0))
    }

    @Test
    fun withoutAConversationNothingIsDue() {
        val none = HeldConversation(0, first = true, thinkMs = 0)
        none.opened(0)
        assertEquals(0, none.due(1))
        assertTrue(none.done)
    }

    @Test
    fun aTextIsFortyBytesAndLimitsAreChecked() {
        assertEquals(40, HeldConversation.text(7).toByteArray().size)
        assertThrows(IllegalArgumentException::class.java) { HeldConversation(100, true, 0) }
        assertThrows(IllegalArgumentException::class.java) { HeldConversation(1, true, -1) }
    }
}
