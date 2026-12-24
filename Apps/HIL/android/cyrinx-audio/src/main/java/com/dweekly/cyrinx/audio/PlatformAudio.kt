package com.dweekly.cyrinx.audio

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRouting
import android.media.AudioTimestamp
import android.media.AudioTrack
import android.os.Build
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean

/** Capture could not be opened; [reason] is stable for logs and tests. */
class CaptureUnavailableException(val reason: Reason, message: String) : RuntimeException(message) {
    enum class Reason { PERMISSION_DENIED, NO_SOURCE_INITIALIZED, RATE_MISMATCH, CHANNEL_MISMATCH }
}

/** Requested capture: an explicit source, channel count and the profile's sample rate. */
data class CaptureRequest(
    val sampleRate: Int,
    val channels: Int,
    val source: CaptureSource = CaptureSource.UNPROCESSED,
    /** Try the other sources of [CaptureSourcePolicy] when [source] is unsupported or does not open.
     * One that opens at the wrong rate or channel count is an error, not a reason to try another. */
    val allowSourceFallback: Boolean = true,
    /** Float is preferred: the C core takes float, so PCM16 adds a quantization step. */
    val encodings: List<PcmEncoding> = listOf(PcmEncoding.FLOAT, PcmEncoding.PCM16),
    /** Platform buffer, in multiples of the minimum buffer size. */
    val bufferMultiple: Int = 4,
)

/**
 * The microphone through AudioRecord. [open] tries the request's sources and encodings in
 * order and records every attempt; it never changes the sample rate or channel count it was
 * asked for (a mismatch is an error, not a silent resample or downmix).
 */
