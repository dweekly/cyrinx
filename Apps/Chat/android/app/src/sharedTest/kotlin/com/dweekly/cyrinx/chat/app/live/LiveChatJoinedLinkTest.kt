package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.audio.LinkConfig
import com.dweekly.cyrinx.audio.LiveLink
import com.dweekly.cyrinx.audio.PcmEncoding
import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatEvent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterIsInstance
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Real C links through the JNI binding, no sound: two live chat transports joined in this process
 * by the same simulated channel as the HIL `link_selftest` (each end hears the other 10 ms late at
 * half amplitude, a 25 ms echo, itself, and a little noise) exchange a chat envelope each way with
 * receipts. Opens no microphone and no speaker. Simulation only, not over-the-air evidence.
 *
 *   adb shell am instrument -w -e class com.dweekly.cyrinx.chat.app.live.LiveChatJoinedLinkTest \
 *       com.dweekly.cyrinx.chat.app.test/androidx.test.runner.AndroidJUnitRunner
 */
class LiveChatJoinedLinkTest {
    private class End(val link: LiveLink) {
        val capture: ByteBuffer = ByteBuffer.allocateDirect(CHUNK * 4).order(ByteOrder.nativeOrder())
        val render: ByteBuffer = ByteBuffer.allocateDirect(CHUNK * 4).order(ByteOrder.nativeOrder())
        @Volatile var attached = true

        init {
            link.bindCapture(capture, PcmEncoding.FLOAT, CHUNK)
            link.bindRender(render, PcmEncoding.FLOAT, CHUNK)
        }
    }

    @Test
    fun envelopesCrossPhoneAndMacLinksBothWaysWithReceipts() = exchange(LiveLinkPort.macConfig(1, 16))

    @Test
    fun envelopesCrossTwoPhoneLinksBothWaysWithReceipts() = exchange(LiveLinkPort.chatConfig(1, 16))

    private fun exchange(peer: LinkConfig) = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val channelLock = Any()
        val a = End(LiveLink(LiveLinkPort.chatConfig(1, 15)))
        val b = End(LiveLink(peer))
        fun port(end: End) = LiveLinkPort(end.link) { synchronized(channelLock) { end.attached = false } }
        val clientA = LiveChatTransportClient(port(a), scope, pumpIntervalMs = null, goodbyeTimeoutMs = 50_000)
        val clientB = LiveChatTransportClient(port(b), scope, pumpIntervalMs = null)
        val receivedByA = scope.async { clientA.events.filterIsInstance<ChatEvent.MessageReceived>().map { it.message.body }.toList() }
        val receivedByB = scope.async { clientB.events.filterIsInstance<ChatEvent.MessageReceived>().map { it.message.body }.toList() }
        clientA.start()
        clientB.start()

        val total = 240 * 48_000
        // Rings of the last 8192 rendered samples; the longest delay heard is 1680.
        val renderedA = FloatArray(RING)
        val renderedB = FloatArray(RING)
        var noise = 7L
        fun next(): Float {
            noise = noise * 6364136223846793005L + 1442695040888963407L
            return (noise shr 40).toFloat() / (1 shl 23).toFloat() * 0.002f
        }
        fun hear(far: FloatArray, own: FloatArray, n: Int): Float {
            var v = next()
            if (n >= 480) v += 0.5f * far[(n - 480) and MASK]
            if (n >= 1680) v += 0.15f * far[(n - 1680) and MASK]
            if (n >= 96) v += 0.4f * own[(n - 96) and MASK]
            return v
        }
        fun step(position: Int) =
            synchronized(channelLock) {
                if (a.attached) a.link.render(CHUNK)
                if (b.attached) b.link.render(CHUNK)
                for (k in 0 until CHUNK) {
                    renderedA[(position + k) and MASK] = if (a.attached) a.render.getFloat(k * 4) else 0f
                    renderedB[(position + k) and MASK] = if (b.attached) b.render.getFloat(k * 4) else 0f
                }
                for (k in 0 until CHUNK) {
                    a.capture.putFloat(k * 4, hear(renderedB, renderedA, position + k))
                    b.capture.putFloat(k * 4, hear(renderedA, renderedB, position + k))
                }
                if (a.attached) a.link.push(CHUNK)
                if (b.attached) b.link.push(CHUNK)
            }

        var position = 0
        var sent = false
        var doneAt = -1
        while (position + CHUNK <= total) {
            step(position)
            position += CHUNK
            clientA.pumpOnce()
            clientB.pumpOnce()
            if (!sent && clientA.connectionState == ChatConnectionState.Connected &&
                clientB.connectionState == ChatConnectionState.Connected
            ) {
                clientA.send("hello from A \u001B[31m")
                clientB.send("hello from B")
                sent = true
            }
            val da = clientA.diagnostics()
            val db = clientB.diagnostics()
            val ended = sent && (da.outbound + db.outbound).all { it.status == "delivered" || it.status == "failed" } &&
                da.inbound.isNotEmpty() && db.inbound.isNotEmpty()
            if (doneAt < 0 && ended) doneAt = position
            // Keep the channel running a while so both receipts finish rendering.
            if (doneAt >= 0 && position >= doneAt + 10 * 48_000) break
        }
        val da = clientA.diagnostics()
        val db = clientB.diagnostics()
        // One end stops. The channel runs on meanwhile, because the goodbye is a sound too: the other end hears
        // it and then ends by itself.
        val stopping = scope.async { clientA.stop() }
        withTimeout(60_000) {
            while (!stopping.isCompleted || clientB.connectionState == ChatConnectionState.Connected) {
                step(position)
                position += CHUNK
                clientB.pumpOnce()
                delay(2) // stop() serves its link in its own time: faster sound would leave it behind
            }
            stopping.await()
            clientB.stop()
        }
        assertEquals(ChatConnectionState.Disconnected("remoteClose"), clientB.connectionState)
        assertEquals(listOf("delivered"), da.outbound.map { it.status })
        assertEquals(listOf("delivered"), db.outbound.map { it.status })
        assertEquals(da.outbound.map { it.envelopeSha256 }, db.inbound.map { it.envelopeSha256 })
        assertEquals(db.outbound.map { it.envelopeSha256 }, da.inbound.map { it.envelopeSha256 })
        assertTrue(da.droppedEnvelopes.isEmpty() && db.droppedEnvelopes.isEmpty())
        assertEquals(listOf("hello from A \u001B[31m"), receivedByB.await())
        assertEquals(listOf("hello from B"), receivedByA.await())
        scope.cancel()
    }

    companion object {
        const val CHUNK = 960
        const val RING = 8192
        const val MASK = RING - 1
    }
}
