package com.dweekly.cyrinx.audio

/** C status codes (cyrinx_base.h), plus one the binding uses for an unbound buffer. */
object CyrinxStatus {
    const val OK = 0
    const val INVALID_ARGUMENT = -1
    const val NOT_RUNNING = -2
    const val BUFFER_TOO_SMALL = -3
    const val TIMEOUT = -4
    const val CRC = -5
    const val BUSY = -6
    const val UNSUPPORTED = -7
    const val STATE = -8
    const val INTERNAL = -9
    const val DECODE = -10
    const val NOT_FOUND = -11
    const val NOT_BOUND = CyrinxNative.BINDING_NOT_BOUND

    fun name(status: Int): String = when (status) {
        OK -> "OK"
        INVALID_ARGUMENT -> "INVALID_ARGUMENT"
        NOT_RUNNING -> "NOT_RUNNING"
        BUFFER_TOO_SMALL -> "BUFFER_TOO_SMALL"
        TIMEOUT -> "TIMEOUT"
        CRC -> "CRC"
        BUSY -> "BUSY"
        UNSUPPORTED -> "UNSUPPORTED"
        STATE -> "STATE"
        INTERNAL -> "INTERNAL"
        DECODE -> "DECODE"
        NOT_FOUND -> "NOT_FOUND"
        NOT_BOUND -> "NOT_BOUND"
        else -> "STATUS_$status"
    }
}

class CyrinxException(val status: Int, message: String) :
    RuntimeException("$message: ${CyrinxStatus.name(status)}")

internal fun checkStatus(status: Int, what: String) {
    if (status != CyrinxStatus.OK) throw CyrinxException(status, what)
}

/** A registered v2 profile as the C registry reports it. */
data class CyrinxProfile(
    val id: Int,
    val sampleRate: Int,
    val frameSamples: Long,
    val payloadBytes: Int,
    val blockCount: Int,
    val payloadScrambler: Int,
    val fftSize: Int,
    val cyclicPrefix: Int,
    val symbolCount: Int,
    val identitySha256: ByteArray,
) {
    val identityHex: String get() = identitySha256.toHex()

    companion object {
        /** Map the native profileInfo arrays. Pure, so the JVM tests cover it. */
        fun fromNative(id: Int, info: LongArray, identity: ByteArray): CyrinxProfile {
            require(info.size >= CyrinxNative.PROFILE_INFO_LONGS) { "profile info too short" }
            require(identity.size == 32) { "identity must be 32 bytes" }
            return CyrinxProfile(
                id = id,
                sampleRate = info[0].toInt(),
                frameSamples = info[1],
                payloadBytes = info[2].toInt(),
                blockCount = info[3].toInt(),
                payloadScrambler = info[4].toInt(),
                fftSize = info[5].toInt(),
                cyclicPrefix = info[6].toInt(),
                symbolCount = info[7].toInt(),
                identitySha256 = identity.copyOf(),
            )
        }
    }

    override fun equals(other: Any?): Boolean =
        other is CyrinxProfile && other.id == id && other.identitySha256.contentEquals(identitySha256)

    override fun hashCode(): Int = id * 31 + identitySha256.contentHashCode()
}

object CyrinxProfiles {
    /** Every registered profile ID: the v2 view, then the desk profiles (11 to 15). */
    fun ids(): IntArray {
        CyrinxNative.load()
        return CyrinxNative.profileIds()
    }

    /** Look up a registered profile; throws [CyrinxException] for an unknown ID. */
    fun get(id: Int): CyrinxProfile {
        CyrinxNative.load()
        val info = LongArray(CyrinxNative.PROFILE_INFO_LONGS)
        val identity = ByteArray(32)
        checkStatus(CyrinxNative.profileInfo(id, info, identity), "profile $id")
        return CyrinxProfile.fromNative(id, info, identity)
    }
}