class AudioRecordCapture private constructor(
    private val record: AudioRecord,
    override val encoding: PcmEncoding,
    val requested: CaptureRequest,
    val realizedSource: CaptureSource,
    val attempts: List<String>,
    val unprocessedSupported: Boolean?,
) : PcmCapture {
    override val channels: Int = record.channelCount
    override val sampleRate: Int = record.sampleRate
    override val bufferFrames: Int = record.bufferSizeInFrames
    private val timestamp = AudioTimestamp()
    private val routeChanged = AtomicBoolean(false)
    private val routingListener = AudioRouting.OnRoutingChangedListener { routeChanged.set(true) }
    private var startDevice: String = "none"

    override fun start() {
        record.addOnRoutingChangedListener(routingListener, null)
        record.startRecording()
        check(record.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
            "AudioRecord did not enter RECORDSTATE_RECORDING"
        }
        startDevice = describeDevice(record.routedDevice)
    }

    override fun read(buffer: ByteBuffer, frames: Int): Int {
        val bytesPerFrame = channels * encoding.bytesPerSample
        val n = record.read(buffer, frames * bytesPerFrame, AudioRecord.READ_BLOCKING)
        return if (n < 0) n else n / bytesPerFrame
    }

    override fun framePosition(): Long =
        if (record.getTimestamp(timestamp, AudioTimestamp.TIMEBASE_MONOTONIC) == AudioRecord.SUCCESS) {
            timestamp.framePosition
        } else {
            -1
        }

    override fun consumeRouteChange(): Boolean = routeChanged.getAndSet(false)

    override fun stop() {
        if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) record.stop()
        record.removeOnRoutingChangedListener(routingListener)
    }

    // The platform object cannot be queried once released, so the last description is kept.
    @Volatile private var describedAtRelease: Map<String, String>? = null

    override fun release() {
        if (describedAtRelease != null) return
        describedAtRelease = describe()
        record.removeOnRoutingChangedListener(routingListener)
        record.release()
    }

    override fun describe(): Map<String, String> {
        describedAtRelease?.let { return it }
        val format = record.format
        return linkedMapOf(
            "kind" to "audio_record",
            "requested_source" to requested.source.label,
            "realized_source" to realizedSource.label,
            "source_fallback" to (realizedSource != requested.source).toString(),
            "unprocessed_supported" to (unprocessedSupported?.toString() ?: "unknown"),
            "attempts" to attempts.joinToString(";"),
            "audio_source" to record.audioSource.toString(),
            "sample_rate" to record.sampleRate.toString(),
            "channels" to record.channelCount.toString(),
            "channel_mask" to "0x" + format.channelMask.toString(16),
            "channel_index_mask" to "0x" + format.channelIndexMask.toString(16),
            "encoding" to encoding.name,
            "buffer_frames" to record.bufferSizeInFrames.toString(),
            "session" to record.audioSessionId.toString(),
            "device_at_start" to startDevice,
            "device_now" to describeDevice(record.routedDevice),
        )
    }

    companion object {
        /**
         * Open capture for [request]. Throws [CaptureUnavailableException] with
         * PERMISSION_DENIED before touching AudioRecord when RECORD_AUDIO is not granted.
         */
        fun open(context: Context, request: CaptureRequest): AudioRecordCapture {
            if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                throw CaptureUnavailableException(
                    CaptureUnavailableException.Reason.PERMISSION_DENIED,
                    "RECORD_AUDIO not granted",
                )
            }
            require(request.channels == 1 || request.channels == 2) { "channels must be 1 or 2" }
            val manager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val unprocessed = manager.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED)
                ?.let { it.equals("true", ignoreCase = true) }
            val mask = if (request.channels == 2) AudioFormat.CHANNEL_IN_STEREO else AudioFormat.CHANNEL_IN_MONO
            val attempts = ArrayList<String>()
            for (candidate in CaptureSourcePolicy.candidates(request.source, request.allowSourceFallback, unprocessed)) {
                if (candidate.skipReason != null) {
                    attempts += "${candidate.source.label}:skipped(${candidate.skipReason})"
                    continue
                }
                for (encoding in request.encodings) {
                    val platformEncoding = platformEncoding(encoding)
                    val min = AudioRecord.getMinBufferSize(request.sampleRate, mask, platformEncoding)
                    if (min <= 0) {
                        attempts += "${candidate.source.label}/${encoding.name}:min_buffer=$min"
                        continue
                    }
                    val record = try {
                        @Suppress("MissingPermission")
                        AudioRecord(
                            candidate.source.platformValue, request.sampleRate, mask, platformEncoding,
                            min * request.bufferMultiple,
                        )
                    } catch (t: Throwable) {
                        attempts += "${candidate.source.label}/${encoding.name}:${t.javaClass.simpleName}"
                        continue
                    }
                    if (record.state != AudioRecord.STATE_INITIALIZED) {
                        record.release()
                        attempts += "${candidate.source.label}/${encoding.name}:not_initialized"
                        continue
                    }
                    if (record.sampleRate != request.sampleRate) {
                        val got = record.sampleRate
                        record.release()
                        throw CaptureUnavailableException(
                            CaptureUnavailableException.Reason.RATE_MISMATCH,
                            "requested ${request.sampleRate} Hz, AudioRecord realized $got Hz",
                        )
                    }
                    if (record.channelCount != request.channels) {
                        val got = record.channelCount
                        record.release()
                        throw CaptureUnavailableException(
                            CaptureUnavailableException.Reason.CHANNEL_MISMATCH,
                            "requested ${request.channels} channels, AudioRecord realized $got",
                        )
                    }
                    attempts += "${candidate.source.label}/${encoding.name}:ok"
                    return AudioRecordCapture(record, encoding, request, candidate.source, attempts, unprocessed)
                }
            }
            throw CaptureUnavailableException(
                CaptureUnavailableException.Reason.NO_SOURCE_INITIALIZED,
                "no source initialized: ${attempts.joinToString(";")}",
            )
        }
    }
}

/**
 * Requested playback: mono at the profile's rate, with explicit usage.
 *
 * [bufferMultiple] and [maxBufferMultiple] are in units of the platform's minimum buffer. The
 * queue starts at the first and grows towards the second, one minimum at a time, when the
 * platform reports an underrun ([PlaybackQueue]). Everything queued is delay before a
 * sound is heard. [performanceMode] is one of AudioTrack.PERFORMANCE_MODE_*. With NONE, Android
 * may put a media track on its power-saving output, which holds more sound of its own.
 */
