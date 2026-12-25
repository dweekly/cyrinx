package com.dweekly.cyrinx.chat

/**
 * Every picture of one conversation, both directions: the rows to show, the next message to put on the
 * link, and the answers owed. It does no input or output and keeps no clock; the view model feeds it
 * events and sends what [nextMessage] returns. The twin of Swift's `ChatPictureExchange`. Not
 * thread-safe: the owner calls it from one place at a time.
 *
 * At most one of its messages is on its way at a time. No part starts while a message of the person's is
 * unfinished, because one part holds the link for many seconds; the short answers do not wait.
 *
 * @param partLength the most picture data to put in one message
 */
class ChatPictureExchange(private val partLength: Int, sha256: (ByteArray) -> ByteArray) {
    /** One picture in the conversation. */
    data class Row(
        val id: String,
        val direction: ChatMessage.Direction,
        val width: Int,
        val height: Int,
        val totalLength: Int,
        /** Bytes confirmed by the other device's link (outgoing) or held here (incoming). */
        val length: Int = 0,
        val state: State,
        /** The picture itself, once it may be shown. Null again when it is no longer kept. */
        val picture: ChatPicture? = null,
        val place: Place,
        /** Tells it from another picture that its sender gives the same id. */
        internal val digestHex: String = "",
    ) {
        internal fun isSamePicture(part: ChatPicturePart) =
            digestHex == part.digest.toHexString() && totalLength == part.totalLength &&
                width == part.width && height == part.height

        sealed class State {
            data class Sending(val state: ChatPictureSender.State) : State()

            data object Receiving : State()

            /** Every byte is here; the system decoder is trying it. */
            data object Checking : State()

            data object Received : State()

            /** It was not a picture this app shows. Nothing of it is kept. */
            data object Refused : State()

            /** Unfinished, and thrown away to make room for others. */
            data object Abandoned : State()
        }
    }

    /** What the conversation held when a row appeared, for the row's place in the list. */
    data class Place(val messages: Int, val gapNotices: Int = 0)

    /** A message for the link, and the only peer that may get it. */
    class Outgoing(val content: ChatContent, val peerIdHex: String)

    private sealed class Message {
        class Part(val row: String) : Message()

        /** [failures]: how often the link did not take or deliver it. */
        class Answer(val status: ChatPictureStatus, val peerIdHex: String, val failures: Int = 0) : Message() {
            /** The picture is complete or refused, and that will not change. */
            val isFinal = status.state != ChatPictureStatus.State.HOLDING

            fun isAbout(other: Answer) = status.pictureId == other.status.pictureId && peerIdHex == other.peerIdHex
        }
    }

    /** A new list after every change. */
    var rows: List<Row> = emptyList()
        private set

    private val senders = LinkedHashMap<String, ChatPictureSender>()
    private val receiver = ChatPictureReceiver(sha256)

    /** Owed to the devices they name, the newest last. The final ones outlive a connection: otherwise a
     * picture whose last part arrived just before it broke would stay unconfirmed until its sender asks again. */
    private val answers = ArrayList<Message.Answer>()

    /** An answer has just failed: a picture that waits goes before the next try. */
    private var picturesFirst = false

    /** The peer of the connection as the exchange knows it. */
    var peer: String? = null
        private set
    private var outstanding: Message? = null
    private var outstandingId: String? = null

    /** How often in a row the link turned away a part of each picture. */
    private val refusals = HashMap<String, Int>()

    /** Complete pictures for the system decoder. Each is still among the receiver's, so its limits hold here. */
    private val undecoded = ArrayList<ChatPictureReceiver.Assembled>()
    private var isDecoding = false
    private val silentSince = HashMap<String, Long>()

    /** True while time alone, or a free link, can give [nextMessage] something to return: ask it now and
     * then. False while everything waits for a connection or for the person. */
    val isActive: Boolean
        get() =
            peer != null &&
                (
                    answers.any { it.peerIdHex == peer } ||
                        senders.values.any {
                            it.state == ChatPictureSender.State.SENDING ||
                                it.state == ChatPictureSender.State.AWAITING_CONFIRMATION
                        }
                )

