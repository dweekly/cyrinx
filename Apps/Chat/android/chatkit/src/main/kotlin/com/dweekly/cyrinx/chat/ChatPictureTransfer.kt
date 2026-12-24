package com.dweekly.cyrinx.chat

import java.io.ByteArrayOutputStream

/**
 * The sending side of one picture: which part goes next, and what is known about the rest. It does no
 * input or output; the view model sends the parts it returns and reports what happened to them. The
 * twin of Swift's `ChatPictureSender`. Not thread-safe: the owner calls it from one place at a time.
 *
 * The link's receipt moves [sentLength] forward only provisionally. The receiving app's
 * [ChatPictureStatus] is what says the picture was kept.
 *
 * @param partLength the data of one full turn of the local link
 */
class ChatPictureSender(val picture: ChatPicture, partLength: Int) {
    enum class State(val isFinal: Boolean = false) {
        /** Parts are going out, or will when the link is free. */
        SENDING,

        /** Waiting for a connection, which continues it by itself if the same peer comes back. */
        DISCONNECTED,

        /** A part failed while connected. [resume] tries again. */
        STALLED,

        /** Another peer is connected. [sendToCurrentPeer] starts over with it. */
        OTHER_PEER,

        /** Every part arrived; the other app has not said what became of them. */
        AWAITING_CONFIRMATION,

        /** The other app has the picture. */
        CONFIRMED(true),

        /** Every part arrived and the other app never answered. */
        UNCONFIRMED(true),

        /** The other app refused the picture, or cannot keep it. */
        REFUSED(true),

        /** Stopped here. */
        CANCELLED(true),
    }

    var state: State = State.DISCONNECTED
        private set

    /** Bytes the other device's link has confirmed. Provisional until [state] is `CONFIRMED`. */
    var sentLength: Int = 0
        private set

    private val partLength = partLength.coerceIn(ChatPicturePart.MIN_DATA_LENGTH, ChatPicturePart.MAX_DATA_LENGTH)
    private val total = picture.data.size

    /** The peer the parts so far went to. */
    private var peer: String? = null
    private var currentPeer: String? = null
    private var outstanding: ChatPicturePart? = null

    /** The furthest byte ever given out in a part to [peer]. */
    private var furthest = 0

    /** Where the other app asked to continue while a part was still on its way. */
    private var correction: Int? = null
    private var backwardMoves = 0
    private var questions = 0

    /** A connection to [peerIdHex] is up. */
    fun connected(peerIdHex: String) {
        currentPeer = peerIdHex
        outstanding = null
        if (state.isFinal) return
        if (peer == null) peer = peerIdHex
        state = if (peer == peerIdHex) stateFromProgress() else State.OTHER_PEER
    }

    fun disconnected() {
        currentPeer = null
        applyCorrection()
        outstanding = null
        if (!state.isFinal) state = State.DISCONNECTED
    }

    /** The next part to send, or null when there is nothing to send now. Every part returned must be
     * answered with [partEnded], or by [disconnected]. */
    fun nextPart(): ChatPicturePart? {
        if (state != State.SENDING || outstanding != null) return null
        val end = minOf(sentLength + partLength, total)
        furthest = maxOf(furthest, end)
        return ChatPicturePart(
            picture.id, picture.digest, total, sentLength, picture.width, picture.height,
            picture.data.copyOfRange(sentLength, end),
        ).also { outstanding = it }
    }

    /** The part last returned has ended: its receipt came, or it failed. */
    fun partEnded(delivered: Boolean) {
        val part = outstanding ?: return
        outstanding = null
        if (state.isFinal) return
        if (delivered) sentLength = part.offset + part.data.size
        applyCorrection()
        if (state.isFinal) return
        state = if (delivered) stateFromProgress() else State.STALLED
    }

    /** The other app's word on this picture. Ignored unless it comes from the peer the parts went to. */
    fun received(status: ChatPictureStatus, peerIdHex: String) {
        if (status.pictureId != picture.id || peerIdHex != peer || peerIdHex != currentPeer) return
        if (state.isFinal || furthest == 0) return
        when (status.state) {
            ChatPictureStatus.State.COMPLETE -> {
                // Not before every byte went out: until then it cannot be true.
                if (furthest != total) return
                sentLength = total
                state = State.CONFIRMED
            }
            ChatPictureStatus.State.REFUSED -> state = State.REFUSED
            ChatPictureStatus.State.HOLDING -> {
                if (status.held > furthest || status.held >= total) return
                // An answer to an earlier part, naming the start of the one now on its way: nothing to change.
                if (outstanding?.offset == status.held) return
                correction = status.held
                if (outstanding != null) return
                applyCorrection()
                if (state == State.AWAITING_CONFIRMATION || state == State.SENDING) state = stateFromProgress()
            }
        }
    }

    /** Call after a while of connected silence in `AWAITING_CONFIRMATION`. Sends the last part again,
     * which makes the other app answer, and gives up on an answer after [MAX_QUESTIONS] of those. */
    fun confirmationOverdue() {
        if (state != State.AWAITING_CONFIRMATION) return
        if (questions >= MAX_QUESTIONS) {
            state = State.UNCONFIRMED
            return
        }
        questions += 1
        sentLength = (total - 1) / partLength * partLength
        state = State.SENDING
    }

