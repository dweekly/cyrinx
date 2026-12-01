package com.dweekly.cyrinx.chat.app.live

import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The bench's start check: a link that never starts, or never moves audio, fails fast with why. */
class LiveChatStartHealthTest {
    private fun d(
        started: Boolean = true,
        lifecycle: Int = 2,
        counters: Map<String, Long> = mapOf("captured_samples" to 48_000L, "rendered_samples" to 48_000L, "transmissions" to 1L),
        rejections: List<String> = emptyList(),
        peers: Int = 0,
    ) = LiveChatTransportClient.Diagnostics(
        emptyList(), emptyList(), null, null, emptyMap(), 0, 0, started, lifecycle, null, rejections, counters, peers,
    )

    @Test
    fun reasons() {
        assertNull(LiveChatBench.startFailure(d(started = false), 5.0, 15.0))
        assertEquals("start never requested", LiveChatBench.startFailure(d(started = false), 16.0, 15.0))
        assertTrue(LiveChatBench.startFailure(d(lifecycle = 1), 16.0, 15.0)!!.startsWith("link not running"))
        assertEquals("no capture audio reached the link", LiveChatBench.startFailure(d(counters = emptyMap()), 16.0, 15.0))
        assertNull(LiveChatBench.startFailure(d(), 16.0, 15.0))
        assertTrue(LiveChatBench.startFailure(d(rejections = listOf("x")), 1.0, 15.0)!!.startsWith("link failed"))
        assertTrue(LiveChatBench.startFailure(d(), 80.0, 15.0)!!.startsWith("no peer heard"))
        assertNull(LiveChatBench.startFailure(d(peers = 1), 80.0, 15.0))
    }

    /** The adapter reports what the health check reads: start requested, lifecycle, rejections. */
    @Test
    fun adapterReportsStartAndLifecycle() = runTest {
        val port = ScriptedLinkPort()
        val client = makeClient(port, backgroundScope)
        assertEquals(false, client.diagnostics().startRequested)
        client.start()
        port.events += Script.event(LinkCodes.EVENT_LIFECYCLE, state = 2)
        port.events += Script.event(LinkCodes.EVENT_COMMAND_REJECTED, command = 1, reason = 17)
        client.pumpOnce()
        val health = client.diagnostics()
        assertEquals(true, health.startRequested)
        assertEquals(2, health.linkLifecycle)
        assertEquals(1, health.linkRejections.size)
        assertTrue(LiveChatBench.startFailure(health, 1.0, 15.0)!!.startsWith("link failed"))
        client.stop()
    }
}
