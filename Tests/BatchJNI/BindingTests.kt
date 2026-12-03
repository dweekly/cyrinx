package cyrinx.batch

import java.nio.ByteBuffer
import java.nio.ByteOrder

/** The test JNI binding's own tests, run on a host JVM with JNI checks and under ART on a phone:
 *  `BindingTests <library>` prints one line per test and "binding OK" when every one passed. */
object BindingTests {
    private fun seeded(count: Int, seed: Long) = ByteArray(count).also { java.util.Random(seed).nextBytes(it) }

    private inline fun <reified T : Throwable> fails(what: String, body: () -> Unit): T {
        val error = runCatching(body).exceptionOrNull()
        check(error is T) { "$what: expected ${T::class.simpleName}, got $error" }
        return error
    }

    private fun direct(samples: FloatArray, order: ByteOrder = ByteOrder.nativeOrder()): ByteBuffer =
        ByteBuffer.allocateDirect(samples.size * 4).order(order).also { it.asFloatBuffer().put(samples) }

    private fun sameResult(a: BatchResult, b: BatchResult) =
        a.status == b.status && a.profileIdentitySha256.contentEquals(b.profileIdentitySha256) &&
            a.blockValidity.contentEquals(b.blockValidity) && a.payload.contentEquals(b.payload) &&
            a.blocksOk == b.blocksOk && a.logicalSamplesDecoded == b.logicalSamplesDecoded &&
            a.evmRms.toRawBits() == b.evmRms.toRawBits()

    private val tests = linkedMapOf<String, () -> Unit>()

    /** A writable directory on every runtime the tests run on: the library's own. */
    private lateinit var scratch: java.io.File

