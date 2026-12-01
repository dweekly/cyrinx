package com.dweekly.cyrinxhil

import android.content.Context
import android.content.Intent
import com.dweekly.cyrinx.audio.CyrinxException
import com.dweekly.cyrinx.audio.CyrinxProfile
import com.dweekly.cyrinx.audio.CyrinxProfiles
import com.dweekly.cyrinx.audio.CyrinxStatus
import com.dweekly.cyrinx.audio.FilePcmCapture
import com.dweekly.cyrinx.audio.FilePcmRender
import com.dweekly.cyrinx.audio.NativeRxEngine
import com.dweekly.cyrinx.audio.NativeTxEngine
import com.dweekly.cyrinx.audio.ReceiveOptions
import com.dweekly.cyrinx.audio.ReceiveStream
import com.dweekly.cyrinx.audio.RxEvent
import com.dweekly.cyrinx.audio.TransmitOptions
import com.dweekly.cyrinx.audio.TransmitStream
import com.dweekly.cyrinx.audio.TxEvent
import com.dweekly.cyrinx.audio.TxLimits
import com.dweekly.cyrinx.audio.sha256Hex
import java.io.File

/**
 * Lifecycle checks of the native streaming path on the device, with file sources and sinks so
 * no audio is played or recorded: decode to the end, a one-slot event queue with a slow
 * consumer, injected short reads, stop and restart, repeated stop and close, a full transmit
 * queue, and a transmit-to-file then receive-from-file round trip.
 *
 * `path` names a mono float32 file holding `expect_frames` clean frames of `profile`.
 */
class StreamSelfTest(private val context: Context, private val log: (String) -> Unit) {
    private var passed = 0
    private var failed = 0
    private lateinit var requestId: String

