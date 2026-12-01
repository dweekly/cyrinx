package com.dweekly.cyrinxhil

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import com.dweekly.cyrinx.audio.AudioRecordCapture
import com.dweekly.cyrinx.audio.AudioTrackRender
import com.dweekly.cyrinx.audio.CaptureRequest
import com.dweekly.cyrinx.audio.CaptureSource
import com.dweekly.cyrinx.audio.CaptureUnavailableException
import com.dweekly.cyrinx.audio.LinkConfig
import com.dweekly.cyrinx.audio.LinkEvent
import com.dweekly.cyrinx.audio.LinkText
import com.dweekly.cyrinx.audio.LiveLink
import com.dweekly.cyrinx.audio.LiveLinkAudio
import com.dweekly.cyrinx.audio.PcmEncoding
import com.dweekly.cyrinx.audio.RenderRequest
import com.dweekly.cyrinx.audio.sha256Hex
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.Writer
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import java.util.Locale
import java.util.concurrent.Executors

/**
 * HIL automation for the live link (cyrinx_link.h through cyrinx-audio): discovery, roles, a
 * connection and messages with receipts, decoded and encoded on the phone. Debuggable builds only.
 *
 *   link           run a link on the microphone and speaker for `seconds`, optionally send
 *                  `send_text` once connected, and record every event
 *   link_selftest  two links in this process joined by a simulated channel; no audio
 *
 * Every event goes to logcat as one "link event:" line (peer text escaped) and to
 * files/<out_name>.events.jsonl; received messages to files/<out_name>.received-<transfer>.bin;
 * a summary to files/<out_name>.summary.json. File names are confined to the app's directory.
 * The command never changes a volume.
 */
class LinkCommands(private val context: Context, private val log: (String) -> Unit) {
    private val executor = Executors.newSingleThreadExecutor { Thread(it, "cyrinx-link-commands") }