    /** Tries again after `STALLED`. */
    fun resume() {
        if (state == State.STALLED) state = stateFromProgress()
    }

    /** Starts over with the peer that is connected now, after `OTHER_PEER`. Only on the person's word. */
    fun sendToCurrentPeer() {
        if (state != State.OTHER_PEER) return
        peer = currentPeer ?: return
        sentLength = 0
        furthest = 0
        correction = null
        backwardMoves = 0
        questions = 0
        state = State.SENDING
    }

    /** Stops for good. The caller also cancels the part on its way, if there is one. */
    fun cancel() {
        if (!state.isFinal) state = State.CANCELLED
    }

    private fun stateFromProgress() = if (sentLength < total) State.SENDING else State.AWAITING_CONFIRMATION

    private fun applyCorrection() {
        val held = correction ?: return
        correction = null
        if (held < sentLength) {
            backwardMoves += 1
            if (backwardMoves > MAX_BACKWARD_MOVES) {
                state = State.REFUSED
                return
            }
        }
        sentLength = held
    }

    companion object {
        /** A receiver that keeps losing its bytes is given up on after this many restarts. */
        const val MAX_BACKWARD_MOVES: Int = 3

        /** How often the last part is sent again to ask for an answer. */
        const val MAX_QUESTIONS: Int = 2
    }
}

/**
 * The receiving side of every picture: puts parts together within fixed bounds, and says what to
 * answer. Everything it is given is hostile. The twin of Swift's `ChatPictureReceiver`. Not
 * thread-safe.
 *
 * @param sha256 the platform's own; a parameter because Swift's package has none to call
 */
class ChatPictureReceiver(private val sha256: (ByteArray) -> ByteArray) {
    /** A picture is its sender's: the same id from another sender is another picture. */
    data class Key(val senderIdHex: String, val pictureId: ChatPictureId)

    /** What one part led to. */
    class Result(
        /** Bytes held of a picture that is still arriving. */
        val held: Int? = null,
        /** The whole picture, digest and form checked. Decode it, then call [finish]. */
        val assembled: ChatPicture? = null,
        /** What to tell the sender. */
        val answer: ChatPictureStatus? = null,
        /** Partials thrown away to make room. */
        val evicted: List<Key> = emptyList(),
    )

    private class Partial(val digest: ByteArray, val totalLength: Int, val width: Int, val height: Int) {
        val bytes = ByteArrayOutputStream()

        fun matches(part: ChatPicturePart) =
            digest.contentEquals(part.digest) && totalLength == part.totalLength && width == part.width && height == part.height
    }

    private class Finished(val digest: ByteArray, val answer: ChatPictureStatus)

    /** Least recently extended first. */
    private val partials = LinkedHashMap<Key, Partial>()
    private val finished = LinkedHashMap<Key, Finished>()

    fun receive(part: ChatPicturePart, senderIdHex: String): Result {
        val key = Key(senderIdHex, part.pictureId)
        finished[key]?.let { done ->
            // The sender missed the first answer, or asks again.
            return if (done.digest.contentEquals(part.digest)) Result(answer = done.answer) else Result()
        }
        val known = partials[key]
        if (known != null && !known.matches(part)) return Result()
        val held = known?.bytes?.size() ?: 0
        if (part.offset != held) {
            return Result(answer = ChatPictureStatus(part.pictureId, ChatPictureStatus.State.HOLDING, held))
        }

        val partial = partials.remove(key) ?: Partial(part.digest, part.totalLength, part.width, part.height)
        partial.bytes.write(part.data, 0, part.data.size)
        partials[key] = partial
        val evicted = ArrayList<Key>()
        while (partials.size > MAX_PARTIALS || partials.values.sumOf { it.bytes.size() } > MAX_PARTIAL_BYTES) {
            val oldest = partials.keys.first()
            partials.remove(oldest)
            evicted += oldest
        }
        if (partial.bytes.size() < part.totalLength) return Result(held = partial.bytes.size(), evicted = evicted)

        val bytes = partial.bytes.toByteArray()
        if (!sha256(bytes).contentEquals(part.digest) || ChatJpeg.check(bytes) != ChatJpeg.Size(part.width, part.height)) {
            return Result(answer = finish(key, shown = false), evicted = evicted)
        }
        return Result(assembled = ChatPicture(part.pictureId, part.digest, part.width, part.height, bytes), evicted = evicted)
    }

    /** The system decoder has tried the assembled picture. Returns the answer for the sender, or null
     * if the picture was evicted meanwhile. */
    fun finish(key: Key, shown: Boolean): ChatPictureStatus? {
        val partial = partials.remove(key) ?: return null
        val answer =
            if (shown) {
                ChatPictureStatus(key.pictureId, ChatPictureStatus.State.COMPLETE, partial.bytes.size())
            } else {
                ChatPictureStatus(key.pictureId, ChatPictureStatus.State.REFUSED, 0)
            }
        finished[key] = Finished(partial.digest, answer)
        if (finished.size > MAX_FINISHED) finished.remove(finished.keys.first())
        return answer
    }

    companion object {
        const val MAX_PARTIALS: Int = 4
        const val MAX_PARTIAL_BYTES: Int = 262_144
        const val MAX_FINISHED: Int = 64
    }
}
