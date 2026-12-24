package cyrinx.batch

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** The replay probe for the test JNI binding: the same arguments and the same record
 *  (Tests/BatchReplay/Packet.h) as the other probes, produced only through the binding's public
 *  surface. `BindingReplay <library> <profile> <capture> <layout> [fault]`.
 *
 *  The binding sets each C structure's size and version itself and sizes its own outputs, so the
 *  wrong-ABI, undersized-prefix and short-capacity faults cannot be expressed through it; the probe
 *  refuses them and the replay list sets those cells aside. */
object BindingReplay {
    private fun record(status: Int, result: BatchResult?): ByteArray {
        val header = ByteBuffer.allocate(124).order(ByteOrder.LITTLE_ENDIAN)
        header.putInt(status)
        if (result == null) return header.array()
        header.put(result.profileIdentitySha256)
        for (value in listOf(result.profileId, result.selectedReceiver, result.selectionReason, result.blocksTotal,
                             result.blocksOk, result.blockValidityRequired, result.clippingEvidence,
                             result.nonfiniteEvidence)) header.putInt(value)
        for (value in listOf(result.payloadBytesRequired, result.logicalFrameSamples, result.logicalSamplesDecoded,
                             result.payloadBytesProduced)) header.putLong(value)
        for (value in listOf(result.evmRms, result.primaryHoldoutPilotRms, result.mrcHoldoutPilotRms)) {
            header.putDouble(value)
        }
        return header.array() + result.blockValidity + result.payload
    }

    private fun direct(samples: FloatArray): ByteBuffer =
        ByteBuffer.allocateDirect(samples.size * 4).order(ByteOrder.nativeOrder()).also { it.asFloatBuffer().put(samples) }

    @JvmStatic fun main(args: Array<String>) {
        System.load(args[0])
        require(args.size in 4..5)
        val fault = args.getOrElse(4) { "none" }
        require(fault == "none" || fault == "stale-hash") { "the binding cannot express the fault $fault" }
        val registered = args[1].removePrefix("registered:")
        val fixture = registered == args[1]
        require(registered.isNotEmpty() && registered.all(Char::isDigit))
        val data = File(args[2]).readBytes()
        require(data.isNotEmpty() && data.size % 4 == 0)
        val samples = FloatArray(data.size / 4).also { ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer().get(it) }
        val layout = args[3]
        require(layout in setOf("1", "2", "planar") && (layout != "planar" || samples.size % 2 == 0))
        val output = try {
            // A test geometry comes from the probe library's fixed list; a registered profile from the registry.
            var profile = if (fixture) Native.testGeometry(registered.toInt()) else BatchProfile.byId(registered.toUInt())
            if (fault == "stale-hash") {
                profile = profile.withIdentity(profile.identitySha256.also { it[0] = (it[0].toInt() xor 1).toByte() })
            }
            BatchSession(profile).use { session ->
                val result = when (layout) {
                    "1" -> session.decode(samples)
                    "2" -> session.decode(samples, interleaved = true)
                    // Planar input goes through the direct-buffer path, read in place.
                    else -> session.decode(direct(samples.copyOfRange(0, samples.size / 2)),
                                           direct(samples.copyOfRange(samples.size / 2, samples.size)))
                }
                // Only the exception reports a failed decode.
                check(result.status == 0) { "decode returned status ${result.status} instead of throwing" }
                record(result.status, result)
            }
        } catch (failure: DecodeFailedException) {
            record(failure.status, failure.result)
        } catch (failure: CyrinxStatusException) {
            record(failure.status, null)
        }
        System.out.write(output)
        System.out.flush()
    }
}