/** The receiver the C decoder selected for a frame (CYRINX_BULK_DIVERSITY_*). */
enum class SelectedReceiver(val code: Int) {
    PRIMARY(0),
    MRC(1),
    SECONDARY(2),
    UNKNOWN(-1);

    companion object {
        fun of(code: Int): SelectedReceiver = values().firstOrNull { it.code == code && it != UNKNOWN } ?: UNKNOWN
    }
}

/** Why the decoder chose that receiver (CYRINX_BULK_AUTO_REASON_*). */
enum class SelectionReason(val code: Int) {
    NOT_EVALUATED(0),
    MRC_IMPROVED(1),
    PRIMARY_MARGIN_NOT_MET(2),
    INSUFFICIENT_PILOTS(3),
    NONFINITE_SCORE(4),
    RESOURCE_FAILURE(5),
    SECOND_UNAVAILABLE(6),
    SECONDARY_IMPROVED(7),
    MRC_ON_SECONDARY_IMPROVED(8),
    UNKNOWN(-1);

    companion object {
        fun of(code: Int): SelectionReason = values().firstOrNull { it.code == code && it != UNKNOWN } ?: UNKNOWN
    }
}

/** An event of the C streaming receiver, in stream order. */
sealed class RxEvent {
    abstract val sequence: Long
    abstract val generation: Int

    /**
     * A decoded frame. [blockValidity] is the ordered CRC mask, payload order, as the C decoder
     * wrote it; [payload] holds every block's bytes, valid or not. Sample positions are absolute
     * indices of the stream (see cyrinx_stream_rx.h).
     */
    class Frame(
        override val sequence: Long,
        override val generation: Int,
        val status: Int,
        val profileId: Int,
        val selectedReceiver: SelectedReceiver,
        val selectionReason: SelectionReason,
        val blocksTotal: Int,
        val blocksOk: Int,
        val frameStartSample: Long,
        val frameEndSample: Long,
        val windowStartSample: Long,
        val windowEndSample: Long,
        val clippingEvidence: Int,
        val nonfiniteEvidence: Int,
        val evmRms: Double,
        val primaryHoldoutPilotRms: Double,
        val mrcHoldoutPilotRms: Double,
        val profileIdentitySha256: ByteArray,
        val payload: ByteArray,
        val blockValidity: BooleanArray,
    ) : RxEvent() {
        /** The mask as a string, first block on the left, 1 for a CRC-valid block. */
        val maskString: String get() = buildString(blockValidity.size) {
            blockValidity.forEach { append(if (it) '1' else '0') }
        }

        /** The bytes of the CRC-valid blocks, concatenated in payload order. */
        fun validBytes(blockBytes: Int = BLOCK_BYTES): ByteArray {
            val out = java.io.ByteArrayOutputStream()
            blockValidity.forEachIndexed { index, valid ->
                val start = index * blockBytes
                if (valid && start + blockBytes <= payload.size) out.write(payload, start, blockBytes)
            }
            return out.toByteArray()
        }
    }

    /** A discontinuity: samples [startSample, endSample) were lost or declared missing. */
    class Gap(
        override val sequence: Long,
        override val generation: Int,
        val startSample: Long,
        val endSample: Long,
        val overflow: Boolean,
        val declared: Boolean,
    ) : RxEvent()

