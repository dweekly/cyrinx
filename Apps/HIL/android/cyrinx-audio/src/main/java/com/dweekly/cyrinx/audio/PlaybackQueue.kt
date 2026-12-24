package com.dweekly.cyrinx.audio

/** The parts of a streaming AudioTrack that [PlaybackQueue] needs, so it is tested off the phone. */
interface PlaybackQueueDevice {
    /** The platform's running total of underruns since the track was made. */
    val underrunCount: Int

    /** Most frames the platform will hold now. The platform may change it, for example on a new route. */
    val queueFrames: Int

    /** Most frames the platform has space for. */
    val capacityFrames: Int

    /** Asks for another limit. The platform may refuse it or grant a different one. */
    fun requestQueueFrames(frames: Int)
}

/**
 * How much audio the platform may hold between the writer and the speaker. Everything queued is
 * delay: a sound handed over now is heard only after what is already waiting. So the queue
 * starts short and gets one step longer each time the platform reports that it ran dry, up to
 * [maxFrames] or the space there is. It is never made shorter once playing.
 *
 * Each step starts from the limit in force, not from what was asked for before, because the
 * platform may have refused that or replaced the track with a longer queue. [beforeWrite] runs
 * on the writer thread and does not allocate.
 */
class PlaybackQueue(
    private val device: PlaybackQueueDevice,
    startFrames: Int,
    private val stepFrames: Int,
    private val maxFrames: Int,
) {
    init {
        require(stepFrames > 0) { "stepFrames must be positive" }
        require(startFrames in 1..maxFrames) { "startFrames must be 1..$maxFrames, was $startFrames" }
        device.requestQueueFrames(minOf(startFrames, device.capacityFrames))
    }

    /** The limit the platform granted at the start, in frames. */
    val framesAtStart: Int = device.queueFrames

    /** Times the limit really went up after an underrun. */
    @Volatile var raises: Int = 0
        private set

    private var seenUnderruns = 0

    /**
     * Lengthens the queue if it ran dry since the last call. Several underruns since then are one
     * step: they are one episode seen late.
     */
    fun beforeWrite() {
        val underruns = device.underrunCount
        if (underruns <= seenUnderruns) return
        seenUnderruns = underruns
        val current = device.queueFrames
        val target = minOf(current.toLong() + stepFrames, maxFrames.toLong(), device.capacityFrames.toLong()).toInt()
        if (target > current) {
            device.requestQueueFrames(target)
            if (device.queueFrames > current) raises += 1
        }
    }
}