    fun handle(cmd: String, intent: Intent): Boolean {
        if (cmd !in COMMANDS) return false
        if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) {
            log("$cmd refused: link automation is available only in debuggable builds")
            return true
        }
        val requestId = try {
            name(intent, "request_id") ?: "link-${System.nanoTime()}"
        } catch (t: Throwable) {
            log("$cmd failed: request=invalid ${t.message}")
            return true
        }
        executor.execute {
            try {
                when (cmd) {
                    "link" -> runLive(intent, requestId)
                    "link_selftest" -> runSelfTest(intent, requestId)
                }
            } catch (t: Throwable) {
                log("$cmd failed: request=$requestId ${t.javaClass.simpleName}: ${t.message}")
            }
        }
        return true
    }

    fun shutdown() {
        executor.shutdownNow()
    }

    private fun name(intent: Intent, key: String): String? {
        val value = intent.getStringExtra(key)?.takeIf { it.isNotBlank() } ?: return null
        require(value.matches(Regex("[A-Za-z0-9._-]+"))) { "$key must be letters, digits, dot, underscore, hyphen" }
        return value
    }

    private fun seed(intent: Intent): Long {
        val given = intent.getStringExtra("seed")?.toLongOrNull()
        if (given != null && given != 0L) return given
        var s = 0L
        while (s == 0L) s = SecureRandom().nextLong()
        return s
    }

    /** One end's events, files and outcome. */
    private class Recorder(
        val label: String,
        val requestId: String,
        val link: LiveLink,
        val writer: Writer?,
        val outBase: File?,
        val log: (String) -> Unit,
    ) {
        var message: ByteArray? = null
        var sent = false
        var outbound: String? = null
        val inbound = JSONArray()
        var delivered = false
        var discoveredMs: Long? = null
        var connectedMs: Long? = null
        var role = "none"
        var stopped = false
        val claimed = mutableListOf<String>() // SHA-256 of every payload claimed from the mailbox

        fun pump() {
            link.service()
            while (true) {
                val e = link.pollEvent() ?: break
                record(e)
            }
        }

        private fun record(e: LinkEvent) {
            val json = JSONObject().put("end", label).put("t_ms", e.tick).put("kind", e.kindName)
            when (e.kind) {
                LinkEvent.LIFECYCLE -> {
                    json.put("state", LinkEvent.LIFECYCLES.getOrElse(e.state) { "${e.state}" }).put("reason", e.reason)
                    if (e.state == LinkEvent.LIFECYCLE_STOPPED) stopped = true
                }
                LinkEvent.PEER_FOUND, LinkEvent.PEER_LOST -> {
                    json.put("peer", hex32(e.peerWireId)).put("local", hex32(e.localWireId))
                    if (e.kind == LinkEvent.PEER_FOUND && discoveredMs == null) discoveredMs = e.tick
                }
                LinkEvent.CONNECTION -> {
                    role = LinkEvent.ROLES.getOrElse(e.role) { "${e.role}" }
                    json.put("state", LinkEvent.CONNECTIONS.getOrElse(e.state) { "${e.state}" }).put("role", role)
                        .put("peer", hex32(e.peerWireId)).put("local", hex32(e.localWireId)).put("reason", e.reason)
                    if (e.state == LinkEvent.CONNECTION_ACTIVE) {
                        if (connectedMs == null) connectedMs = e.tick
                        sendOnce()
                    }
                }
                LinkEvent.TRANSFER -> {
                    val out = e.direction == LinkEvent.DIRECTION_OUTBOUND
                    json.put("dir", if (out) "out" else "in").put("transfer", e.transfer)
                        .put("state", LinkEvent.TRANSFER_STATES.getOrElse(e.state) { "${e.state}" })
                        .put("bytes", e.bytes).put("fragments", "${e.fragmentsValid}/${e.fragmentsTotal}")
                        .put("mask", "0x" + java.lang.Long.toHexString(e.fragmentMask))
                    if (e.sampleEnd > 0) json.put("samples", "${e.sampleFirst}..${e.sampleEnd}")
                    e.sha256?.let { json.put("sha256", it) }
                    if (e.state == LinkEvent.TRANSFER_TERMINAL) {
                        val outcome = LinkEvent.OUTCOMES.getOrElse(e.outcome) { "${e.outcome}" }
                        json.put("outcome", outcome).put("reason", e.reason)
                        if (out) {
                            outbound = outcome
                            if (e.outcome == LinkEvent.OUTCOME_RECEIPT_CONFIRMED) delivered = true
                        } else {
                            inbound.put(JSONObject().put("outcome", outcome).put("sha256", e.sha256 ?: "").put("bytes", e.bytes))
                            if (e.outcome == LinkEvent.OUTCOME_RECEIVED) {
                                delivered = true
                                link.claim(e.transfer)?.let { bytes ->
                                    json.put("claimed_sha256", sha256Hex(bytes))
                                    claimed += sha256Hex(bytes)
                                    // Raw text only in the JSON file (escaped by the serializer);
                                    // the log line below shows it escaped.
                                    json.put("text", String(bytes, Charsets.UTF_8))
                                    outBase?.let { base ->
                                        AppFiles.resolve(base.parentFile!!, "${base.name}.received-${e.transfer}.bin")
                                            .writeBytes(bytes)
                                    }
                                }
                            }
                        }
                    }
                }
                LinkEvent.COMMAND_REJECTED -> json.put("command", e.command).put("status", e.status).put("reason", e.reason)
                else -> json.put("value", e.value)
            }
            writer?.write(json.toString() + "\n")
            writer?.flush()
            val fields = json.keys().asSequence().filter { it != "end" }
                .joinToString(" ") { "$it=${LinkText.terminalSafe(json.get(it).toString())}" }
            log("link event: request=$requestId end=$label $fields")
        }

        private fun sendOnce() {
            val m = message ?: return
            if (sent) return
            link.send(m)
            sent = true
            log("link send: request=$requestId end=$label bytes=${m.size} sha256=${sha256Hex(m)}")
        }

        fun finished(): Boolean = (message == null || outbound != null) && inbound.length() > 0

        fun summary(): JSONObject {
            val s = JSONObject().put("end", label).put("delivered", delivered).put("role", role)
                .put("inbound", inbound).put("outbound_outcome", outbound ?: JSONObject.NULL)
            discoveredMs?.let { s.put("discovered_ms", it) }
            connectedMs?.let { s.put("connected_ms", it) }
            message?.let { s.put("sent_sha256", sha256Hex(it)).put("sent_bytes", it.size) }
            for ((k, v) in link.snapshot()) s.put("snapshot_$k", v)
            return s
        }

        private fun hex32(v: Long) = String.format(Locale.ROOT, "%08x", v)
    }

    // ---------------- link (microphone and speaker) ----------------

    private fun runLive(intent: Intent, requestId: String) {
        val outName = name(intent, "out_name") ?: requestId
        val seconds = intent.getIntExtra("seconds", 120).coerceIn(1, 3600)
        val lingerMs = intent.getIntExtra("linger_ms", 6000).coerceIn(0, 60_000).toLong()
        val channels = intent.getIntExtra("channels", 2)
        val sourceName = intent.getStringExtra("source") ?: "unprocessed"
        val source = CaptureSource.parse(sourceName) ?: throw IllegalArgumentException("unknown source $sourceName")
        val seed = seed(intent)
        val config = LinkConfig(
            txProfile = intent.getIntExtra("tx_profile", 14),
            rxProfile = intent.getIntExtra("rx_profile", 12),
            channels = channels,
            seed = seed,
            bearerMfsk = intent.getStringExtra("bearer") == "mfsk",
            geometry = intent.getIntExtra("geometry", 0),
        )
        val capture = try {
            AudioRecordCapture.open(
                context,
                CaptureRequest(48_000, channels, source, intent.getBooleanExtra("allow_source_fallback", true)),
            )
        } catch (e: CaptureUnavailableException) {
            log("link failed: request=$requestId capture_unavailable=${e.reason} ${e.message}")
            return
        }
        // Each resource is released by the scope that acquired it, also when setup fails part way
        // or the command thread is interrupted (activity destroyed): the audio threads stop before
        // the link they call into is destroyed.
        try {
            val render = AudioTrackRender.open(RenderRequest(48_000))
            try {
                LiveLink(config).use { link ->
                    runLiveLink(intent, requestId, outName, config, seconds, lingerMs, capture, render, link)
                }
            } finally {
                render.release()
            }
        } finally {
            capture.release()
        }
    }

    private fun runLiveLink(
        intent: Intent,
        requestId: String,
        outName: String,
        config: LinkConfig,
        seconds: Int,
        lingerMs: Long,
        capture: AudioRecordCapture,
        render: AudioTrackRender,
        link: LiveLink,
    ) {
        val outBase = AppFiles.resolve(context.filesDir, outName)
        val audio = LiveLinkAudio(link, capture, render)
        log(
            "link begin: request=$requestId tx=${config.txProfile} rx=${config.rxProfile} channels=${config.channels} " +
                "bearer=${if (config.bearerMfsk) "mfsk" else "frame"} seed=${config.seed} seconds=$seconds out=$outName " +
                "capture=${capture.describe()} render=${render.describe()}",
        )
        val started = System.nanoTime()
        AppFiles.resolve(context.filesDir, "$outName.events.jsonl").bufferedWriter().use { writer ->
            val recorder = Recorder("phone", requestId, link, writer, outBase, log)
            recorder.message = intent.getStringExtra("send_text")?.toByteArray(Charsets.UTF_8)
            try {
                audio.start()
                link.start()
                var doneAt = 0L
                val deadline = started + seconds * 1_000_000_000L
                while (System.nanoTime() < deadline) {
                    recorder.pump()
                    if (doneAt == 0L && recorder.finished()) doneAt = System.nanoTime()
                    if (doneAt != 0L && System.nanoTime() - doneAt >= lingerMs * 1_000_000L) break
                    Thread.sleep(10)
                }
                link.stop() // with audio still running, so the transmitter drains and stop completes
                val stopDeadline = System.nanoTime() + 10_000_000_000L
                while (!recorder.stopped && System.nanoTime() < stopDeadline) {
                    recorder.pump()
                    Thread.sleep(10)
                }
            } finally {
                audio.stop() // before the link is closed by the caller's scope
            }
            val summary = recorder.summary().put("request", requestId).put("seed", config.seed)
                .put("elapsed_s", (System.nanoTime() - started) / 1e9)
                .put("frames_captured", audio.framesCaptured).put("frames_rendered", audio.framesRendered)
                .put("capture_errors", audio.captureErrors)
            AppFiles.resolve(context.filesDir, "$outName.summary.json").writeText(summary.toString(1))
            log(
                "link done: request=$requestId delivered=${recorder.delivered} role=${recorder.role} " +
                    "outbound=${recorder.outbound ?: "none"} inbound=${recorder.inbound.length()} out=$outName",
            )
        }
    }

    // ---------------- link_selftest (no audio) ----------------

    /**
     * Two links (14 out / 12 in, and the reverse) joined in this process: each hears the other
     * 10 ms late at half amplitude, a 25 ms echo, itself, and a little noise. Exercises the JNI
     * binding and the C link on the phone without playing or recording anything.
     */
    private fun runSelfTest(intent: Intent, requestId: String) {
        val outName = name(intent, "out_name") ?: requestId
        val seconds = intent.getIntExtra("seconds", 120).coerceIn(1, 600)
        val seed = intent.getStringExtra("seed")?.toLongOrNull()?.takeIf { it != 0L } ?: 7L
        val chunk = 960
        val phone = LiveLink(LinkConfig(14, 12, 1, seed * 2 + 1))
        val peer = LiveLink(LinkConfig(12, 14, 1, seed * 2 + 2))
        val buffers = listOf(phone, peer).map { link ->
            val cap = ByteBuffer.allocateDirect(chunk * 4).order(ByteOrder.nativeOrder())
            val ren = ByteBuffer.allocateDirect(chunk * 4).order(ByteOrder.nativeOrder())
            link.bindCapture(cap, PcmEncoding.FLOAT, chunk)
            link.bindRender(ren, PcmEncoding.FLOAT, chunk)
            cap to ren
        }
        val writer = AppFiles.resolve(context.filesDir, "$outName.events.jsonl").bufferedWriter()
        val a = Recorder("phone", requestId, phone, writer, null, log)
        val b = Recorder("peer", requestId, peer, writer, null, log)
        a.message = (intent.getStringExtra("send_text") ?: "self-test from the phone end").toByteArray()
        b.message = "self-test reply".toByteArray()
        val total = seconds * 48_000
        val renderedA = FloatArray(total + chunk)
        val renderedB = FloatArray(total + chunk)
        var noise = seed
        fun next(): Float {
            noise = noise * 6364136223846793005L + 1442695040888963407L
            return (noise shr 40).toFloat() / (1 shl 23).toFloat() * 0.002f
        }
        fun hear(far: FloatArray, own: FloatArray, n: Int): Float {
            var v = next()
            if (n >= 480) v += 0.5f * far[n - 480]
            if (n >= 1680) v += 0.15f * far[n - 1680]
            if (n >= 96) v += 0.4f * own[n - 96]
            return v
        }
        val wall = System.nanoTime()
        var position = 0
        var doneAt = -1
        while (position + chunk <= total) {
            phone.render(chunk)
            peer.render(chunk)
            for (k in 0 until chunk) {
                renderedA[position + k] = buffers[0].second.getFloat(k * 4)
                renderedB[position + k] = buffers[1].second.getFloat(k * 4)
            }
            for (k in 0 until chunk) {
                buffers[0].first.putFloat(k * 4, hear(renderedB, renderedA, position + k))
                buffers[1].first.putFloat(k * 4, hear(renderedA, renderedB, position + k))
            }
            phone.push(chunk)
            peer.push(chunk)
            position += chunk
            a.pump()
            b.pump()
            if (doneAt < 0 && a.finished() && b.finished()) doneAt = position
            if (doneAt >= 0 && position >= doneAt + 6 * 48_000) break
            if (position == chunk) {
                phone.start()
                peer.start()
            }
        }
        writer.close()
        val elapsed = (System.nanoTime() - wall) / 1e9
        val simulated = position / 48_000.0
        val summary = JSONObject().put("request", requestId).put("seed", seed).put("simulated_s", simulated)
            .put("elapsed_s", elapsed).put("ends", JSONArray().put(a.summary()).put(b.summary()))
        phone.close()
        peer.close()
        AppFiles.resolve(context.filesDir, "$outName.summary.json").writeText(summary.toString(1))
        val pass = a.outbound == "receipt-confirmed" && b.outbound == "receipt-confirmed" &&
            sha256Hex(b.message!!) in a.claimed && sha256Hex(a.message!!) in b.claimed
        log(
            "link_selftest done: request=$requestId pass=$pass phone_delivered=${a.delivered} " +
                "peer_delivered=${b.delivered} simulated_s=${String.format(Locale.ROOT, "%.1f", simulated)} " +
                "elapsed_s=${String.format(Locale.ROOT, "%.1f", elapsed)} out=$outName",
        )
    }

    companion object {
        val COMMANDS = setOf("link", "link_selftest")
    }
}
