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
    /** Kept running past one turn so this end acknowledges the peer's message before it stops (#205). */
    private val lingerMs: Long = 45_000,
    /** A result name was given but refused (not a plain file name): the run cannot pass. */
    val resultRejected: Boolean = false,
) {
    /** Runs the bench; [send] is the view model's composer path, [end] ends the session. */
    suspend fun run(
        state: StateFlow<ChatUiState>,
        client: LiveChatTransportClient,
        send: suspend (String) -> String?,
        end: suspend () -> Unit,
        write: (name: String, json: String) -> Boolean,
        log: (String) -> Unit,
    ) {
        val started = System.nanoTime()
        fun elapsed() = (System.nanoTime() - started) / 1e9
        var sent = false
        var sentId: String? = null
        var discoveredAt: Double? = null
        var connectedAt: Double? = null
        var peer: String? = null
        var doneAt: Long? = null
        var failure: String? = null
        var lastReport = -10.0
        while (elapsed() < seconds) {
            val health = client.diagnostics()
            if (elapsed() - lastReport >= 5) {
                lastReport = elapsed()
                log("chat live health: result=${resultName ?: "none"} t=${elapsed().toInt()}s ${healthLine(health)}")
            }
            failure = startFailure(health, elapsed(), STARTUP_SECONDS)
            if (failure != null) {
                log("chat live failed: result=${resultName ?: "none"} link did not start: $failure")
                break
            }
            val s = state.value
            client.diagnostics().connectionPeerIdHex?.let { peer = it }
            if (discoveredAt == null && s.peers.isNotEmpty()) discoveredAt = elapsed()
            if (connectedAt == null && s.connection == ChatConnectionState.Connected) connectedAt = elapsed()
            if (!sent && s.connection == ChatConnectionState.Connected && sendText != null) {
                sent = true
                sentId = send(sendText)
            }
            if (doneAt == null && finished(s, sent, sentId)) doneAt = System.nanoTime()
            if (doneAt != null && System.nanoTime() - doneAt >= lingerMs * 1_000_000) break
            delay(100)
        }
        val lastHealth = client.diagnostics()
        end()
        // After the session ended: the transport's terminal records, not a frozen UI row.
        val diagnostics = client.diagnostics()
        val finalState = state.value
        val succeeded = succeeded(finalState, diagnostics, sentId) && failure == null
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
                .put("failure", failure ?: JSONObject.NULL)
                .put("link_start_requested", lastHealth.startRequested)
                .put("link_lifecycle", lastHealth.linkLifecycle)
                .put("link_lifecycle_reason", lastHealth.linkLifecycleReason ?: JSONObject.NULL)
                .put("link_rejections", JSONArray(lastHealth.linkRejections))
                .put("link_counters", JSONObject(lastHealth.linkCounters as Map<*, *>))
        // A run whose requested result could not be written does not pass: the file of that
        // name, if any, is an earlier run's.
        val written = if (resultRejected) false else resultName?.let { write(it, result.toString(1)) } ?: true
        log("chat live done: result=${resultName ?: "none"} pass=${succeeded && written} written=$written")
    }

    private fun finished(s: ChatUiState, sent: Boolean, sentId: String?): Boolean {
        val mine = s.messages.firstOrNull { it.id.toHexString() == sentId }
        // A refused send (no id) is finished, and failed.
        val sendDone = sendText == null || (sent && (sentId == null || (mine != null && terminal(mine.status))))
        return sendDone && s.messages.any { it.direction == ChatMessage.Direction.INCOMING }
    }

    /** Only the message the bench sent counts, by id, from the transport's own record. */
    private fun succeeded(s: ChatUiState, d: LiveChatTransportClient.Diagnostics, sentId: String?): Boolean {
        val sendOk = sendText == null || d.outbound.any { it.messageIdHex == sentId && it.status == "delivered" }
        return sendOk && s.messages.any { it.direction == ChatMessage.Direction.INCOMING }
    }

    /** Live mode could not start: a requested result records the failure. */
    fun fail(reason: String, write: (String, String) -> Boolean, log: (String) -> Unit) {
        val result = JSONObject().put("end", "android").put("pass", false).put("error", reason).put("messages", JSONArray())
        val written = if (resultRejected) false else resultName?.let { write(it, result.toString(1)) } ?: true
        log("chat live done: result=${resultName ?: "none"} pass=false written=$written error=$reason")
    }

    private fun terminal(status: ChatMessageDisplayStatus) =
        status is ChatMessageDisplayStatus.Delivered || status is ChatMessageDisplayStatus.Failed

    private fun row(m: ChatMessage, d: LiveChatTransportClient.Diagnostics): JSONObject {
        val idHex = m.id.toHexString()
        // The transport's final record wins over the UI row, which stops updating at teardown.
        val record = d.outbound.firstOrNull { it.messageIdHex == idHex }
        val (status, reason) = record?.let { it.status to it.failureReason } ?: LiveChatTransportClient.statusName(m.status)
        val out =
            JSONObject()
                .put("direction", if (m.direction == ChatMessage.Direction.OUTGOING) "outgoing" else "incoming")
                .put("message_id", idHex)
                .put("sequence", record?.sequence ?: m.sequence)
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
        const val STARTUP_SECONDS = 15.0

        fun healthLine(d: LiveChatTransportClient.Diagnostics): String {
            val c = d.linkCounters
            return "lifecycle=${d.linkLifecycle} captured=${c["captured_samples"] ?: 0} rendered=${c["rendered_samples"] ?: 0} " +
                "tx=${c["transmissions"] ?: 0} rx_frames=${c["frames_received"] ?: 0} unparsed=${c["frames_unparsed"] ?: 0} " +
                "deferrals=${c["carrier_deferrals"] ?: 0} overflows=${c["receiver_overflows"] ?: 0} " +
                "peers=${d.peersHeard} peer=${d.connectionPeerIdHex ?: "-"}"
        }

        /** A reason the link is not usable once the startup grace has passed; null while healthy.
         * The twin of LiveChatBenchDriver.startFailure. Lifecycle 2 is running. */
        fun startFailure(d: LiveChatTransportClient.Diagnostics, elapsed: Double, grace: Double): String? {
            if (!d.startRequested) return if (elapsed >= grace) "start never requested" else null
            if (d.linkLifecycle == LinkCodes.LIFECYCLE_FAILED || d.linkRejections.isNotEmpty()) {
                return "link failed: lifecycle ${d.linkLifecycle} reason ${d.linkLifecycleReason ?: "-"} rejections ${d.linkRejections}"
            }
            if (elapsed < grace) return null
            val c = d.linkCounters
            if (d.linkLifecycle != 2) return "link not running after ${grace.toInt()} s: lifecycle ${d.linkLifecycle} reason ${d.linkLifecycleReason ?: "-"}"
            if ((c["captured_samples"] ?: 0L) == 0L) return "no capture audio reached the link"
            if ((c["rendered_samples"] ?: 0L) == 0L) return "the link rendered no audio"
            if ((c["transmissions"] ?: 0L) == 0L && elapsed >= grace + 30) return "the link transmitted nothing"
            if (d.peersHeard == 0 && d.connectionPeerIdHex == null && elapsed >= grace + 60) {
                return "no peer heard in ${elapsed.toInt()} s: tx ${c["transmissions"] ?: 0}, frames received " +
                    "${c["frames_received"] ?: 0}, unparsed ${c["frames_unparsed"] ?: 0}"
            }
            return null
        }

        const val SEND_TEXT = "chat.live.sendText"
        const val RESULT = "chat.live.result"
        const val SECONDS = "chat.live.seconds"
        private val SAFE_NAME = Regex("[A-Za-z0-9._-]{1,96}")

        /** From intent extras; null when neither text nor result is given. A result name must be a
         * plain file name (it is written in the app's files directory). */
        fun fromExtras(get: (String) -> String?): LiveChatBench? {
            val text = get(SEND_TEXT)
            val requested = get(RESULT)
            val result = requested?.takeIf { SAFE_NAME.matches(it) && it != "." && it != ".." }
            if (text == null && requested == null) return null
            val seconds = get(SECONDS)?.toIntOrNull()?.coerceIn(10, 3600) ?: 150
            // Unchanged: the envelope encoder enforces the 2,048-byte body limit.
            return LiveChatBench(text, result, seconds, resultRejected = requested != null && result == null)
        }
    }
}