    init {
        tests["registry lists every profile, desk profiles included, and finds each by ID"] = {
            val all = BatchProfile.registered()
            check(all.map { it.id } == (1..15).toList())
            for (profile in all) {
                val found = BatchProfile.byId(profile.id)
                check(found.identitySha256.contentEquals(profile.identitySha256))
                check(found.blockCount == profile.blockCount && found.payloadByteCount == 256L * profile.blockCount)
                check((profile.payloadScrambler != 0) == (profile.id > 5))
            }
        }
        tests["an unregistered ID is the not-found status"] = {
            for (id in listOf(0, 16, -1, Int.MAX_VALUE)) {
                check(fails<CyrinxStatusException>("ID $id") { BatchProfile.byId(id) }.status == -11)
            }
        }
        tests["every profile round-trips a seeded payload, from arrays and from direct buffers"] = {
            for (profile in BatchProfile.registered()) {
                BatchSession(profile).use { session ->
                    val payload = seeded(profile.payloadByteCount.toInt(), profile.id.toLong())
                    val frame = session.encode(payload)
                    check(frame.size.toLong() == profile.frameSampleCount)
                    val fromArray = session.decode(frame)
                    check(fromArray.status == 0 && fromArray.resultVersion == BatchResult.VERSION)
                    check(fromArray.blockValidity.all { it == 1.toByte() } && fromArray.payload.contentEquals(payload))
                    check(fromArray.profileId == profile.id && fromArray.blocksOk == profile.blockCount)
                    check(fromArray.profileIdentitySha256.contentEquals(profile.identitySha256))
                    check(sameResult(fromArray, session.decode(direct(frame))))
                    // Two copies of one channel, planar from buffers and interleaved from an array.
                    val stereo = FloatArray(frame.size * 2) { frame[it / 2] }
                    check(sameResult(session.decode(direct(frame), direct(frame)), session.decode(stereo, true)))
                }
            }
        }
        tests["a stale identity is refused when the session opens"] = {
            val profile = BatchProfile.byId(8)
            val stale = profile.identitySha256.also { it[0] = (it[0].toInt() xor 1).toByte() }
            check(fails<CyrinxStatusException>("stale") { BatchSession(profile.withIdentity(stale)) }.status == -1)
            // The profile a caller holds is not changed by changing the digest it handed out.
            BatchSession(profile).use { check(it.decode(it.encode(ByteArray(0))).status == 0) }
        }
        tests["invalid direct buffers are refused before the C core is called"] = {
            BatchSession(BatchProfile.byId(1)).use { session ->
                val frame = session.encode(ByteArray(0))
                fails<IllegalArgumentException>("heap buffer") { session.decode(ByteBuffer.allocate(frame.size * 4)) }
                val foreign = if (ByteOrder.nativeOrder() == ByteOrder.LITTLE_ENDIAN) ByteOrder.BIG_ENDIAN
                              else ByteOrder.LITTLE_ENDIAN
                fails<IllegalArgumentException>("byte order") { session.decode(direct(frame, foreign)) }
                fails<IllegalArgumentException>("part of a float") {
                    session.decode(ByteBuffer.allocateDirect(frame.size * 4 + 2).order(ByteOrder.nativeOrder()))
                }
                val shifted = ByteBuffer.allocateDirect(frame.size * 4 + 4).order(ByteOrder.nativeOrder())
                shifted.position(1)
                val misaligned = shifted.slice().order(ByteOrder.nativeOrder())
                misaligned.limit(frame.size * 4)
                val window = misaligned.slice().order(ByteOrder.nativeOrder())
                fails<IllegalArgumentException>("misaligned") { session.decode(window) }
                fails<IllegalArgumentException>("interleaved pair") {
                    session.decode(direct(frame), direct(frame), interleaved = true)
                }
            }
        }
        tests["layouts the C core refuses are its invalid-argument status"] = {
            BatchSession(BatchProfile.byId(3)).use { session ->
                val frame = session.encode(ByteArray(0))
                check(fails<CyrinxStatusException>("empty") { session.decode(FloatArray(0)) }.status == -1)
                // An empty direct buffer, and an empty file mapping, which has no address at all,
                // are empty channels: the C core's status, not a malformed buffer.
                val none = ByteBuffer.allocateDirect(0).order(ByteOrder.nativeOrder())
                check(fails<CyrinxStatusException>("empty buffer") { session.decode(none) }.status == -1)
                val file = java.io.File.createTempFile("cyrinx-empty", ".f32", scratch)
                try {
                    val mapped = java.io.RandomAccessFile(file, "r").use {
                        it.channel.map(java.nio.channels.FileChannel.MapMode.READ_ONLY, 0, 0)
                    }.order(ByteOrder.nativeOrder())
                    check(fails<CyrinxStatusException>("empty mapping") { session.decode(mapped) }.status == -1)
                    check(fails<CyrinxStatusException>("empty second channel") {
                        session.decode(direct(frame), mapped)
                    }.status == -1)
                } finally {
                    file.delete()
                }
                check(fails<CyrinxStatusException>("short") { session.decode(frame.copyOf(frame.size - 1)) }.status == -1)
                check(fails<CyrinxStatusException>("short pair") {
                    session.decode(frame, frame.copyOf(frame.size / 2))
                }.status == -1)
                // An interleaved capture that stops inside a pair is not a layout error.
                val stereo = FloatArray(frame.size * 2 + 1) { if (it < frame.size * 2) frame[it / 2] else 0f }
                check(session.decode(stereo, true).logicalSamplesDecoded == frame.size.toLong())
                check(fails<CyrinxStatusException>("long payload") {
                    session.encode(ByteArray(session.profile.payloadByteCount.toInt() + 1))
                }.status == -1)
            }
        }
        tests["a closed session refuses every call and closes again quietly"] = {
            val session = BatchSession(BatchProfile.byId(2))
            val frame = session.encode(ByteArray(10))
            session.close()
            session.close()
            fails<IllegalStateException>("decode after close") { session.decode(frame) }
            fails<IllegalStateException>("encode after close") { session.encode(ByteArray(0)) }
            // Closed is reported before the arguments are judged, even arguments that are wrong.
            fails<IllegalStateException>("buffer decode after close") { session.decode(ByteBuffer.allocate(4)) }
            session.close()
        }
        tests["allocation failure throws OutOfMemoryError and leaves nothing half made"] = {
            val profile = BatchProfile.byId(6)
            try {
                for (allowed in 0..2) {
                    // The session, its payload storage, its validity storage: each can fail.
                    Native.setTestHooks(-1, allowed)
                    fails<OutOfMemoryError>("open with $allowed allocations") { BatchSession(profile) }
                }
                Native.setTestHooks(-1, -1)
                BatchSession(profile).use { session ->
                    val frame = session.encode(ByteArray(0))
                    Native.setTestHooks(-1, 0)
                    fails<OutOfMemoryError>("decode input copy") { session.decode(frame) }
                    fails<OutOfMemoryError>("encode payload copy") { session.encode(ByteArray(0)) }
                    // The second allocation of each call: the encode's sample storage and the
                    // secondary channel's copy, each after the first has succeeded.
                    Native.setTestHooks(-1, 1)
                    fails<OutOfMemoryError>("encode samples") { session.encode(ByteArray(0)) }
                    Native.setTestHooks(-1, 1)
                    fails<OutOfMemoryError>("decode secondary copy") { session.decode(frame, frame) }
                    Native.setTestHooks(-1, -1)
                    // The session survives a failed call.
                    check(session.decode(frame).blockValidity.all { it == 1.toByte() })
                }
            } finally {
                Native.setTestHooks(-1, -1)
            }
        }
        tests["a result of an unknown version is refused, not read"] = {
            BatchSession(BatchProfile.byId(1)).use { session ->
                val frame = session.encode(ByteArray(0))
                try {
                    for (version in listOf(0, 2, 255)) {
                        Native.setTestHooks(version, -1)
                        fails<UnsupportedOperationException>("version $version") { session.decode(frame) }
                    }
                } finally {
                    Native.setTestHooks(-1, -1)
                }
                check(session.decode(frame).resultVersion == BatchResult.VERSION)
            }
        }
        tests["one session is safe to share between threads"] = {
            BatchSession(BatchProfile.byId(7)).use { session ->
                val payload = seeded(session.profile.payloadByteCount.toInt(), 7)
                val frame = session.encode(payload)
                val errors = java.util.concurrent.ConcurrentLinkedQueue<Throwable>()
                val threads = (1..4).map {
                    Thread {
                        runCatching {
                            repeat(3) { check(session.decode(frame).payload.contentEquals(payload)) }
                        }.exceptionOrNull()?.let(errors::add)
                    }
                }
                threads.forEach(Thread::start)
                threads.forEach(Thread::join)
                check(errors.isEmpty()) { "${errors.peek()}" }
            }
        }
    }

    @JvmStatic fun main(args: Array<String>) {
        System.load(args[0])
        scratch = java.io.File(args[0]).absoluteFile.parentFile
        for ((name, test) in tests) {
            test()
            println("passed: $name")
        }
        print("binding OK")
    }
}
