import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** One batch decode as the C core reported it. `counts` holds the profile ID, selected receiver,
 *  selection reason, total blocks, valid blocks, required validity capacity, clipping evidence
 *  and non-finite evidence; `sizes` the required payload capacity, samples in one frame, logical
 *  samples decoded and payload bytes produced; `metrics` the EVM and the two pilot residuals.
 *  A rejected capture has a non-zero status and empty mask and payload. */
class Decoded(val status: Int, val identity: ByteArray, val mask: ByteArray, val payload: ByteArray,
              val counts: IntArray, val sizes: LongArray, val metrics: DoubleArray)

object Replay {
    external fun profileIDs(): IntArray
    external fun allProfileIDs(): IntArray
    external fun everyProfileID(): IntArray
    external fun encode(profile: Int, payload: ByteArray): FloatArray
    external fun decode(profile: Int, samples: FloatArray, channels: Int, fixture: Boolean): Decoded

    @JvmStatic fun main(args: Array<String>) {
        System.load(args[0])
        if (args[1] == "registry") {
            // The first list is the one callers had before scrambled profiles existed; it must not grow.
            check(profileIDs().contentEquals(intArrayOf(1, 2, 3, 4, 5)))
            // The second, with the scrambled profiles, must not grow either; the third adds the desk
            // profiles, which name the clock-corrected receiver.
            check(allProfileIDs().contentEquals(IntArray(10) { it + 1 }))
            val ids = everyProfileID()
            check(ids.contentEquals(IntArray(15) { it + 1 }))
            for (id in ids) {
                val capacity = decode(id, encode(id, byteArrayOf()), 1, false).payload.size
                val source = java.util.Random(id.toLong()).let { rng -> ByteArray(capacity).also { rng.nextBytes(it) } }
                val result = decode(id, encode(id, source), 1, false)
                check(result.status == 0 && result.mask.all { it == 1.toByte() } && result.payload.contentEquals(source))
                check(result.counts[0] == id && result.counts[3] == result.mask.size)
                check(result.counts[4] == result.mask.size && result.counts[5] == result.mask.size)
                check(result.sizes[0] == capacity.toLong() && result.sizes[3] == capacity.toLong())
                // An empty payload is a frame of zero bytes. A scrambled profile carries it whole;
                // its unscrambled parent recovers none of it.
                val empty = decode(id, encode(id, byteArrayOf()), 1, false)
                check(empty.status == 0 && empty.counts[0] == id)
                if (id > 5) check(empty.mask.all { it == 1.toByte() } && empty.payload.all { it == 0.toByte() })
                else check(empty.mask.all { it == 0.toByte() })
            }
            check(runCatching { encode(-1, byteArrayOf()) }.exceptionOrNull() is IllegalArgumentException)
            check(runCatching { decode(1, floatArrayOf(0f), 2, false) }.exceptionOrNull() is IllegalArgumentException)
            val rejected = decode(1, floatArrayOf(0f), 1, false)
            check(rejected.status == -1 && rejected.mask.isEmpty() && rejected.payload.isEmpty())
            print("registry OK")
            return
        }
        val data = File(args[2]).readBytes()
        require(data.isNotEmpty() && data.size % 4 == 0)
        val buffer = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        val samples = FloatArray(buffer.remaining())
        buffer.get(samples)
        val channels = args[3].toInt()
        require(channels in 1..2 && samples.size % channels == 0)
        // "registered:<id>" names a profile in the library's registry; a bare number names one of
        // the runner's own test geometries (Tests/BatchReplay/Profiles.h).
        val registered = args[1].removePrefix("registered:")
        val result = if (registered != args[1]) decode(registered.toInt(), samples, channels, false)
                     else decode(args[1].toInt(), samples, channels, true)
        // The record layout is Tests/BatchReplay/Packet.h.
        val header = ByteBuffer.allocate(124).order(ByteOrder.LITTLE_ENDIAN)
        header.putInt(result.status).put(result.identity)
        result.counts.forEach { header.putInt(it) }
        result.sizes.forEach { header.putLong(it) }
        result.metrics.forEach { header.putDouble(it) }
        System.out.write(header.array())
        System.out.write(result.mask)
        System.out.write(result.payload)
        System.out.flush()
    }
}
