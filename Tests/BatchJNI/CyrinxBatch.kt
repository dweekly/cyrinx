package cyrinx.batch

import java.nio.ByteBuffer
import java.nio.ByteOrder

/** A C status the binding reports as an exception: `status` is the unmodified `CYRINX_STATUS_*` value. */
open class CyrinxStatusException(val status: Int, message: String) : RuntimeException("$message (status $status)")

/** The decoder read the capture and could not produce an ordered result. `result` holds the
 *  evidence the C core retained: profile, selection, input evidence and metrics, nothing produced. */
class DecodeFailedException(val result: BatchResult) : CyrinxStatusException(BatchResult.DECODE_FAILED, "decode failed")

/** A validated profile, scrambled or not, as the C registry describes it. Integer codes are the C
 *  values, passed through unchanged so a value added by a later C version survives. */
class BatchProfile internal constructor(ints: IntArray, doubles: DoubleArray, identity: ByteArray,
                                        val frameSampleCount: Long, val payloadByteCount: Long) {
    val id = ints[0]
    val classification = ints[1]
    val modulation = ints[2]
    val codeRate = ints[3]
    val fftSize = ints[4]
    val cyclicPrefix = ints[5]
    val sampleRate = ints[6]
    val pilotEvery = ints[7]
    val symbolCount = ints[8]
    val blockCount = ints[9]
    val payloadScrambler = ints[10]
    /** The C receiver code the profile names: 0 for the released receiver, or the clock-corrected one
     *  for desk profiles 11 to 15. */
    val receiver = ints[11]
    val lowFrequencyHz = doubles[0]
    val highFrequencyHz = doubles[1]
    val amplitude = doubles[2]
    val clipSigma = doubles[3]
    val chirpStartHz = doubles[4]
    val chirpEndHz = doubles[5]
    private val identityBytes = identity.copyOf()
    /** The profile's identity digest; a copy, so a caller cannot change the profile it names. */
    val identitySha256: ByteArray get() = identityBytes.copyOf()

    internal val fields = Triple(ints.copyOf(), doubles.copyOf(), identity.copyOf())

    /** The same fields with another identity digest: a profile the C core must refuse as stale
     *  unless the digest is the one its fields hash to. For tests of that refusal. */
    fun withIdentity(digest: ByteArray): BatchProfile {
        require(digest.size == 32) { "an identity digest is 32 bytes" }
        return BatchProfile(fields.first, fields.second, digest, frameSampleCount, payloadByteCount)
    }

    companion object {
        /** Every registered profile, the unscrambled ones first. */
        fun registered(): List<BatchProfile> = (0 until Native.profileCount()).map { Native.profileAt(it) }

        /** A registered profile by its ID; a negative Int stands for the unsigned key with the same
         *  bits. An ID that is not registered throws
         *  CyrinxStatusException with status CYRINX_STATUS_ERR_NOT_FOUND (-11). */
        fun byId(id: Int): BatchProfile = Native.profileById(id)

        /** As byId(Int), for the registry's whole unsigned 32-bit key space. */
        fun byId(id: UInt): BatchProfile = Native.profileById(id.toInt())
    }
}

/** One decode as the C core reported it. `blockValidity` has one byte per block in payload order,
 *  1 for a CRC-valid block; `payload` is the whole frame payload. Both are empty when the decode
 *  failed. Every array is a fresh copy the caller owns. */
class BatchResult internal constructor(val resultVersion: Int, val status: Int, identity: ByteArray, counts: IntArray,
                                       sizes: LongArray, metrics: DoubleArray, val blockValidity: ByteArray,
                                       val payload: ByteArray) {
    val profileIdentitySha256: ByteArray = identity
    val profileId = counts[0]
    val selectedReceiver = counts[1]
    val selectionReason = counts[2]
    val blocksTotal = counts[3]
    val blocksOk = counts[4]
    val blockValidityRequired = counts[5]
    val clippingEvidence = counts[6]
    val nonfiniteEvidence = counts[7]
    val payloadBytesRequired = sizes[0]
    val logicalFrameSamples = sizes[1]
    val logicalSamplesDecoded = sizes[2]
    val payloadBytesProduced = sizes[3]
    val samplesProduced = sizes[4]
    val evmRms = metrics[0]
    val primaryHoldoutPilotRms = metrics[1]
    val mrcHoldoutPilotRms = metrics[2]

    companion object {
        const val DECODE_FAILED = -10
        /** The result version this binding reads. A result of any other version is refused. */
        const val VERSION = 1
    }
}

