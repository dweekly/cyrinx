package com.dweekly.cyrinx.chat

/**
 * Every picture of one conversation, both directions: the rows to show, the next message to put on the
 * link, and the answers owed. It does no input or output and keeps no clock; the view model feeds it
 * events and sends what [nextMessage] returns. The twin of Swift's `ChatPictureExchange`. Not
 * thread-safe: the owner calls it from one place at a time.
 *
 * At most one of its messages is on its way at a time, and none starts while a message of the person's
 * is unfinished, because one part holds the link for tens of seconds.
 *
 * @param partLength the data of one full turn of the local link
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
        /** How many messages the conversation had when this row appeared, for its place in the list. */
        val precedingMessageCount: Int,
    ) {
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

    /** A complete picture for the system decoder. Answer with [decoded]. */
    class Undecoded(val key: ChatPictureReceiver.Key, val picture: ChatPicture)

    private sealed class Message {
        class Part(val row: String) : Message()

        class Answer(val status: ChatPictureStatus) : Message()
    }

    /** A new list after every change. */
    var rows: List<Row> = emptyList()
        private set

    private val senders = LinkedHashMap<String, ChatPictureSender>()
    private val receiver = ChatPictureReceiver(sha256)

    /** Owed to [peer], the newest last. */
    private val answers = ArrayList<ChatPictureStatus>()
    private var peer: String? = null
    private var outstanding: Message? = null
    private var outstandingId: String? = null
    private var refusals = 0
    private val silentSince = HashMap<String, Long>()

    /** True while time alone, or a free link, can give [nextMessage] something to return: ask it now and
     * then. False while everything waits for a connection or for the person. */
    val isActive: Boolean
        get() =
            peer != null &&
                (
                    answers.isNotEmpty() ||
                        senders.values.any {
                            it.state == ChatPictureSender.State.SENDING ||
                                it.state == ChatPictureSender.State.AWAITING_CONFIRMATION
                        }
                )

    fun connected(peerIdHex: String) {
        if (peer != null) disconnected()
        peer = peerIdHex
        senders.keys.toList().forEach { id -> change(id) { it.connected(peerIdHex) } }
    }

    fun disconnected() {
        peer = null
        outstanding = null
        outstandingId = null
        answers.clear()
        senders.keys.toList().forEach { id -> change(id) { it.disconnected() } }
    }

    /** Queues a picture. False when too many are unfinished already. */
    fun send(picture: ChatPicture, precedingMessageCount: Int): Boolean {
        val id = outgoingRowId(picture.id)
        if (senders.size >= MAX_UNFINISHED_SENDS || rows.any { it.id == id }) return false
        senders[id] = ChatPictureSender(picture, partLength)
        rows = rows +
            Row(
                id, ChatMessage.Direction.OUTGOING, picture.width, picture.height, picture.data.size,
                state = Row.State.Sending(ChatPictureSender.State.DISCONNECTED), picture = picture,
                precedingMessageCount = precedingMessageCount,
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
        refusals = 0
        change(id) { it.resume() }
    }

    /** Starts over with the device that is connected now. */
    fun sendToCurrentPeer(id: String) = change(id) { it.sendToCurrentPeer() }

    /** The next message for the link, or null. Each one returned must be answered with [accepted] or
     * [turnedAway]. [personWaiting] is true while a message of the person's is unfinished. */
    fun nextMessage(personWaiting: Boolean, nowMs: Long): ChatContent? {
        for (id in senders.keys.toList()) {
            if (senders[id]?.state != ChatPictureSender.State.AWAITING_CONFIRMATION) {
                silentSince.remove(id)
            } else if (nowMs - silentSince.getOrPut(id) { nowMs } >= CONFIRMATION_TIMEOUT_MS) {
                silentSince.remove(id)
                change(id) { it.confirmationOverdue() }
            }
        }
        if (peer == null || outstanding != null) return null
        // Answers are short, and the other device stands still without them.
        if (answers.isNotEmpty()) {
            val answer = answers.removeAt(0)
            outstanding = Message.Answer(answer)
            return ChatContent.PictureStatus(answer)
        }
        if (personWaiting) return null
        for ((id, sender) in senders) {
            val part = sender.nextPart() ?: continue
            outstanding = Message.Part(id)
            return ChatContent.PicturePart(part)
        }
        return null
    }

    /** The link took the message under this id. True when it is no longer wanted and should be cancelled. */
    fun accepted(messageIdHex: String): Boolean {
        refusals = 0
        val message = outstanding ?: return true
        outstandingId = messageIdHex
        return message is Message.Part && message.row !in senders
    }

    /** The link did not take the message. It is offered again on a later [nextMessage]. */
    fun turnedAway() {
        val message = outstanding ?: return
        outstanding = null
        refusals += 1
        val again = refusals < MAX_REFUSALS
        when (message) {
            is Message.Part ->
                change(message.row) {
                    it.partEnded(delivered = false)
                    if (again) it.resume()
                }
            is Message.Answer -> if (again) answers.add(0, message.status)
        }
    }

    /** A message ended, delivered or not. False when it was not one of these. */
    fun ended(messageIdHex: String, delivered: Boolean): Boolean {
        val message = outstanding
        if (message == null || outstandingId != messageIdHex) return false
        outstanding = null
        outstandingId = null
        // An answer that got lost is not repeated: the sender asks again.
        if (message is Message.Part) change(message.row) { it.partEnded(delivered) }
        return true
    }

    /** Takes a part or a status from the other device. Returns a picture that is complete. */
    fun received(content: ChatContent, senderIdHex: String, precedingMessageCount: Int): Undecoded? {
        when (content) {
            is ChatContent.Text, is ChatContent.Contact -> return null
            is ChatContent.PictureStatus -> {
                change(outgoingRowId(content.status.pictureId)) { it.received(content.status, senderIdHex) }
                return null
            }
            is ChatContent.PicturePart -> {
                val part = content.part
                val key = ChatPictureReceiver.Key(senderIdHex, part.pictureId)
                val result = receiver.receive(part, senderIdHex)
                result.answer?.let { owe(it, senderIdHex) }
                result.evicted.forEach { evicted -> update(evicted) { it.copy(state = Row.State.Abandoned) } }
                val refused = result.answer?.state == ChatPictureStatus.State.REFUSED
                val assembled = result.assembled
                if (result.held == null && assembled == null && !refused) return null
                val id = incomingRowId(key)
                if (rows.none { it.id == id }) {
                    rows = rows +
                        Row(
                            id, ChatMessage.Direction.INCOMING, part.width, part.height, part.totalLength,
                            state = Row.State.Receiving, precedingMessageCount = precedingMessageCount,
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
                return assembled?.let { Undecoded(key, it) }
            }
        }
    }

    /** The system decoder's verdict on a complete picture. */
    fun decoded(undecoded: Undecoded, shown: Boolean) {
        val answer = receiver.finish(undecoded.key, shown) ?: return
        owe(answer, undecoded.key.senderIdHex)
        update(undecoded.key) {
            when {
                it.state == Row.State.Received -> it
                shown -> it.copy(state = Row.State.Received, picture = undecoded.picture)
                else -> it.copy(length = 0, state = Row.State.Refused)
            }
        }
        dropOldPictures()
    }

    private fun outgoingRowId(id: ChatPictureId) = "picture-out-${id.hex}"

    private fun incomingRowId(key: ChatPictureReceiver.Key) = "picture-in-${key.senderIdHex}-${key.pictureId.hex}"

    private fun owe(status: ChatPictureStatus, peerIdHex: String) {
        if (peerIdHex != peer) return
        // Only the newest word on each picture matters.
        answers.removeAll { it.pictureId == status.pictureId }
        answers += status
        if (answers.size > MAX_ANSWERS) answers.removeAt(0)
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

        /** How often in a row the link may turn a message away before a picture stops by itself. */
        const val MAX_REFUSALS: Int = 10

        /** Answers waiting for the link; one for each picture, oldest dropped. */
        const val MAX_ANSWERS: Int = 16
    }
}
