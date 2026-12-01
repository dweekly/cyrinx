package com.dweekly.cyrinx.audio

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class LinkTextTest {
    @Test
    fun escapeSequencesC1AndBidiBecomeVisible() {
        // ESC [ 2 J (clear screen), an OSC title set ended by BEL, the one-character CSI U+009B,
        // a right-to-left override and a literal backslash.
        val hostile = "ok\u001B[2J\u001B]0;pwned\u0007\u009B31m‮txt\\x1b".toByteArray(Charsets.UTF_8)
        val shown = LinkText.terminalSafe(hostile)
        assertEquals("ok\\x1b[2J\\x1b]0;pwned\\x07\\u{009b}31m\\u{202e}txt\\\\x1b", shown)
        shown.codePoints().forEach { cp ->
            assertTrue("control $cp survived", cp >= 0x20 && cp != 0x7F && cp !in 0x80..0x9F)
            assertTrue("bidi $cp survived", cp !in 0x202A..0x202E && cp !in 0x2066..0x2069)
        }
    }

    @Test
    fun ordinaryTextIsUnchanged() {
        assertEquals("hello, café 日本", LinkText.terminalSafe("hello, café 日本".toByteArray(Charsets.UTF_8)))
        assertEquals("�A", LinkText.terminalSafe(byteArrayOf(0xFF.toByte(), 0x41)))
    }
}
