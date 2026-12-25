package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatContact
import com.dweekly.cyrinx.chat.ChatContent
import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.ChatPictureExchange.Row.State as Picture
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
 *
 * With `chat.live.sendCard` and `chat.live.sendPicture` (the name of a picture in the app's files
 * directory) it then sends a made-up contact card and that picture at `chat.live.pictureSize` (`small`,
 * `medium` or `large`), each once the one before has ended and at least `chat.live.pause` milliseconds
 * (0, at most 60,000) have passed; the pauses count towards `chat.live.seconds`. `chat.live.expect` says
 * how many things have to arrive here. The result's `timeline` has the times of each, by this phone's own
 * clock, and the size of a picture; its `signals` say when the link's counts of sounds changed, to about
 * 0.02 s. `transmissions` counts a sound when it is handed over to be played, and `control_received` counts
 * this phone's own sounds too, which `self_frames_gated` counts alone.
 */
class LiveChatBench(
    val sendText: String?,
    val resultName: String?,
    val seconds: Int,
    /** Kept running so this end acknowledges the peer's message before it stops (#205), and answers when
     * the sender of a picture asks again, which it does after 60 s. */
    private val lingerMs: Long = 90_000,
    /** A result name was given but refused (not a plain file name): the run cannot pass. */
    val resultRejected: Boolean = false,
    private val sendCard: Boolean = false,
    private val sendPicture: String? = null,
    /** Messages and pictures to wait for. */
    private val expect: Int = 1,
    /** Between the end of one step and the next. */
    private val pauseMs: Int = 0,
    /** The name of a [com.dweekly.cyrinx.chat.app.ChatPictureImages.Size], in small letters. Another name
     * refuses the picture. */
    val pictureSize: String = "small",
) {
    /** The view model's ways to send. Each returns the id of the row it made, or null when refused. */
    interface Sender {
        suspend fun text(body: String): String?

        suspend fun card(contact: ChatContact): String?

        /** [file] is in the app's files directory. */
        suspend fun picture(file: String): String?
    }

    /** What happened to one message or picture, in seconds since the bench began. */
    private class Item(val what: String, val outgoing: Boolean, val asked: Double?) {
        var seen: Double? = null
        var ended: Double? = null
        var state = "refused"
        var bytes: Int? = null

        fun json(): JSONObject =
            JSONObject().put("what", what).put("direction", if (outgoing) "outgoing" else "incoming")
                .put("asked_s", asked ?: JSONObject.NULL).put("seen_s", seen ?: JSONObject.NULL)
                .put("ended_s", ended ?: JSONObject.NULL).put("state", state)
                .put("bytes", bytes ?: JSONObject.NULL)
    }

    /** Fills in the times that [s] shows for the first time. */
    private fun observe(s: ChatUiState, items: MutableMap<String, Item>, now: Double) {
        fun note(id: String, what: String, direction: ChatMessage.Direction, state: String, ended: Boolean) {
            val item = items.getOrPut(id) { Item(what, direction == ChatMessage.Direction.OUTGOING, null) }
            if (item.seen == null) item.seen = now
            if (item.ended == null) item.state = state
            if (ended && item.ended == null) item.ended = now
        }
        for (m in s.messages) {
            val what = if (m.content is ChatContent.Contact) "card" else "text"
            note(m.id.toHexString(), what, m.direction, LiveChatTransportClient.statusName(m.status).first, terminal(m.status))
        }
        for (p in s.pictureRows) {
            val state = p.state
            val ended =
                when (state) {
                    is Picture.Sending -> state.state.isFinal
                    Picture.Receiving, Picture.Checking -> false
                    Picture.Received, Picture.Refused, Picture.Abandoned -> true
                }
            val name = if (state is Picture.Sending) state.state.name.lowercase() else state.toString().lowercase()
            note(p.id, "picture", p.direction, name, ended)
            items[p.id]?.bytes = p.totalLength
        }
    }

    private fun arrived(items: Map<String, Item>) =
        items.values.count { !it.outgoing && it.ended != null && (it.state == "delivered" || it.state == "received") }

    /** Runs the bench; [send] is the view model's composer path, [end] ends the session. */
    suspend fun run(
        state: StateFlow<ChatUiState>,
        client: LiveChatTransportClient,
        send: Sender,
        end: suspend () -> Unit,
        write: (name: String, json: String) -> Boolean,
        log: (String) -> Unit,
    ) {
        val startedUnixMs = System.currentTimeMillis()
        val started = System.nanoTime()
        fun elapsed() = (System.nanoTime() - started) / 1e9
        val steps =
            listOfNotNull(
                sendText?.let { "text" to suspend { send.text(it) } },
                if (sendCard) "card" to suspend { send.card(CARD) } else null,
                sendPicture?.let { "picture" to suspend { if (plainName(it)) send.picture(it) else null } },
            )
        val items = LinkedHashMap<String, Item>()
        val sentIds = ArrayList<String?>()
        val signals = JSONArray()
        var lastSignals: List<Long>? = null
        fun noteSignals(counters: Map<String, Long>) {
            val counts = SIGNALS.map { counters[it] ?: return } + // no counters: the link is gone
                MORE_SIGNALS.map { counters[it] ?: 0L }
            if (counts == lastSignals || signals.length() >= MAX_SIGNALS) return
            lastSignals = counts
            signals.put(JSONArray(listOf<Any>(elapsed()) + counts))
        }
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
            noteSignals(health.linkCounters)
            failure = startFailure(health, elapsed(), STARTUP_SECONDS)
            if (failure != null) {
                log("chat live failed: result=${resultName ?: "none"} link did not start: $failure")
                break
            }
            val s = state.value
            client.diagnostics().connectionPeerIdHex?.let { peer = it }
            if (discoveredAt == null && s.peers.isNotEmpty()) discoveredAt = elapsed()
            if (connectedAt == null && s.connection == ChatConnectionState.Connected) connectedAt = elapsed()
            observe(s, items, elapsed())
            // A refused step (no id) has ended, and failed.
            val lastEnd = if (sentIds.isEmpty()) null else items[sentIds.last() ?: refusedKey(sentIds.size)]?.ended
            val lastEnded = sentIds.isEmpty() || lastEnd != null
            val paused = lastEnded && (lastEnd == null || elapsed() - lastEnd >= pauseMs / 1e3)
            if (paused && sentIds.size < steps.size && s.connection == ChatConnectionState.Connected) {
                val (what, step) = steps[sentIds.size]
                val asked = elapsed()
                val id = step()
                sentIds += id
                items[id ?: refusedKey(sentIds.size)] =
                    Item(what, outgoing = true, asked).also { if (id == null) it.ended = asked }
            } else if (doneAt == null && lastEnded && sentIds.size == steps.size && arrived(items) >= expect) {
                doneAt = System.nanoTime()
            }
            if (doneAt != null && System.nanoTime() - doneAt >= lingerMs * 1_000_000) break
            delay(LOOP_MS)
        }
        val lastHealth = client.diagnostics()
        noteSignals(lastHealth.linkCounters)
        val microphone = client.microphone()
        observe(state.value, items, elapsed()) // before ending, which changes the state of what is unfinished
        end()
        // After the session ended: the transport's terminal records, not a frozen UI row.
        val diagnostics = client.diagnostics()
        val finalState = state.value
        val succeeded = failure == null && sentIds.size == steps.size && arrived(items) >= expect &&
            sentIds.all { id -> items[id]?.state == "confirmed" || diagnostics.outbound.any { it.messageIdHex == id && it.status == "delivered" } }
        val messages = JSONArray()
        for (m in finalState.messages) messages.put(row(m, diagnostics))
        val result =
            JSONObject()
                .put("end", "android")
                .put("pass", succeeded)
                .put("sent_requested", steps.isNotEmpty())
                .put("started_unix_ms", startedUnixMs)
                .put("elapsed_s", elapsed())
                .put("discovered_s", discoveredAt ?: JSONObject.NULL)
                .put("connected_s", connectedAt ?: JSONObject.NULL)
                .put("local_wire_id", diagnostics.localWireIdHex ?: JSONObject.NULL)
                .put("connection_peer", peer ?: JSONObject.NULL)
                .put("messages", messages)
                .put("timeline", JSONArray(items.map { (id, item) -> item.json().put("id", id) }))
                .put("signals", JSONObject().put("columns", JSONArray(listOf("t_s") + SIGNALS + MORE_SIGNALS)).put("rows", signals))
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
                .put("microphone", JSONObject(microphone as Map<*, *>))
        // A run whose requested result could not be written does not pass: the file of that
        // name, if any, is an earlier run's.
        val written = if (resultRejected) false else resultName?.let { write(it, result.toString(1)) } ?: true
        log("chat live done: result=${resultName ?: "none"} pass=${succeeded && written} written=$written")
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

        /** Short beside the moment (150 ms) for which a device keeps its turn after a receipt, so that a step
         * without a pause goes out in that turn, as the app's own answers do. */
        private const val LOOP_MS = 20L

        private fun refusedKey(step: Int) = "refused $step"

        /** The link's counts of sounds ([LinkPort.counters]). */
        private val SIGNALS =
            listOf("transmissions", "control_received", "self_frames_gated", "frames_received", "carrier_deferrals")

        /** Not there in every build or without real audio, then 0: samples dropped, and the least and greatest
         * clarity of the other device's last control sounds, in hundredths of a dB. */
        private val MORE_SIGNALS = listOf(LinkCodes.LOST_FRAMES, "heard_least_cdb", "heard_most_cdb")
        private const val MAX_SIGNALS = 5_000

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
        const val SEND_CARD = "chat.live.sendCard"
        const val SEND_PICTURE = "chat.live.sendPicture"
        const val EXPECT = "chat.live.expect"
        const val PAUSE = "chat.live.pause"
        const val PICTURE_SIZE = "chat.live.pictureSize"

        /** Made up: whoever is in earshot can receive it. */
        private val CARD =
            ChatContact("Test Card", listOf("+1 555 0100"), listOf("test@example.com"), "Example Company", listOf("https://example.com"))
        private val SAFE_NAME = Regex("[A-Za-z0-9._-]{1,96}")

        private fun plainName(name: String) = SAFE_NAME.matches(name) && name != "." && name != ".."

        /** From intent extras; null when neither text nor result is given. A result name must be a
         * plain file name (it is written in the app's files directory). */
        fun fromExtras(get: (String) -> String?): LiveChatBench? {
            val text = get(SEND_TEXT)
            val requested = get(RESULT)
            val result = requested?.takeIf(::plainName)
            if (text == null && requested == null) return null
            val seconds = get(SECONDS)?.toIntOrNull()?.coerceIn(10, 3600) ?: 150
            // Unchanged: the envelope encoder enforces the 2,048-byte body limit.
            return LiveChatBench(
                text, result, seconds, resultRejected = requested != null && result == null,
                sendCard = get(SEND_CARD) == "1", sendPicture = get(SEND_PICTURE),
                expect = get(EXPECT)?.toIntOrNull()?.coerceIn(0, 100) ?: 1,
                pauseMs = get(PAUSE)?.toIntOrNull()?.coerceIn(0, 60_000) ?: 0,
                pictureSize = get(PICTURE_SIZE) ?: "small",
            )
        }
    }
}
