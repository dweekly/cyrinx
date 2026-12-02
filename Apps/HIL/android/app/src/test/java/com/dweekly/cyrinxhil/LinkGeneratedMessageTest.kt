package com.dweekly.cyrinxhil

import org.junit.Assert.assertEquals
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
}
