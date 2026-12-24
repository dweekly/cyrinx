package com.dweekly.cyrinxhil

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import com.dweekly.cyrinx.audio.AudioRecordCapture
import com.dweekly.cyrinx.audio.AudioTrackRender
import com.dweekly.cyrinx.audio.CaptureRequest
import com.dweekly.cyrinx.audio.CaptureSource
import com.dweekly.cyrinx.audio.CaptureUnavailableException
import com.dweekly.cyrinx.audio.CyrinxException
import com.dweekly.cyrinx.audio.CyrinxProfile
import com.dweekly.cyrinx.audio.CyrinxProfiles
import com.dweekly.cyrinx.audio.CyrinxStatus
import com.dweekly.cyrinx.audio.FilePcmCapture
import com.dweekly.cyrinx.audio.FilePcmRender
import com.dweekly.cyrinx.audio.MediaVolumeControl
import com.dweekly.cyrinx.audio.NativeRxEngine
import com.dweekly.cyrinx.audio.NativeTxEngine
import com.dweekly.cyrinx.audio.PcmCapture
import com.dweekly.cyrinx.audio.ReceiveOptions
import com.dweekly.cyrinx.audio.ReceiveStream
import com.dweekly.cyrinx.audio.RenderRequest
import com.dweekly.cyrinx.audio.RxEvent
import com.dweekly.cyrinx.audio.RxLimits
import com.dweekly.cyrinx.audio.TransmitOptions
import com.dweekly.cyrinx.audio.TransmitStream
import com.dweekly.cyrinx.audio.TxEvent
import com.dweekly.cyrinx.audio.TxLimits
import com.dweekly.cyrinx.audio.VolumeTransaction
import com.dweekly.cyrinx.audio.sha256Hex
import com.dweekly.cyrinx.audio.toHex
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.Writer
import java.util.Locale
import java.util.concurrent.Executors

/**
 * HIL automation for the on-device streaming path (C3-15): the C streaming receiver and
 * transmitter behind cyrinx-audio, with no Kotlin modem code. Commands, all with a request_id
 * that every log line carries:
 *
 *   stream_rx action=start|stop   decode the microphone continuously
 *   stream_tx                     send generated or file payloads to the speaker, a file, or a
 *                                 null sink that times the writer loop (sink=null, no audio)
 *   stream_file                   decode a float32 file through the same JNI path (no audio)
 *   stream_selftest               lifecycle checks on the native path with a file source
 *   stream_profiles               list the registered profiles
 *
 * Results go to logcat (tag CyrinxHILAndroid) and to files under the app's files directory,
 * named from out_name, which the host pulls with `adb exec-out run-as ... cat files/NAME`.
 */
class StreamCommands(private val context: Context, private val log: (String) -> Unit) {
    private val executor = Executors.newSingleThreadExecutor { Thread(it, "cyrinx-stream-commands") }

    @Volatile
    private var liveRx: LiveReceive? = null