    /** A connection to [peerIdHex] is up. Without effect when it is the one already known. */
    fun connected(peerIdHex: String) {
        if (peer == peerIdHex) return
        if (peer != null) disconnected()
        peer = peerIdHex
        senders.keys.toList().forEach { id -> change(id) { it.connected(peerIdHex) } }
    }

    fun disconnected() {
        peer = null
        (outstanding as? Message.Answer)?.let(::retry)
        outstanding = null
        outstandingId = null
        // The word on an unfinished picture may be out of date by the next connection.
        answers.removeAll { !it.isFinal }
        // Only silence while connected counts.
        silentSince.clear()
        senders.keys.toList().forEach { id -> change(id) { it.disconnected() } }
    }

    /** Some of the transport's events were lost, perhaps the end of the message on its way. Its picture
     * waits for the person to go on; a final answer is sent again, which does no harm if it had arrived. */
    fun eventsLost() {
        val message = outstanding
        if (message == null || outstandingId == null) return
        outstanding = null
        outstandingId = null
        when (message) {
            is Message.Part -> change(message.row) { it.partEnded(delivered = false) }
            is Message.Answer -> retry(message)
        }
    }

    /** Queues a picture for the peer that was connected when the person chose it. Any other peer gets it
     * only after [sendToCurrentPeer]. False when too many are unfinished already. */
    fun send(picture: ChatPicture, peerIdHex: String, place: Place): Boolean {
        val id = outgoingRowId(picture.id)
        if (senders.size >= MAX_UNFINISHED_SENDS || rows.any { it.id == id }) return false
        senders[id] = ChatPictureSender(picture, partLength, peerIdHex)
        rows = rows +
            Row(
                id, ChatMessage.Direction.OUTGOING, picture.width, picture.height, picture.data.size,
                state = Row.State.Sending(ChatPictureSender.State.DISCONNECTED), picture = picture,
                place = place,
            )
        peer?.let { current -> change(id) { it.connected(current) } }
        return true
    }

    /** Stops a picture for good. Returns the message on its way for it, which the caller cancels. */
    fun cancel(id: String): String? {
        change(id) { it.cancel() }
        return if ((outstanding as? Message.Part)?.row == id) outstandingId else null
    }

    /** Tries again after a part failed. */
    fun resume(id: String) {
        refusals.remove(id)
        change(id) { it.resume() }
    }

    /** Starts over with the device that is connected now. */
    fun sendToCurrentPeer(id: String) {
        refusals.remove(id)
        change(id) { it.sendToCurrentPeer() }
    }

    /** The next message for the link, or null. Each one returned must be answered with [accepted] or
     * [turnedAway]. [personWaiting] is true while a message of the person's is unfinished. */
    fun nextMessage(personWaiting: Boolean, nowMs: Long): Outgoing? {
        for (id in senders.keys.toList()) {
            if (senders[id]?.state != ChatPictureSender.State.AWAITING_CONFIRMATION) {
                silentSince.remove(id)
            } else if (nowMs - silentSince.getOrPut(id) { nowMs } >= CONFIRMATION_TIMEOUT_MS) {
                silentSince.remove(id)
                change(id) { it.confirmationOverdue() }
            }
        }
        val peer = peer
        if (peer == null || outstanding != null) return null
        answers.removeAll { !isUpToDate(it) }
        // Answers are short, and the other device stands still without them.
        val owed = answers.filter { it.peerIdHex == peer }
        val picturesGoFirst =
            picturesFirst && !personWaiting && senders.values.any { it.state == ChatPictureSender.State.SENDING }
        val answer = owed.firstOrNull { it.failures == 0 } ?: owed.firstOrNull().takeUnless { picturesGoFirst }
        if (answer != null) {
            answers.remove(answer)
            outstanding = answer
            return Outgoing(ChatContent.PictureStatus(answer.status), peer)
        }
        if (personWaiting) return null
        for ((id, sender) in senders) {
            val part = sender.nextPart() ?: continue
            picturesFirst = false
            outstanding = Message.Part(id)
            return Outgoing(ChatContent.PicturePart(part), peer)
        }
        return null
    }

