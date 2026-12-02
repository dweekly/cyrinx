package com.dweekly.cyrinxhil

import java.security.MessageDigest

/**
 * Deterministic test payloads shared with the host scripts (scripts/android_stream.py), so a
 * host can check decoded bytes without any signal processing: payload(seed, index, length) is
 * the first `length` bytes of SHA-256("cyrinx-stream-payload-v1" || seed || index || counter)
 * for counter = 0, 1, 2, ..., with seed as 8 bytes and index and counter as 4 bytes, all
 * little-endian.
 */
object StreamPayloads {
    private val DOMAIN = "cyrinx-stream-payload-v1".toByteArray(Charsets.US_ASCII)

    fun generate(seed: Long, index: Int, length: Int): ByteArray {
        require(length >= 0)
        val out = ByteArray(length)
        val digest = MessageDigest.getInstance("SHA-256")
        var counter = 0
        var offset = 0
        while (offset < length) {
            digest.reset()
            digest.update(DOMAIN)
            digest.update(le(seed, 8))
            digest.update(le(index.toLong(), 4))
            digest.update(le(counter.toLong(), 4))
            val block = digest.digest()
            val n = minOf(block.size, length - offset)
            System.arraycopy(block, 0, out, offset, n)
            offset += n
            counter += 1
        }
        return out
    }

    private fun le(value: Long, bytes: Int): ByteArray = ByteArray(bytes) { ((value ushr (8 * it)) and 0xFF).toByte() }
}
