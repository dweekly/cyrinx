package com.dweekly.cyrinx.audio

import java.nio.ByteBuffer

/**
 * The receiver operations the stream threads call, in the C threading roles: [bind], [reset]
 * and [destroy] are exclusive; [push] and [declareGap] are the producer (capture thread);
 * [process], [drain] and [snapshot] are the worker. [NativeRxEngine] is the shipping
 * implementation; the JVM tests substitute a fake to exercise the threads and lifecycle.
 */
interface RxEngine {
    val channels: Int

    fun bind(buffer: ByteBuffer, encoding: PcmEncoding, capacityFrames: Int)

    /** Push frames from the bound buffer. Returns the C status. */
    fun push(frames: Int): Int

    fun declareGap(missingFrames: Long): Int

    fun process(): Int

    /** The oldest queued event, or null when the queue is empty. */
    fun drain(): RxEvent?

    fun snapshot(): RxSnapshot

    fun reset()

    fun destroy()
}

/**
 * Transmitter operations by C role: [bind], [reset] and [destroy] are exclusive (no other call in
 * progress, [render] included); [render] is the render thread; the rest are the control thread.
 */
interface TxEngine {
    fun bind(buffer: ByteBuffer, encoding: PcmEncoding, capacityFrames: Int)

    /** Render frames into the bound buffer. Returns the C status. */
    fun render(frames: Int): Int

    /** Returns the message handle, or throws [CyrinxException] (BUSY means the queue is full). */
    fun enqueue(profileId: Int, payload: ByteArray): Long

    /** Returns the prepared message handle, or null when nothing awaits preparation or no slot is free. */
    fun prepare(): Long?

    fun cancel(message: Long): Int

    fun flush(): Int

    fun pollEvent(): TxEvent?

    fun snapshot(): TxSnapshot

    fun reset(): Int

    fun destroy()
}

enum class PcmEncoding(val nativeCode: Int, val bytesPerSample: Int) {
    FLOAT(CyrinxNative.BUFFER_FLOAT, 4),
    PCM16(CyrinxNative.BUFFER_PCM16, 2),
}

/** Receiver limits passed to cyrinx_stream_rx_create; zero selects the C default. */
data class RxLimits(
    val ingressFrames: Long = 0,
    val historyFrames: Long = 0,
    val maxQueuedEvents: Int = 0,
    val detectionThreshold: Double = 0.0,
)

class NativeRxEngine(val profile: CyrinxProfile, override val channels: Int, limits: RxLimits = RxLimits()) :
    RxEngine {
    private val handle: Long
    private val meta = LongArray(CyrinxNative.RX_EVENT_LONGS)
    private val metrics = DoubleArray(CyrinxNative.RX_EVENT_DOUBLES)
    private var payload = ByteArray(profile.payloadBytes)
    private var mask = ByteArray(profile.blockCount)
    private val identity = ByteArray(32)
    private val snapshotValues = LongArray(CyrinxNative.RX_SNAPSHOT_LONGS)
    private var destroyed = false

    init {
        CyrinxNative.load()
        val out = LongArray(1)
        checkStatus(
            CyrinxNative.rxCreate(
                profile.id, channels, limits.ingressFrames, limits.historyFrames, limits.maxQueuedEvents,
                limits.detectionThreshold, out,
            ),
            "receiver create (profile ${profile.id}, $channels channels)",
        )
        handle = out[0]
    }

    override fun bind(buffer: ByteBuffer, encoding: PcmEncoding, capacityFrames: Int) {
        require(buffer.isDirect) { "the capture buffer must be direct" }
        checkStatus(CyrinxNative.rxBindBuffer(handle, buffer, encoding.nativeCode, capacityFrames), "receiver bind")
    }

    override fun push(frames: Int): Int = CyrinxNative.rxPush(handle, frames)

    override fun declareGap(missingFrames: Long): Int = CyrinxNative.rxDeclareGap(handle, missingFrames)

    override fun process(): Int = CyrinxNative.rxProcess(handle)

    override fun drain(): RxEvent? {
        while (true) {
            when (val status = CyrinxNative.rxDrain(handle, meta, metrics, payload, mask, identity)) {
                CyrinxStatus.OK -> return RxEvent.fromNative(meta, metrics, payload, mask, identity)
                CyrinxStatus.NOT_FOUND -> return null
                CyrinxStatus.BUFFER_TOO_SMALL -> {
                    // The event stays queued; grow on the worker and read it again.
                    payload = ByteArray(maxOf(payload.size, meta[16].toInt()))
                    mask = ByteArray(maxOf(mask.size, meta[5].toInt()))
                }
                else -> throw CyrinxException(status, "receiver drain")
            }
        }
    }

    override fun snapshot(): RxSnapshot {
        checkStatus(CyrinxNative.rxSnapshot(handle, snapshotValues), "receiver snapshot")
        return RxSnapshot.fromNative(snapshotValues)
    }

    override fun reset() = checkStatus(CyrinxNative.rxReset(handle), "receiver reset")

    override fun destroy() {
        if (!destroyed) {
            destroyed = true
            CyrinxNative.rxDestroy(handle)
        }
    }
}

