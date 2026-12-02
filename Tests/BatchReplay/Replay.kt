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
    /** Faults the probe applies to its own call, in the order of REPLAY_FAULT_* in Profiles.h. */
    private val FAULTS = listOf("none", "stale-hash", "wrong-abi", "undersized-prefix", "short-capacity")

    external fun profileIDs(): IntArray
    external fun allProfileIDs(): IntArray
    external fun everyProfileID(): IntArray
    external fun encode(profile: Int, payload: ByteArray): FloatArray
    external fun decode(profile: Int, primary: FloatArray, secondary: FloatArray?, interleaved: Boolean,
                        fixture: Boolean, fault: Int): Decoded

    private fun mono(profile: Int, samples: FloatArray) = decode(profile, samples, null, false, false, 0)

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
                val capacity = mono(id, encode(id, byteArrayOf())).payload.size
                val source = java.util.Random(id.toLong()).let { rng -> ByteArray(capacity).also { rng.nextBytes(it) } }
                val result = mono(id, encode(id, source))
                check(result.status == 0 && result.mask.all { it == 1.toByte() } && result.payload.contentEquals(source))
                check(result.counts[0] == id && result.counts[3] == result.mask.size)
                check(result.counts[4] == result.mask.size && result.counts[5] == result.mask.size)
                check(result.sizes[0] == capacity.toLong() && result.sizes[3] == capacity.toLong())
                // An empty payload is a frame of zero bytes. A scrambled profile carries it whole;
                // its unscrambled parent recovers none of it.
                val empty = mono(id, encode(id, byteArrayOf()))
                check(empty.status == 0 && empty.counts[0] == id)
                if (id > 5) check(empty.mask.all { it == 1.toByte() } && empty.payload.all { it == 0.toByte() })
                else check(empty.mask.all { it == 0.toByte() })
            }
            check(runCatching { encode(-1, byteArrayOf()) }.exceptionOrNull() is IllegalArgumentException)
            // Interleaved audio in two arrays at once names no layout.
            check(runCatching { decode(1, floatArrayOf(0f), floatArrayOf(0f), true, false, 0) }
                .exceptionOrNull() is IllegalArgumentException)
            val rejected = mono(1, floatArrayOf(0f))
            check(rejected.status == -1 && rejected.mask.isEmpty() && rejected.payload.isEmpty())
            val unknown = mono(11, floatArrayOf(0f))
            check(unknown.status == -11 && unknown.mask.isEmpty() && unknown.counts.all { it == 0 })
            print("registry OK")
            return
        }
        val data = File(args[2]).readBytes()
        require(data.isNotEmpty() && data.size % 4 == 0)
        val buffer = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        val samples = FloatArray(buffer.remaining())
        buffer.get(samples)
        // "1" is one channel, "2" two interleaved, "planar" the first half then the second.
        val layout = args[3]
        require(layout in setOf("1", "2", "planar"))
        require(layout != "planar" || samples.size % 2 == 0)
        val fault = FAULTS.indexOf(args.getOrElse(4) { "none" })
        require(fault >= 0 && args.size <= 5)
        // "registered:<id>" names a profile in the library's registry; a bare number names one of
        // the runner's own test geometries (Tests/BatchReplay/Profiles.h).
        val registered = args[1].removePrefix("registered:")
        val fixture = registered == args[1]
        val digits = (if (fixture) args[1] else registered).also { require(it.isNotEmpty() && it.all(Char::isDigit)) }
        // A registered ID is the registry's unsigned 32-bit key, carried to C as its bit pattern;
        // one that does not fit is refused, as C and Swift refuse it.
        val key = if (fixture) digits.toInt() else digits.toUInt().toInt()
        val result = if (layout == "planar") {
            val half = samples.size / 2
            decode(key, samples.copyOfRange(0, half), samples.copyOfRange(half, samples.size), false, fixture, fault)
        } else {
            decode(key, samples, null, layout == "2", fixture, fault)
        }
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
