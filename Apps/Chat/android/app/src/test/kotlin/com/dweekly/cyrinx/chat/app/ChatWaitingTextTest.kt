package com.dweekly.cyrinx.chat.app

import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatContent
import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.ChatPeer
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
        assertTrue("ended" in live("stopped").copy(gettingReady = true).waitingText)
    }

    @Test
    fun anEndedSessionOffersNoDevices() {
        val peer = ChatPeer(ByteArray(16) { 1 }, 0)
        assertEquals(emptyList<ChatPeer>(), live("userInitiated").copy(peers = listOf(peer)).offeredPeers)
        assertEquals(listOf(peer), live("timeout").copy(peers = listOf(peer)).offeredPeers)
    }

    @Test
    fun aLostConnectionKeepsListening() {
        for (reason in listOf(null, "timeout", "remoteClose", "peerExpired")) {
            assertFalse("$reason", live(reason).liveEnded)
            assertTrue("Listening" in live(reason).waitingText)
            assertEquals("Getting ready…", live(reason).copy(gettingReady = true).waitingText)
        }
    }

    @Test
    fun whatWasSaidStaysOnTheScreen() {
        val message =
            ChatMessage(
                ByteArray(16) { 1 }, 1, ChatMessage.Direction.INCOMING, ChatContent.Text("hi"), "b1a2c3d4", 0,
                ChatMessageDisplayStatus.Delivered,
            )
        for (reason in listOf("remoteClose", "timeout", "userInitiated", "stopped")) {
            assertFalse(reason, live(reason).showsConversation)
            assertTrue(reason, live(reason).copy(messages = listOf(message)).showsConversation)
        }
        val demonstration = live("stopped").copy(liveTransport = false, messages = listOf(message))
        assertFalse(demonstration.showsConversation)
        assertEquals("The other device ended the chat.", ChatBanner.mapReason("remoteClose"))
    }

    @Test
    fun anEndingThatThePersonChoseIsNoWarning() {
        assertTrue(live("userInitiated").endedByPerson)
        assertFalse(live("userInitiated").copy(clientFailedReason = "audio").endedByPerson)
        assertFalse(live("remoteClose").endedByPerson)
    }

    @Test
    fun leavingFirstEndsAChatThatIsStillOnTheScreen() {
        val running = ChatUiState(liveTransport = true, connection = ChatConnectionState.Connected)
        assertTrue(running.leavingEndsChat)
        assertTrue(live("remoteClose").copy(messages = listOf(message)).leavingEndsChat)
        assertFalse(live("remoteClose").leavingEndsChat) // nothing to lose
        assertFalse(live("userInitiated").copy(messages = listOf(message)).leavingEndsChat)
        val failed = live("remoteClose").copy(messages = listOf(message), clientFailedReason = "audio")
        assertFalse(failed.leavingEndsChat)
        assertFalse(running.copy(liveTransport = false, connection = ChatConnectionState.Disconnected("stopped")).leavingEndsChat)
    }

    @Test
    fun theDemonstrationKeepsItsText() {
        val ended = live("stopped").copy(liveTransport = false)
        assertFalse(ended.liveEnded)
        assertEquals("Searching for nearby peers…", ended.waitingText)
    }
}