    fun handle(cmd: String, intent: Intent): Boolean {
        if (cmd !in COMMANDS) return false
        // The activity is exported, so any app can send these intents. They record the
        // microphone and play sound, so they are a bench tool of debuggable builds only.
        if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) {
            log(refusal(cmd, intent))
            return true
        }
        when (cmd) {
            "stream_rx" -> streamRx(intent)
            "stream_tx" -> executor.execute { guarded("stream_tx", requestId(intent)) { streamTx(intent) } }
            "stream_file" -> executor.execute { guarded("stream_file", requestId(intent)) { streamFile(intent) } }
            "stream_selftest" -> executor.execute {
                guarded("stream_selftest", requestId(intent)) { StreamSelfTest(context, log).run(intent) }
            }
            "stream_profiles" -> executor.execute { guarded("stream_profiles", requestId(intent)) { profiles(intent) } }
            else -> return false
        }
        return true
    }

    fun shutdown() {
        liveRx?.let { stopRx(it) }
        executor.shutdown()
    }

    private fun requestId(intent: Intent): String {
        val id = intent.getStringExtra("request_id")?.takeIf { it.isNotBlank() } ?: "stream-${System.nanoTime()}"
        require(id.matches(REQUEST_ID)) { "request_id must be letters, digits, dot, underscore, hyphen" }
        return id
    }

    private fun outName(intent: Intent, requestId: String): String {
        val name = intent.getStringExtra("out_name")?.takeIf { it.isNotBlank() } ?: requestId
        require(name.matches(Regex("[A-Za-z0-9._-]+"))) { "out_name must be letters, digits, dot, underscore, hyphen" }
        return name
    }

    private fun guarded(command: String, requestId: String, body: () -> Unit) {
        try {
            body()
        } catch (t: Throwable) {
            log("$command failed: request=$requestId ${t.javaClass.simpleName}: ${t.message}")
        }
    }

    private fun profileFrom(intent: Intent): CyrinxProfile = CyrinxProfiles.get(intent.getIntExtra("profile", DEFAULT_PROFILE))

    private fun profiles(intent: Intent) {
        val requestId = requestId(intent)
        for (id in CyrinxProfiles.ids()) {
            val p = CyrinxProfiles.get(id)
            log(
                "stream_profiles profile: request=$requestId id=${p.id} rate=${p.sampleRate} " +
                    "frame_samples=${p.frameSamples} payload_bytes=${p.payloadBytes} blocks=${p.blockCount} " +
                    "scrambler=${p.payloadScrambler} identity=${p.identityHex}",
            )
        }
        log("stream_profiles done: request=$requestId count=${CyrinxProfiles.ids().size}")
    }

    // ---------------- stream_rx (microphone) ----------------

    private class LiveReceive(
        val requestId: String,
        val outName: String,
        val stream: ReceiveStream,
        val sink: EventSink,
        val consumer: Thread,
        val startedNanos: Long,
    )

    private fun streamRx(intent: Intent) {
        val action = intent.getStringExtra("action")?.trim()?.lowercase(Locale.US) ?: "start"
        val requestId = try {
            requestId(intent)
        } catch (t: Throwable) {
            log("stream_rx failed: request=invalid ${t.message}")
            return
        }
        when (action) {
            "start" -> executor.execute { guarded("stream_rx", requestId) { startRx(intent, requestId) } }
            "stop" -> executor.execute {
                guarded("stream_rx", requestId) {
                    val live = liveRx
                    if (live == null) {
                        log("stream_rx failed: request=$requestId no receive stream is running")
                    } else {
                        stopRx(live)
                    }
                }
            }
            "status" -> executor.execute {
                val live = liveRx
                log(
                    "stream_rx status: request=$requestId running=${live != null} " +
                        "active_request=${live?.requestId ?: "none"} frames=${live?.stream?.framesDelivered ?: 0} " +
                        "frames_read=${live?.stream?.framesRead ?: 0}",
                )
            }
            else -> log("stream_rx failed: request=$requestId unknown action=$action")
        }
    }

    private fun startRx(intent: Intent, requestId: String) {
        if (liveRx != null) {
            log("stream_rx failed: request=$requestId already running request=${liveRx?.requestId}")
            return
        }
        val outName = outName(intent, requestId)
        val profile = profileFrom(intent)
        val channels = intent.getIntExtra("channels", 2)
        val sourceName = intent.getStringExtra("source") ?: "unprocessed"
        val source = CaptureSource.parse(sourceName) ?: throw IllegalArgumentException("unknown source $sourceName")
        val allowFallback = intent.getBooleanExtra("allow_source_fallback", true)
        val capture = try {
            AudioRecordCapture.open(
                context,
                CaptureRequest(profile.sampleRate, channels, source, allowFallback),
            )
        } catch (e: CaptureUnavailableException) {
            log("stream_rx failed: request=$requestId capture_unavailable=${e.reason} ${e.message}")
            return
        }
        val engine = try {
            NativeRxEngine(profile, channels, rxLimits(intent))
        } catch (t: Throwable) {
            capture.release()
            throw t
        }
        val stream = ReceiveStream(engine, capture, ReceiveOptions(readFrames = intent.getIntExtra("read_frames", 480)))
        val sink = EventSink(AppFiles.resolve(context.filesDir, outName), requestId, "stream_rx", log)
        val started = System.nanoTime()
        stream.start()
        val consumer = Thread({ sink.consume(stream) }, "cyrinx-rx-consumer").also { it.start() }
        liveRx = LiveReceive(requestId, outName, stream, sink, consumer, started)
        log(
            "stream_rx begin: request=$requestId profile=${profile.id} identity=${profile.identityHex} " +
                "channels=$channels out=$outName capture=${flat(capture.describe())}",
        )
    }

    private fun stopRx(live: LiveReceive) {
        live.stream.stop()
        live.sink.finish()
        live.consumer.join(10_000)
        val report = live.stream.report()
        val elapsed = (System.nanoTime() - live.startedNanos) / 1e9
        live.stream.close()
        liveRx = null
        val summary = summaryJson(report, live.sink, live.stream).put("elapsed_s", elapsed)
        AppFiles.resolve(context.filesDir, "${live.outName}.summary.json").writeText(summary.toString(1))
        log(
            "stream_rx done: request=${live.requestId} state=${report["state"]} frames=${live.sink.frames} " +
                "gaps=${live.sink.gaps} frames_read=${report["frames_read"]} short_reads=${report["short_reads"]} " +
                "read_errors=${report["read_errors"]} declared_gaps=${report["declared_gaps"]} " +
                "push_busy=${report["push_busy"]} route_changes=${report["route_changes"]} " +
                "elapsed_s=${"%.3f".format(Locale.US, elapsed)} out=${live.outName} failure=${report["failure"] ?: "none"}",
        )
    }

    private fun rxLimits(intent: Intent) = RxLimits(
        ingressFrames = intent.getIntExtra("ingress_frames", 0).toLong(),
        historyFrames = intent.getIntExtra("history_frames", 0).toLong(),
        maxQueuedEvents = intent.getIntExtra("max_queued_events", 0),
        detectionThreshold = intent.getFloatExtra("detection_threshold", 0f).toDouble(),
    )

    // ---------------- stream_file (no audio) ----------------

    private fun streamFile(intent: Intent) {
        val requestId = requestId(intent)
        val outName = outName(intent, requestId)
        val profile = profileFrom(intent)
        val channels = intent.getIntExtra("channels", 1)
        val path = intent.getStringExtra("path") ?: throw IllegalArgumentException("path is required")
        val file = resolveInput(path)
        val readFrames = intent.getIntExtra("chunk_frames", 480)
        val pace = intent.getFloatExtra("pace", 0f).toDouble()
        val shortEvery = intent.getIntExtra("short_read_every", 0)
        val capture = FilePcmCapture(file, channels, profile.sampleRate, pace, shortEvery)
        val engine = NativeRxEngine(profile, channels, rxLimits(intent))
        val backpressure = intent.getIntExtra("backpressure_frames", profile.sampleRate).toLong()
        val stream = ReceiveStream(
            engine,
            capture,
            ReceiveOptions(readFrames = readFrames, backpressureFrames = backpressure, captureThreadPriority = null),
        )
        val sink = EventSink(AppFiles.resolve(context.filesDir, outName), requestId, "stream_file", log)
        log(
            "stream_file begin: request=$requestId profile=${profile.id} identity=${profile.identityHex} " +
                "channels=$channels frames=${capture.totalFrames} chunk=$readFrames pace=$pace " +
                "short_read_every=$shortEvery out=$outName",
        )
        val wallStart = System.nanoTime()
        stream.start()
        val consumer = Thread({ sink.consume(stream) }, "cyrinx-file-consumer").also { it.start() }
        val timeoutMs = intent.getIntExtra("timeout_s", 600) * 1000L
        val finished = stream.awaitWorker(timeoutMs)
        val wall = (System.nanoTime() - wallStart) / 1e9
        stream.stop()
        sink.finish()
        consumer.join(10_000)
        val report = stream.report()
        stream.close()
        val audioSeconds = capture.totalFrames.toDouble() / profile.sampleRate
        val workerCpu = (report["worker_cpu_ns"] as Long) / 1e9
        val processCpu = (report["process_cpu_ns"] as Long) / 1e9
        val summary = summaryJson(report, sink, stream)
            .put("audio_s", audioSeconds)
            .put("wall_s", wall)
            .put("worker_cpu_s", workerCpu)
            .put("process_cpu_s", processCpu)
            .put("rtf_worker_cpu", audioSeconds / workerCpu)
            .put("rtf_wall", audioSeconds / wall)
            .put("finished", finished)
            .put("cpu_abi", android.os.Build.SUPPORTED_ABIS.firstOrNull())
            .put("model", android.os.Build.MODEL)
        AppFiles.resolve(context.filesDir, "$outName.summary.json").writeText(summary.toString(1))
        log(
            "stream_file done: request=$requestId state=${report["state"]} finished=$finished frames=${sink.frames} " +
                "gaps=${sink.gaps} audio_s=${"%.3f".format(Locale.US, audioSeconds)} " +
                "wall_s=${"%.3f".format(Locale.US, wall)} worker_cpu_s=${"%.3f".format(Locale.US, workerCpu)} " +
                "rtf_worker_cpu=${"%.2f".format(Locale.US, audioSeconds / workerCpu)} " +
                "rtf_wall=${"%.2f".format(Locale.US, audioSeconds / wall)} out=$outName " +
                "failure=${report["failure"] ?: "none"}",
        )
    }

    private fun resolveInput(path: String): File {
        val file = AppFiles.resolve(context.filesDir, path)
        require(file.isFile && file.canRead()) { "cannot read $file" }
        return file
    }

    // ---------------- stream_tx ----------------

    private fun streamTx(intent: Intent) {
        val requestId = requestId(intent)
        val outName = outName(intent, requestId)
        val profile = profileFrom(intent)
        val sinkName = intent.getStringExtra("sink") ?: "speaker"
        val payloads = txPayloads(intent, profile)
        val limits = TxLimits(
            maxQueueMessages = 8,
            preparedSlots = 2,
            maxQueueBytes = 8L * profile.payloadBytes,
            leadInSamples = intent.getIntExtra("lead_in_samples", 24_000),
            gapSamples = intent.getIntExtra("gap_samples", 12_000),
            transitionGapSamples = maxOf(intent.getIntExtra("gap_samples", 12_000), intent.getIntExtra("transition_gap_samples", 12_000)),
            tailSamples = intent.getIntExtra("tail_samples", 24_000),
        )
        val render = when (sinkName) {
            "speaker" -> AudioTrackRender.open(RenderRequest(profile.sampleRate))
            "file" -> FilePcmRender(AppFiles.resolve(context.filesDir, "$outName.f32"), profile.sampleRate, pace = intent.getFloatExtra("pace", 4f).toDouble())
            // Discards samples and times each writer-loop pass (C3-10 gate evidence; not audio).
            "null" -> NullTimingRender(profile.sampleRate, pace = intent.getFloatExtra("pace", 20f).toDouble())
            else -> throw IllegalArgumentException("sink must be speaker, file or null")
        }
        val volumeIndex = intent.getIntExtra("media_volume", -1)
        val volume = VolumeTransaction(MediaVolumeControl(context))
        val volumeControl = MediaVolumeControl(context)
        val engine = NativeTxEngine(limits)
        val stream = TransmitStream(engine, render, TransmitOptions(writeFrames = intent.getIntExtra("write_frames", 480)))
        val eventsFile = AppFiles.resolve(context.filesDir, "$outName.tx.jsonl")
        var completed = 0
        var cancelled = 0
        val wallStart = System.nanoTime()
        lateinit var report: Map<String, Any?>
        try {
            if (sinkName == "speaker") {
                if (volumeIndex >= 0) {
                    val prior = volume.apply(volumeIndex)
                    log("stream_tx volume: request=$requestId stream=music prior=$prior applied=$volumeIndex confirmed=true")
                } else {
                    log(
                        "stream_tx volume: request=$requestId stream=music unchanged=${volumeControl.current()} " +
                            "max=${volumeControl.max()}",
                    )
                }
            }
            log(
                "stream_tx begin: request=$requestId profile=${profile.id} identity=${profile.identityHex} " +
                    "frames=${payloads.size} sink=$sinkName lead_in=${limits.leadInSamples} gap=${limits.gapSamples} " +
                    "tail=${limits.tailSamples} render=${flat(render.describe())} out=$outName",
            )
            eventsFile.bufferedWriter().use { writer ->
                stream.start()
                val handles = HashMap<Long, Int>()
                var next = 0
                val deadline = System.nanoTime() + intent.getIntExtra("timeout_s", 600) * 1_000_000_000L
                while (completed + cancelled < payloads.size && System.nanoTime() < deadline && stream.state == TransmitStream.State.RUNNING) {
                    while (next < payloads.size) {
                        val handle = try {
                            stream.send(profile.id, payloads[next])
                        } catch (e: CyrinxException) {
                            if (e.status == CyrinxStatus.BUSY) break else throw e
                        }
                        handles[handle] = next
                        log(
                            "stream_tx queued: request=$requestId index=$next message=$handle bytes=${payloads[next].size} " +
                                "payload_sha256=${sha256Hex(payloads[next])}",
                        )
                        next += 1
                    }
                    val event = stream.poll(50) ?: continue
                    val index = handles[event.message] ?: -1
                    writer.write(txEventJson(event, index).toString())
                    writer.write("\n")
                    if (event.kind == TxEvent.Kind.COMPLETED) completed += 1
                    if (event.kind == TxEvent.Kind.CANCELLED) cancelled += 1
                    if (event.kind != TxEvent.Kind.ACCEPTED) {
                        log(
                            "stream_tx event: request=$requestId kind=${event.kind} index=$index message=${event.message} " +
                                "sample=${event.sampleIndex} rendered=${event.renderedFirst}+${event.renderedCount} " +
                                "pre=${event.preKind}:${event.preSamples}",
                        )
                    }
                }
                // Let the tail drain to the output before stopping the writer.
                Thread.sleep(((limits.tailSamples * 1000L) / profile.sampleRate).coerceAtMost(2000))
                stream.stop()
                report = stream.report() // before close(), after which the state is always CLOSED
                while (true) {
                    val event = stream.poll(0) ?: break
                    writer.write(txEventJson(event, handles[event.message] ?: -1).toString())
                    writer.write("\n")
                }
            }
        } finally {
            stream.close()
            if (volume.appliedIndex != null) {
                val restored = volume.restore()
                log("stream_tx volume: request=$requestId restored=$restored confirmed=true")
            }
        }
        val wall = (System.nanoTime() - wallStart) / 1e9
        val summary = JSONObject()
            .put("request_id", requestId)
            .put("profile", profile.id)
            .put("profile_identity", profile.identityHex)
            .put("payload_sha256", JSONArray(payloads.map { sha256Hex(it) }))
            .put("completed", completed)
            .put("cancelled", cancelled)
            .put("wall_s", wall)
            .put("report", toJson(report))
        if (render is NullTimingRender) summary.put("render_timing", render.timing(stream.options.writeFrames))
        AppFiles.resolve(context.filesDir, "$outName.tx.summary.json").writeText(summary.toString(1))
        log(
            "stream_tx done: request=$requestId state=${report["state"]} completed=$completed cancelled=$cancelled " +
                "of=${payloads.size} frames_rendered=${report["frames_rendered"]} frames_written=${report["frames_written"]} " +
                "short_writes=${report["short_writes"]} output_underruns=${report["output_underruns"]} " +
                "out=$outName failure=${report["failure"] ?: "none"}",
        )
    }

    private fun txPayloads(intent: Intent, profile: CyrinxProfile): List<ByteArray> {
        val path = intent.getStringExtra("path")
        val maxBytes = profile.payloadBytes
        if (path != null) {
            val bytes = resolveInput(path).readBytes()
            val chunk = intent.getIntExtra("payload_bytes", maxBytes).coerceIn(1, maxBytes)
            return bytes.toList().chunked(chunk).map { it.toByteArray() }
        }
        val frames = intent.getIntExtra("frames", 1)
        val length = intent.getIntExtra("payload_bytes", maxBytes)
        require(frames in 1..1000) { "frames must be 1..1000" }
        require(length in 1..maxBytes) { "payload_bytes must be 1..$maxBytes for profile ${profile.id}" }
        val seed = intent.getIntExtra("seed", 1).toLong()
        return List(frames) { StreamPayloads.generate(seed, it, length) }
    }

    private fun txEventJson(event: TxEvent, index: Int) = JSONObject()
        .put("kind", event.kind.name)
        .put("index", index)
        .put("message", event.message)
        .put("sequence", event.sequence)
        .put("profile", event.profileId)
        .put("sample_index", event.sampleIndex)
        .put("rendered_first", event.renderedFirst)
        .put("rendered_count", event.renderedCount)
        .put("frame_samples", event.frameSamples)
        .put("pre_kind", event.preKind)
        .put("pre_samples", event.preSamples)
        .put("tail_samples", event.tailSamples)

    private fun summaryJson(report: Map<String, Any?>, sink: EventSink, stream: ReceiveStream) = JSONObject()
        .put("request_id", sink.requestId)
        .put("frames", sink.frames)
        .put("gaps", sink.gaps)
        .put("report", toJson(report))
        .put(
            "discontinuities",
            JSONArray(
                stream.discontinuities().map {
                    JSONObject().put("kind", it.kind.name).put("at_frame", it.atFrame)
                        .put("missing_frames", it.missingFrames).put("detail", it.detail)
                },
            ),
        )

    companion object {
        /** The log line for a command refused in a release build, in the form the bench waits for. Another
         * app chose the text of request_id, so only a well-formed one is repeated. */
        fun refusal(cmd: String, intent: Intent): String {
            val id = intent.getStringExtra("request_id")?.takeIf { it.matches(REQUEST_ID) } ?: "invalid"
            return "$cmd refused: request=$id automation is available only in debuggable builds"
        }

        private val REQUEST_ID = Regex("[A-Za-z0-9._-]+")
        val COMMANDS = setOf("stream_rx", "stream_tx", "stream_file", "stream_selftest", "stream_profiles")

        /** The default profile until a desk profile (11 to 15) is chosen as the default. */
        const val DEFAULT_PROFILE = 8

        fun flat(map: Map<String, String>): String = map.entries.joinToString(" ") { (k, v) ->
            "$k=[${v.replace("]", ")")}]"
        }

        fun toJson(value: Any?): Any? = when (value) {
            null -> JSONObject.NULL
            is Map<*, *> -> JSONObject().also { o -> value.forEach { (k, v) -> o.put(k.toString(), toJson(v)) } }
            is List<*> -> JSONArray(value.map { toJson(it) })
            is Number, is Boolean, is String -> value
            is Enum<*> -> value.name
            else -> {
                // Data classes (snapshots): reflect their component properties through toString's
                // key=value form, which is stable for data classes.
                val text = value.toString()
                val body = text.substringAfter('(').substringBeforeLast(')')
                JSONObject().also { o ->
                    body.split(", ").forEach { part ->
                        val key = part.substringBefore('=')
                        val raw = part.substringAfter('=')
                        o.put(key, raw.toLongOrNull() ?: raw.toDoubleOrNull() ?: raw.toBooleanStrictOrNull() ?: raw)
                    }
                }
            }
        }
    }
}

