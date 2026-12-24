package com.dweekly.cyrinx.audio

/**
 * How much audio the platform may hold between the writer and the speaker. Everything queued is
 * delay: a sound handed over now is heard only after what is already waiting. So the queue
 * starts short and gets one step longer each time the platform reports that it ran dry, up to
 * the space allocated when the track was opened. It never gets shorter again on the same track.
 *
 * Pure arithmetic with no platform calls, so it is tested off the phone. [onUnderrunCount] runs
 * on the writer thread and does not allocate.
 */
class PlaybackQueuePolicy(val startFrames: Int, val stepFrames: Int, val capacityFrames: Int) {
    init {
        require(stepFrames > 0) { "stepFrames must be positive" }
        require(startFrames in 1..capacityFrames) { "startFrames must be 1..$capacityFrames, was $startFrames" }
    }

    /** The queue limit to use now, in frames. */
    @Volatile var limitFrames: Int = startFrames
        private set

    /** Times the limit was raised. */
    @Volatile var raises: Int = 0
        private set

    private var seen = 0

    /**
     * Takes the platform's running total of underruns. Returns true if the limit was raised.
     * Several underruns since the last call count as one step: they are one episode seen late.
     */
    fun onUnderrunCount(total: Int): Boolean {
        if (total <= seen) return false
        seen = total
        if (limitFrames >= capacityFrames) return false
        limitFrames = minOf(limitFrames.toLong() + stepFrames, capacityFrames.toLong()).toInt()
        raises += 1
        return true
    }

    companion object {
        /**
         * Refuses a writer block over half the queue. With two blocks or more queued the writer
         * can hand over the next one before the last is played; with fewer it would starve the
         * speaker on every block. [queueFrames] 0 means the sink has no queue (a file).
         */
        fun requireBlockFits(blockFrames: Int, queueFrames: Int) {
            require(queueFrames <= 0 || blockFrames.toLong() * 2 <= queueFrames) {
                "a write of $blockFrames frames is over half the $queueFrames frame playback queue"
            }
        }
    }
}