    /** The link took the message under this id. True when it is no longer wanted and should be cancelled. */
    fun accepted(messageIdHex: String): Boolean {
        val message = outstanding ?: return true
        outstandingId = messageIdHex
        if (message !is Message.Part) return false
        refusals.remove(message.row)
        change(message.row) { it.partAccepted() }
        return message.row !in senders
    }

    /** The link did not take the message. It is offered again on a later [nextMessage]. */
    fun turnedAway() {
        val message = outstanding ?: return
        outstanding = null
        when (message) {
            is Message.Part -> {
                val count = (refusals[message.row] ?: 0) + 1
                refusals[message.row] = count
                change(message.row) {
                    it.partEnded(delivered = false)
                    if (count < MAX_REFUSALS) it.resume()
                }
            }
            is Message.Answer -> putBack(message)
        }
    }

    /** A message ended, delivered or not. False when it was not one of these. */
    fun ended(messageIdHex: String, delivered: Boolean): Boolean {
        val message = outstanding
        if (message == null || outstandingId != messageIdHex) return false
        outstanding = null
        outstandingId = null
        when (message) {
            is Message.Part -> change(message.row) { it.partEnded(delivered) }
            is Message.Answer -> if (!delivered) retry(message)
        }
        return true
    }

    /** Takes a part or a status from the other device. Ask [nextUndecoded] afterwards. */
    fun received(content: ChatContent, senderIdHex: String, place: Place) {
        when (content) {
            is ChatContent.Text, is ChatContent.Contact -> Unit
            is ChatContent.PictureStatus ->
                change(outgoingRowId(content.status.pictureId)) { it.received(content.status, senderIdHex) }
            is ChatContent.PicturePart -> {
                val part = content.part
                val key = ChatPictureReceiver.Key(senderIdHex, part.pictureId)
                // Another picture under the id of one in the list, after the receiver forgot that one,
                // would take over its row. No honest sender uses an id twice.
                val id = incomingRowId(key)
                val known = rows.firstOrNull { it.id == id }
                if (known != null && !known.isSamePicture(part)) return
                val result = receiver.receive(part, senderIdHex)
                result.answer?.let { owe(it, senderIdHex) }
                result.evicted.forEach { evicted ->
                    undecoded.removeAll { it.key == evicted }
                    update(evicted) { it.copy(state = Row.State.Abandoned) }
                }
                val refused = result.answer?.state == ChatPictureStatus.State.REFUSED
                val assembled = result.assembled
                if (result.held == null && assembled == null && !refused) return
                if (known == null) {
                    rows = rows +
                        Row(
                            id, ChatMessage.Direction.INCOMING, part.width, part.height, part.totalLength,
                            state = Row.State.Receiving, place = place, digestHex = part.digest.toHexString(),
                        )
                }
                update(key) {
                    when {
                        // A repeat of a picture already shown, after its id was forgotten, changes nothing.
                        it.state == Row.State.Received -> it
                        refused -> it.copy(length = 0, state = Row.State.Refused)
                        assembled != null -> it.copy(length = part.totalLength, state = Row.State.Checking)
                        else -> it.copy(length = result.held ?: 0, state = Row.State.Receiving)
                    }
                }
                if (assembled != null) undecoded += assembled
            }
        }
    }

    /** The next complete picture for the system decoder, one at a time: a decoded picture takes far more
     * memory than its bytes. Answer with [decoded]. */
    fun nextUndecoded(): ChatPictureReceiver.Assembled? {
        if (isDecoding || undecoded.isEmpty()) return null
        isDecoding = true
        return undecoded.removeAt(0)
    }