/**
 * Consumes receiver events: one JSON line per event in NAME.events.jsonl, frame payloads
 * appended to NAME.payloads.bin (offset in the line), and one log line per event.
 */
class EventSink(
    private val base: File,
    val requestId: String,
    private val command: String,
    private val log: (String) -> Unit,
) {
    @Volatile private var finishing = false
    @Volatile var frames = 0
        private set
    @Volatile var gaps = 0
        private set
    private val eventsFile = File(base.parentFile, "${base.name}.events.jsonl")
    private val payloadFile = File(base.parentFile, "${base.name}.payloads.bin")

    fun finish() {
        finishing = true
    }

    fun consume(stream: ReceiveStream) {
        var offset = 0L
        eventsFile.bufferedWriter().use { writer: Writer ->
            BufferedOutputStream(FileOutputStream(payloadFile)).use { payloads ->
                while (true) {
                    val event = stream.poll(50)
                    if (event == null) {
                        if (finishing && stream.state != ReceiveStream.State.RUNNING) break
                        continue
                    }
                    val json = JSONObject().put("sequence", event.sequence).put("generation", event.generation)
                    when (event) {
                        is RxEvent.Frame -> {
                            frames += 1
                            val sha = sha256Hex(event.payload)
                            val validSha = sha256Hex(event.validBytes())
                            json.put("kind", "frame").put("status", event.status).put("profile", event.profileId)
                                .put("receiver", event.selectedReceiver.name).put("reason", event.selectionReason.name)
                                .put("blocks_total", event.blocksTotal).put("blocks_ok", event.blocksOk)
                                .put("mask", event.maskString)
                                .put("frame_start", event.frameStartSample).put("frame_end", event.frameEndSample)
                                .put("window_start", event.windowStartSample).put("window_end", event.windowEndSample)
                                .put("clipping", event.clippingEvidence).put("nonfinite", event.nonfiniteEvidence)
                                .put("evm_rms", jsonDouble(event.evmRms))
                                .put("primary_holdout_pilot_rms", jsonDouble(event.primaryHoldoutPilotRms))
                                .put("mrc_holdout_pilot_rms", jsonDouble(event.mrcHoldoutPilotRms))
                                .put("identity", event.profileIdentitySha256.toHex())
                                .put("payload_offset", offset).put("payload_bytes", event.payload.size)
                                .put("payload_sha256", sha).put("valid_sha256", validSha)
                            payloads.write(event.payload)
                            offset += event.payload.size
                            log(
                                "$command frame: request=$requestId seq=${event.sequence} gen=${event.generation} " +
                                    "status=${event.status} start=${event.frameStartSample} " +
                                    "window=${event.windowStartSample}..${event.windowEndSample} " +
                                    "receiver=${event.selectedReceiver} reason=${event.selectionReason} " +
                                    "blocks=${event.blocksOk}/${event.blocksTotal} mask=${event.maskString} " +
                                    "payload_sha256=$sha valid_sha256=$validSha",
                            )
                        }
                        is RxEvent.Gap -> {
                            gaps += 1
                            json.put("kind", "gap").put("start", event.startSample).put("end", event.endSample)
                                .put("overflow", event.overflow).put("declared", event.declared)
                            log(
                                "$command gap: request=$requestId seq=${event.sequence} gen=${event.generation} " +
                                    "range=${event.startSample}..${event.endSample} overflow=${event.overflow} " +
                                    "declared=${event.declared}",
                            )
                        }
                    }
                    writer.write(json.toString())
                    writer.write("\n")
                }
            }
        }
    }

    private fun jsonDouble(value: Double): Any = if (value.isFinite()) value else value.toString()
}