/**
 * Transmitter limits passed to cyrinx_stream_tx_create (cyrinx_stream_tx.h has the ranges). The
 * silences are in samples. At 48 kHz the defaults are 100 ms before a message that starts from idle,
 * 250 ms before one that directly follows another, and 100 ms after every completed message.
 */
data class TxLimits(
    val maxQueueMessages: Int = 8,
    val preparedSlots: Int = 2,
    /** Room for eight of the largest frame payloads (43,264 bytes). */
    val maxQueueBytes: Long = 8L * 43264,
    val leadInSamples: Int = 4800,
    val gapSamples: Int = 12000,
    val transitionGapSamples: Int = 12000,
    val tailSamples: Int = 4800,
)

class NativeTxEngine(limits: TxLimits = TxLimits()) : TxEngine {
    private val handle: Long
    private val out = LongArray(1)
    private val eventValues = LongArray(CyrinxNative.TX_EVENT_LONGS)
    private val snapshotValues = LongArray(CyrinxNative.TX_SNAPSHOT_LONGS)
    private var destroyed = false

    init {
        CyrinxNative.load()
        val created = LongArray(1)
        checkStatus(
            CyrinxNative.txCreate(
                limits.maxQueueMessages, limits.preparedSlots, limits.maxQueueBytes, limits.leadInSamples,
                limits.gapSamples, limits.transitionGapSamples, limits.tailSamples, created,
            ),
            "transmitter create",
        )
        handle = created[0]
    }

    override fun bind(buffer: ByteBuffer, encoding: PcmEncoding, capacityFrames: Int) {
        require(buffer.isDirect) { "the render buffer must be direct" }
        checkStatus(CyrinxNative.txBindBuffer(handle, buffer, encoding.nativeCode, capacityFrames), "transmitter bind")
    }

    override fun render(frames: Int): Int = CyrinxNative.txRender(handle, frames)

    override fun enqueue(profileId: Int, payload: ByteArray): Long {
        checkStatus(CyrinxNative.txEnqueue(handle, profileId, payload, out), "transmitter enqueue")
        return out[0]
    }

    override fun prepare(): Long? = when (val status = CyrinxNative.txPrepare(handle, out)) {
        CyrinxStatus.OK -> out[0]
        CyrinxStatus.NOT_FOUND, CyrinxStatus.BUSY -> null
        else -> throw CyrinxException(status, "transmitter prepare")
    }

    override fun cancel(message: Long): Int = CyrinxNative.txCancel(handle, message)

    override fun flush(): Int = CyrinxNative.txFlush(handle)

    override fun pollEvent(): TxEvent? = when (val status = CyrinxNative.txPollEvent(handle, eventValues)) {
        CyrinxStatus.OK -> TxEvent.fromNative(eventValues)
        CyrinxStatus.NOT_FOUND -> null
        else -> throw CyrinxException(status, "transmitter poll")
    }

    override fun snapshot(): TxSnapshot {
        checkStatus(CyrinxNative.txSnapshot(handle, snapshotValues), "transmitter snapshot")
        return TxSnapshot.fromNative(snapshotValues)
    }

    override fun reset(): Int = CyrinxNative.txReset(handle)

    override fun destroy() {
        if (!destroyed) {
            destroyed = true
            CyrinxNative.txDestroy(handle)
        }
    }
}
