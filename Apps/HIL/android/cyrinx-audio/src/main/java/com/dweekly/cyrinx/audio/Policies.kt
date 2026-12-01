package com.dweekly.cyrinx.audio

/**
 * Capture sources, with the platform constant (MediaRecorder.AudioSource) each maps to. The
 * values are fixed by the Android API, so this mapping does not need the framework.
 */
enum class CaptureSource(val platformValue: Int, val label: String) {
    MIC(1, "mic"),
    CAMCORDER(5, "camcorder"),
    VOICE_RECOGNITION(6, "voice_recognition"),
    UNPROCESSED(9, "unprocessed"),
    ;

    companion object {
        fun parse(name: String?): CaptureSource? =
            values().firstOrNull { it.label == name?.trim()?.lowercase(java.util.Locale.US) }
    }
}

/**
 * Which sources to try, in order. UNPROCESSED is preferred because the platform applies no
 * gain control, noise suppression or echo cancellation to it; VOICE_RECOGNITION is the
 * documented lightly processed alternative, and MIC is the last resort. A fallback is reported
 * as such; it is never silent.
 *
 * @param unprocessedSupported AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED, or null
 *   when unknown.
 */
object CaptureSourcePolicy {
    fun candidates(requested: CaptureSource, allowFallback: Boolean, unprocessedSupported: Boolean?): List<Attempt> {
        val order = if (!allowFallback) {
            listOf(requested)
        } else {
            (listOf(requested) + listOf(CaptureSource.UNPROCESSED, CaptureSource.VOICE_RECOGNITION, CaptureSource.MIC))
                .distinct()
        }
        return order.map { source ->
            val skip = source == CaptureSource.UNPROCESSED && unprocessedSupported == false
            Attempt(source, if (skip) "platform reports UNPROCESSED unsupported" else null)
        }
    }

    /** One candidate; [skipReason] non-null means the policy will not try it, and why. */
    data class Attempt(val source: CaptureSource, val skipReason: String?)
}

/**
 * Media-volume access, as the platform offers it (AudioManager.getStreamVolume and friends).
 * An interface so the transaction logic is tested on the JVM.
 */
interface VolumeControl {
    fun current(): Int

    fun max(): Int

    fun set(index: Int)
}

/**
 * Explicit, confirmed and restorable media-volume change. [apply] records the prior index, sets
 * the requested one and reads it back; a mismatch restores the prior index and throws. [restore]
 * puts the prior index back and confirms it. Nothing here changes volume unless a caller asks
 * with a concrete index.
 */
class VolumeTransaction(private val control: VolumeControl) {
    var priorIndex: Int? = null
        private set
    var appliedIndex: Int? = null
        private set

    fun apply(index: Int): Int {
        check(priorIndex == null) { "a volume transaction is already open" }
        val max = control.max()
        require(index in 0..max) { "volume index $index outside 0..$max" }
        val prior = control.current()
        priorIndex = prior
        control.set(index)
        val realized = control.current()
        if (realized != index) {
            control.set(prior)
            priorIndex = null
            throw IllegalStateException("volume set to $index but reads back $realized; restored $prior")
        }
        appliedIndex = index
        return prior
    }

    /** Restore and confirm; returns the restored index, or null if nothing was applied. */
    fun restore(): Int? {
        val prior = priorIndex ?: return null
        control.set(prior)
        val realized = control.current()
        priorIndex = null
        appliedIndex = null
        check(realized == prior) { "volume restore to $prior reads back $realized" }
        return prior
    }
}
