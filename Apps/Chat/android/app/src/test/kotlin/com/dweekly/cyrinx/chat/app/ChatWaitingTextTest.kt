package com.dweekly.cyrinx.chat.app

import com.dweekly.cyrinx.chat.ChatConnectionState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatWaitingTextTest {
    private fun live(reason: String?) =
        ChatUiState(liveTransport = true, connection = ChatConnectionState.Disconnected(reason))

    @Test
    fun aSessionThatEndedSaysSo() {
        for (reason in listOf("userInitiated", "stopped", "microphoneDenied", "audioUnavailable")) {
            assertTrue(reason, live(reason).liveEnded)
        }
        assertTrue(live(null).copy(clientFailedReason = "transportFault").liveEnded)
        assertTrue("ended" in live("stopped").waitingText)
    }

    @Test
    fun aLostConnectionKeepsListening() {
        for (reason in listOf(null, "timeout", "remoteClose", "peerExpired")) {
            assertFalse("$reason", live(reason).liveEnded)
            assertTrue("Listening" in live(reason).waitingText)
        }
    }

    @Test
    fun theDemonstrationKeepsItsText() {
        val ended = live("stopped").copy(liveTransport = false)
        assertFalse(ended.liveEnded)
        assertEquals("Searching for nearby peers…", ended.waitingText)
    }
}
