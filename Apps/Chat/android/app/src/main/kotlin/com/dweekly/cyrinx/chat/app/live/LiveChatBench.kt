package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.app.ChatUiState
import com.dweekly.cyrinx.chat.toHexString
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import org.json.JSONArray
import org.json.JSONObject

/**
 * Bench automation for the live chat (debuggable builds; intent extras `chat.live.sendText`,
 * `chat.live.result`, `chat.live.seconds`): once connected it sends one message through the view
 * model, exactly as the composer does, waits until that message ended and one message arrived (or
 * the time ran out), ends the session, and writes a JSON result: each message's envelope SHA-256
 * and delivery state at this end. Never message text.
 */
class LiveChatBench(
    val sendText: String?,
    val resultName: String?,
    val seconds: Int,
    private val lingerMs: Long = 15_000,
) {
    /** Runs the bench; [send] is the view model's composer path, [end] ends the session. */
    suspend fun run(
        state: StateFlow<ChatUiState>,
        client: LiveChatTransportClient,
        send: (String) -> Unit,
        end: suspend () -> Unit,
        write: (name: String, json: String) -> Boolean,
        log: (String) -> Unit,
    ) {
        val started = System.nanoTime()
        fun elapsed() = (System.nanoTime() - started) / 1e9
        var sent = false
        var discoveredAt: Double? = null
        var connectedAt: Double? = null
        var peer: String? = null
        var doneAt: Long? = null
        while (elapsed() < seconds) {
            val s = state.value
            client.diagnostics().connectionPeerIdHex?.let { peer = it }
            if (discoveredAt == null && s.peers.isNotEmpty()) discoveredAt = elapsed()
            if (connectedAt == null && s.connection == ChatConnectionState.Connected) connectedAt = elapsed()
            if (!sent && s.connection == ChatConnectionState.Connected && sendText != null) {
                sent = true
                send(sendText)
            }
            if (doneAt == null && finished(s, sent)) doneAt = System.nanoTime()
            if (doneAt != null && System.nanoTime() - doneAt >= lingerMs * 1_000_000) break
            delay(100)
        }
        val diagnostics = client.diagnostics()
        val finalState = state.value
        end()
        val succeeded = succeeded(finalState)
        val messages = JSONArray()
        for (m in finalState.messages) messages.put(row(m, diagnostics))
        val result =
            JSONObject()
                .put("end", "android")
                .put("pass", succeeded)
                .put("sent_requested", sendText != null)
                .put("elapsed_s", elapsed())
                .put("discovered_s", discoveredAt ?: JSONObject.NULL)
                .put("connected_s", connectedAt ?: JSONObject.NULL)
                .put("local_wire_id", diagnostics.localWireIdHex ?: JSONObject.NULL)
                .put("connection_peer", peer ?: JSONObject.NULL)
                .put("messages", messages)
                .put("message_gaps", finalState.messageGaps)
                .put("dropped_envelopes", JSONObject(diagnostics.droppedEnvelopes as Map<*, *>))
                .put("inbound_transfers_lost", diagnostics.inboundTransfersLost)
                .put("link_events_lost", diagnostics.linkEventsLost)
        // A run whose requested result could not be written does not pass: the file of that
        // name, if any, is an earlier run's.
        val written = resultName?.let { write(it, result.toString(1)) } ?: true
        log("chat live done: result=${resultName ?: "none"} pass=${succeeded && written} written=$written")
    }

    private fun finished(s: ChatUiState, sent: Boolean): Boolean {
        val outgoing = s.messages.filter { it.direction == ChatMessage.Direction.OUTGOING }
        val sendDone = sendText == null || (sent && outgoing.isNotEmpty() && outgoing.all { terminal(it.status) })
        return sendDone && s.messages.any { it.direction == ChatMessage.Direction.INCOMING }
    }

    private fun succeeded(s: ChatUiState): Boolean {
        val sendOk = sendText == null ||
            s.messages.any { it.direction == ChatMessage.Direction.OUTGOING && it.status == ChatMessageDisplayStatus.Delivered }
        return sendOk && s.messages.any { it.direction == ChatMessage.Direction.INCOMING }
    }

    private fun terminal(status: ChatMessageDisplayStatus) =
        status is ChatMessageDisplayStatus.Delivered || status is ChatMessageDisplayStatus.Failed

    private fun row(m: ChatMessage, d: LiveChatTransportClient.Diagnostics): JSONObject {
        val idHex = m.id.toHexString()
        val (status, reason) = LiveChatTransportClient.statusName(m.status)
        val out =
            JSONObject()
                .put("direction", if (m.direction == ChatMessage.Direction.OUTGOING) "outgoing" else "incoming")
                .put("message_id", idHex)
                .put("sequence", m.sequence)
                .put("status", status)
                .put("failure_reason", reason ?: JSONObject.NULL)
        d.outbound.firstOrNull { it.messageIdHex == idHex }?.let {
            out.put("envelope_sha256", it.envelopeSha256).put("envelope_bytes", it.envelopeBytes)
                .put("link_outcome", it.linkOutcome ?: JSONObject.NULL).put("link_transfer", it.linkTransfer)
        }
        d.inbound.firstOrNull { it.messageIdHex == idHex }?.let {
            out.put("envelope_sha256", it.envelopeSha256).put("envelope_bytes", it.envelopeBytes)
                .put("sender_id", it.senderIdHex).put("link_transfer", it.linkTransfer)
        }
        return out
    }

    companion object {
        const val SEND_TEXT = "chat.live.sendText"
        const val RESULT = "chat.live.result"
        const val SECONDS = "chat.live.seconds"
        private val SAFE_NAME = Regex("[A-Za-z0-9._-]{1,96}")

        /** From intent extras; null when neither text nor result is given. A result name must be a
         * plain file name (it is written in the app's files directory). */
        fun fromExtras(get: (String) -> String?): LiveChatBench? {
            val text = get(SEND_TEXT)
            val result = get(RESULT)?.takeIf { SAFE_NAME.matches(it) && it != "." && it != ".." }
            if (text == null && result == null) return null
            val seconds = get(SECONDS)?.toIntOrNull()?.coerceIn(10, 3600) ?: 150
            return LiveChatBench(text?.take(2048), result, seconds)
        }
    }
}