    companion object {
        const val KIND_FRAME = 1L
        const val KIND_GAP = 2L
        const val GAP_OVERFLOW = 1L
        const val GAP_DECLARED = 2L
        const val BLOCK_BYTES = 256

        /**
         * Map the arrays rxDrain fills to an event, copying the payload and mask. Pure, so the
         * JVM tests cover the layout.
         */
        fun fromNative(
            meta: LongArray,
            metrics: DoubleArray,
            payload: ByteArray,
            mask: ByteArray,
            identity: ByteArray,
        ): RxEvent {
            require(meta.size >= CyrinxNative.RX_EVENT_LONGS && metrics.size >= CyrinxNative.RX_EVENT_DOUBLES)
            val kind = meta[0]
            val generation = meta[8].toInt()
            val sequence = meta[9]
            return when (kind) {
                KIND_FRAME -> {
                    val blocks = meta[5].toInt()
                    val payloadBytes = meta[16].toInt()
                    require(blocks in 0..mask.size) { "mask holds ${mask.size} entries, event has $blocks" }
                    require(payloadBytes in 0..payload.size) { "payload holds ${payload.size}, event has $payloadBytes" }
                    Frame(
                        sequence = sequence,
                        generation = generation,
                        status = meta[1].toInt(),
                        profileId = meta[2].toInt(),
                        selectedReceiver = SelectedReceiver.of(meta[3].toInt()),
                        selectionReason = SelectionReason.of(meta[4].toInt()),
                        blocksTotal = blocks,
                        blocksOk = meta[6].toInt(),
                        frameStartSample = meta[10],
                        frameEndSample = meta[11],
                        windowStartSample = meta[12],
                        windowEndSample = meta[13],
                        clippingEvidence = meta[17].toInt(),
                        nonfiniteEvidence = meta[18].toInt(),
                        evmRms = metrics[0],
                        primaryHoldoutPilotRms = metrics[1],
                        mrcHoldoutPilotRms = metrics[2],
                        profileIdentitySha256 = identity.copyOf(32),
                        payload = payload.copyOf(payloadBytes),
                        blockValidity = BooleanArray(blocks) { mask[it].toInt() != 0 },
                    )
                }
                KIND_GAP -> Gap(
                    sequence = sequence,
                    generation = generation,
                    startSample = meta[14],
                    endSample = meta[15],
                    overflow = (meta[7] and GAP_OVERFLOW) != 0L,
                    declared = (meta[7] and GAP_DECLARED) != 0L,
                )
                else -> throw IllegalArgumentException("unknown receiver event kind $kind")
            }
        }
    }
}

/** The C receiver's counters (cyrinx_stream_rx_snapshot_t), read on the worker thread. */
data class RxSnapshot(
    val acquisitionState: Int,
    val reacquiring: Boolean,
    val channelCount: Int,
    val generation: Int,
    val queuedEvents: Int,
    val maxQueuedEvents: Int,
    val realtimeViolations: Int,
    val realtimeViolationSite: Int,
    val producerPosition: Long,
    val consumerPosition: Long,
    val searchPosition: Long,
    val reacquireFromSample: Long,
    val overflowEvents: Long,
    val overflowDroppedSamples: Long,
    val declaredGaps: Long,
    val declaredGapSamples: Long,
    val framesDelivered: Long,
    val framesAbandoned: Long,
    val ingressCapacityFrames: Long,
    val ingressHighWaterFrames: Long,
    val historyCapacityFrames: Long,
    val historyHighWaterFrames: Long,
    val eventQueueHighWater: Long,
    val contextBytes: Long,
    val detectionBlocks: Long,
    val processBlocked: Long,
    val detectionThreshold: Double,
    /** Chirps inside a just-delivered frame whose trial decode had no valid block (echoes). */
    val suppressedCandidates: Long,
    /** Chirps inside a just-delivered frame whose valid blocks all repeat it (decodable echoes). */
    val suppressedDuplicates: Long,
) {
    companion object {
        fun fromNative(v: LongArray): RxSnapshot {
            require(v.size >= CyrinxNative.RX_SNAPSHOT_LONGS)
            return RxSnapshot(
                acquisitionState = v[0].toInt(), reacquiring = v[1] != 0L, channelCount = v[2].toInt(),
                generation = v[3].toInt(), queuedEvents = v[4].toInt(), maxQueuedEvents = v[5].toInt(),
                realtimeViolations = v[6].toInt(), realtimeViolationSite = v[7].toInt(),
                producerPosition = v[8], consumerPosition = v[9], searchPosition = v[10],
                reacquireFromSample = v[11], overflowEvents = v[12], overflowDroppedSamples = v[13],
                declaredGaps = v[14], declaredGapSamples = v[15], framesDelivered = v[16],
                framesAbandoned = v[17], ingressCapacityFrames = v[18], ingressHighWaterFrames = v[19],
                historyCapacityFrames = v[20], historyHighWaterFrames = v[21], eventQueueHighWater = v[22],
                contextBytes = v[23], detectionBlocks = v[24], processBlocked = v[25],
                detectionThreshold = v[26] / 1e9, suppressedCandidates = v[27],
                suppressedDuplicates = v[28],
            )
        }
    }
}

