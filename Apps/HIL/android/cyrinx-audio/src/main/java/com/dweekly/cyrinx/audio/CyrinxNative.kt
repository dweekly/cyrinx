package com.dweekly.cyrinx.audio

import java.nio.ByteBuffer

/**
 * The JNI surface of libcyrinx_audio.so. Each function is one C call plus bounded copies; see
 * src/main/cpp/cyrinx_audio_jni.c for the array layouts. Handles are native pointers. Callers
 * outside this package use [LiveLink], or [ReceiveStream] and [TransmitStream].
 */
internal object CyrinxNative {
    const val BUFFER_FLOAT = 0
    const val BUFFER_PCM16 = 1
    const val BINDING_NOT_BOUND = -100

    const val PROFILE_INFO_LONGS = 8
    const val RX_EVENT_LONGS = 19
    const val RX_EVENT_DOUBLES = 3
    const val RX_SNAPSHOT_LONGS = 29
    const val TX_EVENT_LONGS = 12
    const val TX_SNAPSHOT_LONGS = 19

    @Volatile
    private var loaded = false

    fun load() {
        if (!loaded) {
            synchronized(this) {
                if (!loaded) {
                    System.loadLibrary("cyrinx_audio")
                    loaded = true
                }
            }
        }
    }

    @JvmStatic external fun profileIds(): IntArray

    @JvmStatic external fun profileInfo(id: Int, out: LongArray, identity: ByteArray): Int

    @JvmStatic external fun rxCreate(
        profileId: Int,
        channels: Int,
        ingressFrames: Long,
        historyFrames: Long,
        maxEvents: Int,
        threshold: Double,
        outHandle: LongArray,
    ): Int

    @JvmStatic external fun rxBindBuffer(handle: Long, buffer: ByteBuffer, encoding: Int, capacityFrames: Int): Int

    @JvmStatic external fun rxPush(handle: Long, frames: Int): Int

    @JvmStatic external fun rxDeclareGap(handle: Long, missing: Long): Int

    @JvmStatic external fun rxProcess(handle: Long): Int

    @JvmStatic external fun rxDrain(
        handle: Long,
        meta: LongArray,
        metrics: DoubleArray,
        payload: ByteArray,
        mask: ByteArray,
        identity: ByteArray,
    ): Int

    @JvmStatic external fun rxSnapshot(handle: Long, out: LongArray): Int

    @JvmStatic external fun rxReset(handle: Long): Int

    @JvmStatic external fun rxDestroy(handle: Long)

    @JvmStatic external fun txCreate(
        maxMessages: Int,
        preparedSlots: Int,
        maxBytes: Long,
        leadIn: Int,
        gap: Int,
        transitionGap: Int,
        tail: Int,
        outHandle: LongArray,
    ): Int

    @JvmStatic external fun txBindBuffer(handle: Long, buffer: ByteBuffer, encoding: Int, capacityFrames: Int): Int

    @JvmStatic external fun txRender(handle: Long, frames: Int): Int

    @JvmStatic external fun txEnqueue(handle: Long, profileId: Int, payload: ByteArray, outMessage: LongArray): Int

    @JvmStatic external fun txPrepare(handle: Long, outMessage: LongArray): Int

    @JvmStatic external fun txCancel(handle: Long, message: Long): Int

    @JvmStatic external fun txFlush(handle: Long): Int

    @JvmStatic external fun txPollEvent(handle: Long, out: LongArray): Int

    @JvmStatic external fun txSnapshot(handle: Long, out: LongArray): Int

    @JvmStatic external fun txReset(handle: Long): Int

    @JvmStatic external fun txDestroy(handle: Long)
}