/** A profile opened for encoding and decoding. It owns native memory sized for the profile, freed
 *  by close(). close() may be called any number of times; any other call after it throws
 *  IllegalStateException. One session may be used from several threads: calls are serialized.
 *
 *  Opening validates the profile: a stale identity, or fields the C core refuses, throws
 *  CyrinxStatusException with the C status. */
class BatchSession(val profile: BatchProfile) : AutoCloseable {
    private var handle: Long = profile.fields.let { (ints, doubles, identity) -> Native.open(ints, doubles, identity) }

    private fun <T> using(body: (Long) -> T): T = synchronized(this) {
        check(handle != 0L) { "the session is closed" }
        body(handle)
    }

    /** One frame. A payload shorter than the profile's capacity is followed by zero bytes. */
    fun encode(payload: ByteArray): FloatArray = using { Native.encode(it, payload) }

    /** Decode one channel, or two interleaved channels, held in a float array. */
    fun decode(samples: FloatArray, interleaved: Boolean = false): BatchResult =
        using { finish(Native.decode(it, null, samples, null, null, interleaved)) }

    /** Decode two channels held in separate float arrays. */
    fun decode(primary: FloatArray, secondary: FloatArray): BatchResult =
        using { finish(Native.decode(it, null, primary, null, secondary, false)) }

    /** Decode from direct buffers of native-order floats, read in place for the length of the call.
     *  With `interleaved` the primary buffer holds both channels and `secondary` must be null.
     *  The whole capacity of each buffer is read; position and limit are not consulted. */
    fun decode(primary: ByteBuffer, secondary: ByteBuffer? = null, interleaved: Boolean = false): BatchResult =
        // A closed session is reported before the arguments are judged, as by every other call.
        using { handle ->
            require(!(interleaved && secondary != null)) { "interleaved channels share one buffer" }
            for (buffer in listOfNotNull(primary, secondary)) {
                require(buffer.isDirect) { "a heap buffer cannot be read in place; pass a FloatArray" }
                require(buffer.order() == ByteOrder.nativeOrder()) { "samples must be in native byte order" }
                require(buffer.capacity() % 4 == 0) { "a buffer of floats holds whole floats" }
            }
            finish(Native.decode(handle, primary, null, secondary, null, interleaved))
        }

    private fun finish(result: BatchResult): BatchResult {
        if (result.status == BatchResult.DECODE_FAILED) throw DecodeFailedException(result)
        return result
    }

    override fun close() = synchronized(this) {
        if (handle != 0L) Native.close(handle)
        handle = 0L
    }
}

/** The native entry points. Internal: callers use BatchProfile and BatchSession. */
internal object Native {
    @JvmStatic external fun profileCount(): Int
    @JvmStatic external fun profileAt(index: Int): BatchProfile
    @JvmStatic external fun profileById(id: Int): BatchProfile
    /** One of the replay's fixed test geometries (Tests/BatchReplay/Profiles.h), for the replay probe. */
    @JvmStatic external fun testGeometry(key: Int): BatchProfile
    @JvmStatic external fun open(ints: IntArray, doubles: DoubleArray, identity: ByteArray): Long
    @JvmStatic external fun close(handle: Long)
    @JvmStatic external fun encode(handle: Long, payload: ByteArray): FloatArray
    @JvmStatic external fun decode(handle: Long, primaryBuffer: ByteBuffer?, primaryArray: FloatArray?,
                                   secondaryBuffer: ByteBuffer?, secondaryArray: FloatArray?,
                                   interleaved: Boolean): BatchResult
    /** Test hooks: report `resultVersion` in place of the C core's (-1 for off), and fail the
     *  binding's own allocations after `allocations` more succeed (-1 for never). */
    @JvmStatic external fun setTestHooks(resultVersion: Int, allocations: Int)
}