    /** The system decoder's verdict on a complete picture. */
    fun decoded(assembled: ChatPictureReceiver.Assembled, shown: Boolean) {
        isDecoding = false
        val answer = receiver.finish(assembled, shown) ?: return
        owe(answer, assembled.key.senderIdHex)
        update(assembled.key) {
            when {
                shown -> it.copy(state = Row.State.Received, picture = assembled.picture)
                it.state == Row.State.Received -> it
                else -> it.copy(length = 0, state = Row.State.Refused)
            }
        }
        dropOldPictures()
    }

    private fun outgoingRowId(id: ChatPictureId) = "picture-out-${id.hex}"

    private fun incomingRowId(key: ChatPictureReceiver.Key) = "picture-in-${key.senderIdHex}-${key.pictureId.hex}"

    private fun owe(status: ChatPictureStatus, peerIdHex: String) {
        val answer = Message.Answer(status, peerIdHex)
        if (peerIdHex != peer && (!answer.isFinal || answers.size >= MAX_ANSWERS)) return
        // The same word again keeps its place and its count of failures.
        if (answers.any { it.isAbout(answer) && it.status == status }) return
        // Only the newest word on each picture matters.
        answers.removeAll { it.isAbout(answer) }
        makeRoom()
        answers += answer
    }

    /** After the link took an answer and perhaps lost it. Only a final one: the other device may have sent
     * more since the word on an unfinished picture was given, and would go back to where it was then. */
    private fun retry(answer: Message.Answer) {
        if (!answer.isFinal) return
        picturesFirst = true
        putBack(answer)
    }

    /** Puts an answer that did not get through first in line, unless there is newer word on its picture. */
    private fun putBack(failed: Message.Answer) {
        val answer = Message.Answer(failed.status, failed.peerIdHex, failed.failures + 1)
        if (answer.failures >= MAX_REFUSALS || answers.any { it.isAbout(answer) }) return
        makeRoom()
        answers.add(0, answer)
    }

    /** More parts may have come, or the picture gone, since an answer named the bytes held. */
    private fun isUpToDate(answer: Message.Answer) =
        answer.isFinal ||
            receiver.heldLength(ChatPictureReceiver.Key(answer.peerIdHex, answer.status.pictureId)) == answer.status.held

    /** Devices that are gone, perhaps for good, give way first; then the oldest. */
    private fun makeRoom() {
        if (answers.size >= MAX_ANSWERS) answers.removeAt(maxOf(answers.indexOfFirst { it.peerIdHex != peer }, 0))
    }

    private fun update(key: ChatPictureReceiver.Key, change: (Row) -> Row) {
        val id = incomingRowId(key)
        rows = rows.map { if (it.id == id) change(it) else it }
    }

    private fun change(id: String, body: (ChatPictureSender) -> Unit) {
        val sender = senders[id] ?: return
        body(sender)
        rows = rows.map {
            if (it.id == id) it.copy(state = Row.State.Sending(sender.state), length = sender.sentLength) else it
        }
        if (sender.state.isFinal) {
            senders.remove(id)
            silentSince.remove(id)
            refusals.remove(id)
            dropOldPictures()
        }
    }

    private fun dropOldPictures() {
        var kept = 0
        rows =
            rows.asReversed().map { row ->
                if (row.picture == null || row.id in senders) return@map row
                kept += row.picture.data.size
                if (kept > MAX_KEPT_BYTES) row.copy(picture = null) else row
            }.asReversed()
    }

    companion object {
        /** How many pictures may wait to be sent. */
        const val MAX_UNFINISHED_SENDS: Int = 4

        /** Compressed bytes of finished pictures kept for display. */
        const val MAX_KEPT_BYTES: Int = 1_048_576

        /** Connected silence after the last part before asking the other app again. */
        const val CONFIRMATION_TIMEOUT_MS: Long = 60_000

        /** How often in a row the link may turn a message away, or fail an answer, before it is given up. */
        const val MAX_REFUSALS: Int = 10

        /** Answers waiting for the link; one for each picture, oldest dropped. */
        const val MAX_ANSWERS: Int = 16
    }
}