    fun run(intent: Intent) {
        requestId = intent.getStringExtra("request_id") ?: "selftest"
        val profile = CyrinxProfiles.get(intent.getIntExtra("profile", StreamCommands.DEFAULT_PROFILE))
        val path = intent.getStringExtra("path") ?: throw IllegalArgumentException("path is required")
        val file = if (path.startsWith("/")) File(path) else File(context.filesDir, path)
        val expected = intent.getIntExtra("expect_frames", -1)
        log("stream_selftest begin: request=$requestId profile=${profile.id} path=$file expect_frames=$expected")

        var reference: List<String> = emptyList()
        case("decode_to_end") {
            val (events, stream) = decode(profile, file, ReceiveOptions(captureThreadPriority = null, backpressureFrames = 48_000))
            val frames = events.filterIsInstance<RxEvent.Frame>()
            reference = frames.map { sha256Hex(it.payload) }
            check(stream.state == ReceiveStream.State.CLOSED) { "state ${stream.state}" }
            check(stream.failure == null) { "failure ${stream.failure}" }
            check(frames.size == expected) { "frames ${frames.size}, expected $expected" }
            check(frames.all { it.blocksOk == it.blocksTotal && it.blocksTotal == profile.blockCount }) {
                "blocks ${frames.map { "${it.blocksOk}/${it.blocksTotal}" }}"
            }
            check(events.none { it is RxEvent.Gap }) { "unexpected gap" }
            "frames=${frames.size}"
        }
        case("one_slot_queue_slow_consumer") {
            val (events, _) = decode(
                profile, file,
                ReceiveOptions(eventQueueCapacity = 1, captureThreadPriority = null, backpressureFrames = 48_000),
                consumerDelayMillis = 150,
            )
            val hashes = events.filterIsInstance<RxEvent.Frame>().map { sha256Hex(it.payload) }
            check(hashes == reference) { "payloads differ from decode_to_end: ${hashes.size} vs ${reference.size}" }
            "frames=${hashes.size} lossless"
        }
        case("short_reads_declare_gaps") {
            val (events, stream) = decode(
                profile, file, ReceiveOptions(captureThreadPriority = null, backpressureFrames = 48_000),
                shortReadEvery = 5,
            )
            val gaps = events.filterIsInstance<RxEvent.Gap>()
            check(stream.failure == null) { "failure ${stream.failure}" }
            check(gaps.isNotEmpty() && gaps.all { it.declared && !it.overflow }) { "gaps ${gaps.size}" }
            check(gaps.all { it.endSample == it.startSample }) { "a short read declares a zero-length break" }
            val shortReads = stream.report()["short_reads"] as Long
            check(shortReads > 0) { "no short reads" }
            "gaps=${gaps.size} short_reads=$shortReads frames=${events.count { it is RxEvent.Frame }}"
        }
        case("stop_then_restart") {
            val capture = FilePcmCapture(file, 1, profile.sampleRate, pace = 4.0)
            val stream = ReceiveStream(NativeRxEngine(profile, 1), capture, ReceiveOptions(captureThreadPriority = null))
            val events = ArrayList<RxEvent>()
            try {
                stream.start()
                Thread.sleep(250)
                stream.stop()
                check(stream.state == ReceiveStream.State.STOPPED) { "state after stop ${stream.state}" }
                drainInto(stream, events)
                val before = events.size
                stream.restart()
                check(stream.awaitWorker(120_000)) { "worker did not finish after restart" }
                stream.stop()
                drainInto(stream, events)
                val after = events.drop(before)
                check(after.all { it.generation == 1 }) { "generations ${after.map { it.generation }}" }
                val frames = after.filterIsInstance<RxEvent.Frame>().map { sha256Hex(it.payload) }
                check(frames == reference) { "restart decoded ${frames.size} frames, expected ${reference.size}" }
                "before_restart=$before after_restart=${after.size}"
            } finally {
                stream.close()
            }
        }
        case("repeated_stop_and_close") {
            val stream = ReceiveStream(
                NativeRxEngine(profile, 1),
                FilePcmCapture(file, 1, profile.sampleRate, pace = 1.0),
                ReceiveOptions(captureThreadPriority = null),
            )
            stream.stop() // before start: a no-op
            stream.start()
            stream.stop()
            stream.stop()
            stream.close()
            stream.close()
            val refused = try {
                stream.start()
                false
            } catch (_: IllegalStateException) {
                true
            }
            check(refused) { "start after close was accepted" }
            check(stream.state == ReceiveStream.State.CLOSED)
            "state=${stream.state}"
        }
        case("transmit_queue_full_is_reported") {
            val out = File(context.filesDir, "$requestId.queue.f32")
            val stream = TransmitStream(
                NativeTxEngine(TxLimits(maxQueueMessages = 2, preparedSlots = 1, maxQueueBytes = 2L * profile.payloadBytes)),
                FilePcmRender(out, profile.sampleRate, pace = 0.05),
                TransmitOptions(renderThreadPriority = null),
            )
            try {
                stream.start()
                stream.send(profile.id, ByteArray(16) { 1 })
                stream.send(profile.id, ByteArray(16) { 2 })
                val status = try {
                    stream.send(profile.id, ByteArray(16) { 3 })
                    CyrinxStatus.OK
                } catch (e: CyrinxException) {
                    e.status
                }
                check(status == CyrinxStatus.BUSY) { "third send returned ${CyrinxStatus.name(status)}" }
                "third_send=${CyrinxStatus.name(status)}"
            } finally {
                stream.close()
                out.delete()
            }
        }
        case("transmit_to_file_then_receive") {
            val out = File(context.filesDir, "$requestId.roundtrip.f32")
            val payloads = List(2) { StreamPayloads.generate(7, it, profile.payloadBytes) }
            val tx = TransmitStream(
                NativeTxEngine(TxLimits(maxQueueBytes = 8L * profile.payloadBytes)),
                FilePcmRender(out, profile.sampleRate, pace = 8.0),
                TransmitOptions(renderThreadPriority = null),
            )
            var completed = 0
            try {
                tx.start()
                payloads.forEach { tx.send(profile.id, it) }
                val deadline = System.nanoTime() + 120_000_000_000L
                while (completed < payloads.size && System.nanoTime() < deadline) {
                    val event = tx.poll(100) ?: continue
                    if (event.kind == TxEvent.Kind.COMPLETED) completed += 1
                    check(event.kind != TxEvent.Kind.CANCELLED) { "message cancelled" }
                }
                tx.stop()
            } finally {
                tx.close()
            }
            check(completed == payloads.size) { "completed $completed" }
            val (events, _) = decode(profile, out, ReceiveOptions(captureThreadPriority = null, backpressureFrames = 48_000))
            out.delete()
            val got = events.filterIsInstance<RxEvent.Frame>().map { sha256Hex(it.payload) }
            check(got == payloads.map { sha256Hex(it) }) { "decoded ${got.size} frames that differ from the payloads sent" }
            "frames=${got.size} identical"
        }
        log("stream_selftest done: request=$requestId passed=$passed failed=$failed")
    }

    private fun case(name: String, body: () -> String) {
        try {
            val detail = body()
            passed += 1
            log("stream_selftest case: request=$requestId name=$name passed=true $detail")
        } catch (t: Throwable) {
            failed += 1
            log("stream_selftest case: request=$requestId name=$name passed=false ${t.javaClass.simpleName}: ${t.message}")
        }
    }

    private fun decode(
        profile: CyrinxProfile,
        file: File,
        options: ReceiveOptions,
        consumerDelayMillis: Long = 0,
        shortReadEvery: Int = 0,
    ): Pair<List<RxEvent>, ReceiveStream> {
        val stream = ReceiveStream(
            NativeRxEngine(profile, 1),
            FilePcmCapture(file, 1, profile.sampleRate, shortReadEvery = shortReadEvery),
            options,
        )
        val events = ArrayList<RxEvent>()
        try {
            stream.start()
            while (true) {
                val event = stream.poll(50)
                if (event != null) {
                    events += event
                    if (consumerDelayMillis > 0) Thread.sleep(consumerDelayMillis)
                    continue
                }
                if (stream.awaitWorker(0)) {
                    drainInto(stream, events)
                    break
                }
            }
            stream.stop()
        } finally {
            stream.close()
        }
        return events to stream
    }

    private fun drainInto(stream: ReceiveStream, events: MutableList<RxEvent>) {
        while (true) events += stream.poll(0) ?: break
    }
}