data class RenderRequest(
    val sampleRate: Int,
    val usage: Int = AudioAttributes.USAGE_MEDIA,
    val contentType: Int = AudioAttributes.CONTENT_TYPE_UNKNOWN,
    val encodings: List<PcmEncoding> = listOf(PcmEncoding.FLOAT, PcmEncoding.PCM16),
    val bufferMultiple: Int = 2,
    val maxBufferMultiple: Int = 4,
    val performanceMode: Int = AudioTrack.PERFORMANCE_MODE_LOW_LATENCY,
) {
    init {
        require(bufferMultiple >= 1) { "bufferMultiple must be at least 1" }
        require(maxBufferMultiple in bufferMultiple..64) { "maxBufferMultiple must be bufferMultiple to 64" }
    }
}

/**
 * The speaker through a streaming AudioTrack, mono. Android reports the routed output device
 * but cannot prove which physical transducer emits; [describe] records what it reports and no
 * more.
 */
class AudioTrackRender private constructor(
    private val track: AudioTrack,
    override val encoding: PcmEncoding,
    val attempts: List<String>,
    private val minFrames: Int,
    private val queue: PlaybackQueue,
) : PcmRender {
    override val sampleRate: Int = track.sampleRate

    /** The queue limit the platform granted, in frames. It can grow while playing. */
    override val bufferFrames: Int get() = framesAtRelease ?: track.bufferSizeInFrames

    @Volatile private var framesAtRelease: Int? = null
    private val timestamp = AudioTimestamp()
    private val routeChanged = AtomicBoolean(false)
    private val routingListener = AudioRouting.OnRoutingChangedListener { routeChanged.set(true) }
    private var startDevice: String = "none"

    override fun start() {
        track.addOnRoutingChangedListener(routingListener, null)
        track.play()
        startDevice = describeDevice(track.routedDevice)
    }

    override fun write(buffer: ByteBuffer, frames: Int): Int {
        val bytes = frames * encoding.bytesPerSample
        buffer.clear()
        buffer.limit(bytes)
        // Before the write, so a longer queue is filled by this and the next blocks.
        queue.beforeWrite()
        val n = track.write(buffer, bytes, AudioTrack.WRITE_BLOCKING)
        return if (n < 0) n else n / encoding.bytesPerSample
    }

    override fun framePosition(): Long = if (track.getTimestamp(timestamp)) timestamp.framePosition else -1

    override fun underrunCount(): Int = track.underrunCount

    override fun consumeRouteChange(): Boolean = routeChanged.getAndSet(false)

    override fun stop() {
        if (track.playState != AudioTrack.PLAYSTATE_STOPPED) {
            track.pause()
            track.flush()
            track.stop()
        }
    }

    // The platform object cannot be queried once released, so the last description is kept.
    @Volatile private var describedAtRelease: Map<String, String>? = null

    override fun release() {
        if (describedAtRelease != null) return
        describedAtRelease = describe()
        framesAtRelease = track.bufferSizeInFrames
        track.removeOnRoutingChangedListener(routingListener)
        track.release()
    }

    override fun describe(): Map<String, String> {
        describedAtRelease?.let { return it }
        val format = track.format
        return linkedMapOf(
            "kind" to "audio_track",
            "attempts" to attempts.joinToString(";"),
            "sample_rate" to track.sampleRate.toString(),
            "channels" to track.channelCount.toString(),
            "channel_mask" to "0x" + format.channelMask.toString(16),
            "encoding" to encoding.name,
            "buffer_frames" to track.bufferSizeInFrames.toString(),
            "buffer_frames_at_start" to queue.framesAtStart.toString(),
            "buffer_capacity_frames" to track.bufferCapacityInFrames.toString(),
            "min_buffer_frames" to minFrames.toString(),
            "queue_raises" to queue.raises.toString(),
            "performance_mode" to track.performanceMode.toString(),
            "session" to track.audioSessionId.toString(),
            "playback_head" to track.playbackHeadPosition.toString(),
            "underruns" to underrunCount().toString(),
            "device_at_start" to startDevice,
            "device_now" to describeDevice(track.routedDevice),
        )
    }

    companion object {
        /**
         * Open playback for [request], trying its encodings in order. Throws
         * [IllegalStateException] listing every attempt when none opens at the requested rate.
         */
        fun open(request: RenderRequest): AudioTrackRender {
            val attempts = ArrayList<String>()
            for (encoding in request.encodings) {
                val platformEncoding = platformEncoding(encoding)
                val min = AudioTrack.getMinBufferSize(request.sampleRate, AudioFormat.CHANNEL_OUT_MONO, platformEncoding)
                if (min <= 0) {
                    attempts += "${encoding.name}:min_buffer=$min"
                    continue
                }
                val track = try {
                    AudioTrack.Builder()
                        .setAudioAttributes(
                            AudioAttributes.Builder().setUsage(request.usage).setContentType(request.contentType).build(),
                        )
                        .setAudioFormat(
                            AudioFormat.Builder().setSampleRate(request.sampleRate).setEncoding(platformEncoding)
                                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build(),
                        )
                        .setBufferSizeInBytes(min * request.maxBufferMultiple)
                        .setTransferMode(AudioTrack.MODE_STREAM)
                        .setPerformanceMode(request.performanceMode)
                        .build()
                } catch (t: Throwable) {
                    attempts += "${encoding.name}:${t.javaClass.simpleName}"
                    continue
                }
                if (track.state != AudioTrack.STATE_INITIALIZED || track.sampleRate != request.sampleRate) {
                    attempts += "${encoding.name}:not_initialized_or_rate=${track.sampleRate}"
                    track.release()
                    continue
                }
                attempts += "${encoding.name}:ok"
                val minFrames = min / encoding.bytesPerSample
                val queue = PlaybackQueue(
                    TrackQueue(track),
                    startFrames = minFrames * request.bufferMultiple,
                    stepFrames = minFrames,
                    maxFrames = minFrames * request.maxBufferMultiple,
                )
                return AudioTrackRender(track, encoding, attempts, minFrames, queue)
            }
            throw IllegalStateException("no AudioTrack initialized: ${attempts.joinToString(";")}")
        }
    }
}

