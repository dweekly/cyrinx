package com.dweekly.cyrinxhil

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.security.MessageDigest

/** The phone's `send_size` message must match what scratch/garage/link_smoke.py computes. */
class LinkGeneratedMessageTest {
    @Test
    fun matchesTheBenchScript() {
        val message = LinkCommands.generatedMessage(20000)
        assertEquals(listOf(214, 89, 204, 230, 90, 243, 154, 246), message.take(8).map { it.toInt() and 0xFF })
        val digest = MessageDigest.getInstance("SHA-256").digest(message).joinToString("") { "%02x".format(it) }
        assertEquals("b11067aa05f42561ad02f66a3376d67297a8f1e21255ac5c0a2cbc11d23081b7", digest)
    }

    @Test
    fun aMessageHasOneByteToTheLimit() {
        val limit = LinkCommands.MAX_GENERATED
        assertNull(LinkCommands.requestedMessage(null, 0))
        assertEquals("hi", String(LinkCommands.requestedMessage("hi", 0)!!))
        assertEquals(limit, LinkCommands.requestedMessage("x".repeat(limit), 0)!!.size)
        assertEquals(300, LinkCommands.requestedMessage("hi", 300)!!.size)
        val refused = listOf("" to 0, "x".repeat(limit + 1) to 0, "\u00e9".repeat(limit / 2 + 1) to 0, null to limit + 1, null to -1)
        for ((text, size) in refused) {
            assertThrows(IllegalArgumentException::class.java) { LinkCommands.requestedMessage(text, size) }
        }
    }

    @Test
    fun selfTestSeedsDifferAndAreNeverZero() {
        for (seed in listOf(7L, 1L, -1L, Long.MAX_VALUE, Long.MIN_VALUE)) {
            val (a, b) = LinkCommands.selfTestSeeds(seed)
            assertTrue("seed $seed", a != 0L && b != 0L && a != b)
        }
    }
}
