package com.dweekly.cyrinx.audio

import java.nio.ByteBuffer

/**
 * The JNI surface of the C live link (cyrinx_link.h) in libcyrinx_audio.so; see
 * src/main/cpp/cyrinx_link_jni.c for the array layouts. Callers use [LiveLink].
 */
internal object LinkNative {
    const val EVENT_LONGS = 22
    const val SNAPSHOT_LONGS = 25
    const val MAILBOX_LONGS = 5

    @JvmStatic external fun linkCreate(
        bearer: Int,
        txProfile: Int,
        rxProfile: Int,
        secondRxProfile: Int,
        channels: Int,
        geometry: Int,
        seed: Long,
        maxMessage: Int,
        outHandle: LongArray,
    ): Int

    @JvmStatic external fun linkDestroy(handle: Long)

    @JvmStatic external fun linkBindCapture(handle: Long, buffer: ByteBuffer, encoding: Int, capacityFrames: Int): Int

    @JvmStatic external fun linkBindRender(handle: Long, buffer: ByteBuffer, encoding: Int, capacityFrames: Int): Int

    @JvmStatic external fun linkPush(handle: Long, frames: Int): Int

    @JvmStatic external fun linkDeclareGap(handle: Long, missing: Long): Int

    @JvmStatic external fun linkRender(handle: Long, frames: Int): Int

    @JvmStatic external fun linkStart(handle: Long): Int

    @JvmStatic external fun linkStop(handle: Long): Int

    @JvmStatic external fun linkDisconnect(handle: Long): Int

    @JvmStatic external fun linkSend(
        handle: Long,
        connection: Long,
        payload: ByteArray,
        flags: Int,
        outCommand: LongArray,
    ): Int

    @JvmStatic external fun linkCancel(handle: Long, transfer: Long): Int

    @JvmStatic external fun linkService(handle: Long): Int

    @JvmStatic external fun linkPollEvent(handle: Long, out: LongArray, sha256: ByteArray): Int

    @JvmStatic external fun linkMailboxPeek(handle: Long, out: LongArray): Int

    @JvmStatic external fun linkClaim(handle: Long, transfer: Long, out: ByteArray, outLength: IntArray): Int

    @JvmStatic external fun linkSnapshot(handle: Long, out: LongArray): Int
}