private class TrackQueue(private val track: AudioTrack) : PlaybackQueueDevice {
    override val underrunCount: Int get() = track.underrunCount
    override val queueFrames: Int get() = track.bufferSizeInFrames
    override val capacityFrames: Int get() = track.bufferCapacityInFrames

    override fun requestQueueFrames(frames: Int) {
        track.setBufferSizeInFrames(frames)
    }
}

private fun platformEncoding(encoding: PcmEncoding): Int = when (encoding) {
    PcmEncoding.FLOAT -> AudioFormat.ENCODING_PCM_FLOAT
    PcmEncoding.PCM16 -> AudioFormat.ENCODING_PCM_16BIT
}

internal fun describeDevice(device: AudioDeviceInfo?): String {
    if (device == null) return "none"
    val rates = device.sampleRates.joinToString(",").ifEmpty { "any" }
    val counts = device.channelCounts.joinToString(",").ifEmpty { "any" }
    // AudioDeviceInfo.getAddress is API 28; minSdk is 26, so older phones report it as unavailable.
    val address = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) device.address else "unavailable"
    return "type=${device.type} id=${device.id} product=${device.productName} address=$address " +
        "rates=$rates counts=$counts"
}

/** [VolumeControl] over AudioManager's STREAM_MUSIC (media) volume. */
class MediaVolumeControl(context: Context) : VolumeControl {
    private val manager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    override fun current(): Int = manager.getStreamVolume(AudioManager.STREAM_MUSIC)

    override fun max(): Int = manager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)

    override fun set(index: Int) = manager.setStreamVolume(AudioManager.STREAM_MUSIC, index, 0)
}