/** An event of the C streaming transmitter, in the order the control thread read it. */
data class TxEvent(
    val kind: Kind,
    val profileId: Int,
    val message: Long,
    val sequence: Long,
    val sampleIndex: Long,
    val renderedFirst: Long,
    val renderedCount: Long,
    val frameSamples: Long,
    val preKind: Int,
    val preSamples: Int,
    val preambleSamples: Int,
    val tailSamples: Int,
) {
    enum class Kind(val code: Long) {
        ACCEPTED(1), FIRST_SAMPLE(2), FINAL_SAMPLE(3), COMPLETED(4), CANCELLED(5), UNKNOWN(-1);

        val terminal: Boolean get() = this == COMPLETED || this == CANCELLED

        companion object {
            fun of(code: Long): Kind = values().firstOrNull { it.code == code && it != UNKNOWN } ?: UNKNOWN
        }
    }

    companion object {
        fun fromNative(v: LongArray): TxEvent {
            require(v.size >= CyrinxNative.TX_EVENT_LONGS)
            return TxEvent(
                kind = Kind.of(v[0]), profileId = v[1].toInt(), message = v[2], sequence = v[3],
                sampleIndex = v[4], renderedFirst = v[5], renderedCount = v[6], frameSamples = v[7],
                preKind = v[8].toInt(), preSamples = v[9].toInt(), preambleSamples = v[10].toInt(),
                tailSamples = v[11].toInt(),
            )
        }
    }
}

/** The C transmitter's counters (cyrinx_stream_tx_snapshot_t), read on the control thread. */
data class TxSnapshot(
    val renderState: Int,
    val queuedMessages: Int,
    val samplesRendered: Long,
    val activeMessage: Long,
    val queuedBytes: Long,
    val messagesAccepted: Long,
    val messagesCompleted: Long,
    val messagesCancelled: Long,
    val underrunSamples: Long,
    val underrunEpisodes: Long,
    val idleSamples: Long,
    val contextBytes: Long,
    val preparedInUse: Int,
    val eventsPending: Int,
    val eventCapacity: Int,
    val maxFrameSamples: Int,
    val maxPayloadBytes: Int,
) {
    companion object {
        fun fromNative(v: LongArray): TxSnapshot {
            require(v.size >= CyrinxNative.TX_SNAPSHOT_LONGS)
            return TxSnapshot(
                renderState = v[0].toInt(), queuedMessages = v[1].toInt(), samplesRendered = v[2],
                activeMessage = v[3], queuedBytes = v[4], messagesAccepted = v[5], messagesCompleted = v[6],
                messagesCancelled = v[7], underrunSamples = v[8], underrunEpisodes = v[9], idleSamples = v[10],
                contextBytes = v[11], preparedInUse = v[12].toInt(), eventsPending = v[13].toInt(),
                eventCapacity = v[14].toInt(), maxFrameSamples = v[15].toInt(), maxPayloadBytes = v[16].toInt(),
            )
        }
    }
}

fun ByteArray.toHex(): String {
    val digits = "0123456789abcdef"
    val out = CharArray(size * 2)
    forEachIndexed { i, b ->
        out[2 * i] = digits[(b.toInt() shr 4) and 0xF]
        out[2 * i + 1] = digits[b.toInt() and 0xF]
    }
    return String(out)
}

fun sha256Hex(bytes: ByteArray): String =
    java.security.MessageDigest.getInstance("SHA-256").digest(bytes).toHex()
