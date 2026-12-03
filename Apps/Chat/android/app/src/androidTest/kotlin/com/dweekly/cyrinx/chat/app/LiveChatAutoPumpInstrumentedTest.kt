package com.dweekly.cyrinx.chat.app

import androidx.test.ext.junit.runners.AndroidJUnit4
import com.dweekly.cyrinx.audio.LiveLink
import com.dweekly.cyrinx.audio.PcmEncoding
import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.app.live.LiveChatTransportClient
import com.dweekly.cyrinx.chat.app.live.LiveLinkPort
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

/**
 * The production pumping on the phone, no sound: two real links through JNI, each adapter
 * pumping itself every 10 ms on Dispatchers.Default (as the app does), while a separate thread
 * plays the part of the audio threads and joins the two ends through a simulated channel. Both
 * ends must report the link started and running, audio counted, a local identity and a
 * connection. Simulation only.
 */
@RunWith(AndroidJUnit4::class)
class LiveChatAutoPumpInstrumentedTest {
    @Test
    fun selfPumpingAdaptersStartDiscoverAndConnect() = runBlocking {
        val chunk = 960
        val ring = 8192
        val mask = ring - 1
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val lock = Any()
        val links = listOf(LiveLink(LiveLinkPort.chatConfig(14, 12, 1, 21)), LiveLink(LiveLinkPort.chatConfig(12, 14, 1, 22)))
        val attached = booleanArrayOf(true, true)
        val buffers = links.map { link ->
            val cap = ByteBuffer.allocateDirect(chunk * 4).order(ByteOrder.nativeOrder())
            val ren = ByteBuffer.allocateDirect(chunk * 4).order(ByteOrder.nativeOrder())
            link.bindCapture(cap, PcmEncoding.FLOAT, chunk)
            link.bindRender(ren, PcmEncoding.FLOAT, chunk)
            cap to ren
        }
        val clients = links.mapIndexed { i, link ->
            LiveChatTransportClient(LiveLinkPort(link) { synchronized(lock) { attached[i] = false } }, scope)
        }
        clients.forEach { it.start() }
        val running = AtomicBoolean(true)
        val rendered = Array(2) { FloatArray(ring) }
        val channel = Thread {
            var position = 0
            while (running.get()) {
                synchronized(lock) {
                    for (i in 0..1) if (attached[i]) links[i].render(chunk)
                    for (k in 0 until chunk) for (i in 0..1) {
                        rendered[i][(position + k) and mask] = if (attached[i]) buffers[i].second.getFloat(k * 4) else 0f
                    }
                    for (k in 0 until chunk) for (i in 0..1) {
                        val n = position + k
                        val far = rendered[1 - i]
                        val v = (if (n >= 480) 0.5f * far[(n - 480) and mask] else 0f) +
                            (if (n >= 96) 0.4f * rendered[i][(n - 96) and mask] else 0f)
                        buffers[i].first.putFloat(k * 4, v)
                    }
                    for (i in 0..1) if (attached[i]) links[i].push(chunk)
                }
                position += chunk
                Thread.sleep(2)
            }
        }
        channel.start()
        val deadline = System.nanoTime() + 90_000_000_000L
        while (System.nanoTime() < deadline && clients.any { it.connectionState != ChatConnectionState.Connected }) {
            Thread.sleep(100)
        }
        val health = clients.map { it.diagnostics() }
        clients.forEach { it.stop() }
        running.set(false)
        channel.join(5_000)
        scope.cancel()
        for (h in health) {
            assertTrue(h.startRequested)
            assertEquals(2, h.linkLifecycle)
            assertTrue((h.linkCounters["captured_samples"] ?: 0L) > 0L)
            assertTrue(h.localWireIdHex != null)
            assertTrue(h.connectionPeerIdHex != null)
        }
    }
}
