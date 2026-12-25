package com.dweekly.cyrinx.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.security.MessageDigest
import kotlin.random.Random

/** Picture parts, statuses, the app's own JPEG check, and the sending and receiving rules. The twin of
 * Swift's `ChatPictureTests`. */
class ChatPictureTest {
    private val sha256 = { bytes: ByteArray -> MessageDigest.getInstance("SHA-256").digest(bytes) }
    private val jpeg = File("../fixtures/picture-16x12.jpg").readBytes()

    /** The fixture with its entropy-coded data padded to [length], which is still a well-formed file. */
    private fun picture(length: Int, id: Int = 1): ChatPicture {
        val data = jpeg.copyOf(jpeg.size - 2) + ByteArray(length - jpeg.size) { 0x55 } + jpeg.takeLast(2).toByteArray()
        return ChatPicture(pictureId(id), sha256(data), 16, 12, data)
    }

    private fun pictureId(id: Int) = ChatPictureId(ByteArray(16) { id.toByte() })

    private fun part(
        total: Int = 5000, offset: Int = 1024, width: Int = 640, height: Int = 480, data: ByteArray = ByteArray(1024) { 7 },
        id: Int = 1, digest: ByteArray = ByteArray(32) { 2 },
    ) = ChatPicturePart(pictureId(id), digest, total, offset, width, height, data)

    private fun whole(picture: ChatPicture, width: Int = picture.width, data: ByteArray = picture.data) =
        ChatPicturePart(picture.id, picture.digest, data.size, 0, width, picture.height, data)

    private fun envelope(content: ChatContent) =
        ChatEnvelope(ChatEnvelopeCodec.VERSION, ByteArray(16), null, ByteArray(4), 1L, content)

    @Test
    fun aPartAndAStatusSurviveTheEnvelopeByteForByte() {
        val status = ChatPictureStatus(pictureId(1), ChatPictureStatus.State.HOLDING, 2048)
        for (content in listOf(ChatContent.PicturePart(part()), ChatContent.PictureStatus(status))) {
            assertEquals(envelope(content), ChatEnvelopeCodec.decode(ChatEnvelopeCodec.encode(envelope(content))))
        }
    }

    @Test
    fun oneTurnOfAPhoneAndOfAMacHoldExactlyThePlannedParts() {
        for ((data, segments) in listOf(10_817 to 44, 10_321 to 42, 20_737 to 84, 31_153 to 126)) {
            val content = ChatContent.PicturePart(part(total = 65_536, data = ByteArray(data)))
            assertEquals(segments * 248, ChatEnvelopeCodec.encode(envelope(content)).size)
        }
    }

    @Test
    fun fieldsOutsideTheirLimitsAreRefused() {
        val refused =
            listOf(
                part(total = 0), part(total = 65_537), part(offset = 5000), part(offset = 4000), part(width = 0),
                part(height = 1025), part(data = ByteArray(0)), part(data = ByteArray(1023)),
            )
        for (bad in refused) assertThrows(ChatEnvelopeError.Malformed::class.java) { bad.encoded() }
        val hugeOffset = part().encoded().also { it.fill(-1, 52, 56) }
        assertThrows(ChatEnvelopeError.Malformed::class.java) { ChatPicturePart.decode(hugeOffset) }
        val unknownFormat = part().encoded().also { it[56] = 2 }
        assertThrows(ChatEnvelopeError.Malformed::class.java) { ChatPicturePart.decode(unknownFormat) }
        assertThrows(ChatEnvelopeError.Truncated::class.java) { ChatPicturePart.decode(ByteArray(60)) }
        assertThrows(ChatEnvelopeError.Truncated::class.java) { ChatPictureStatus.decode(ByteArray(20) { 1 }) }
        assertThrows(ChatEnvelopeError.Malformed::class.java) { ChatPictureStatus.decode(ByteArray(21) { 1 }) }
        val id = pictureId(1)
        for (bad in listOf(
            ChatPictureStatus(id, ChatPictureStatus.State.COMPLETE, 0),
            ChatPictureStatus(id, ChatPictureStatus.State.REFUSED, 1),
        )) {
            assertThrows(ChatEnvelopeError.Malformed::class.java) { bad.encoded() }
        }
    }

    @Test
    fun onlyThePlainJpegFormPasses() {
        assertEquals(ChatJpeg.Size(16, 12), ChatJpeg.check(jpeg))
        val body = jpeg.copyOf(jpeg.size - 2)
        fun bytes(vararg values: Int) = ByteArray(values.size) { values[it].toByte() }
        assertNotNull(ChatJpeg.check(body + bytes(0xFF, 0x00, 0xFF, 0xD0, 0x12, 0xFF, 0xD9)))
        for (length in jpeg.indices) assertNull(ChatJpeg.check(jpeg.copyOf(length)))
        assertNull(ChatJpeg.check(jpeg + bytes(0)))
        assertNull(ChatJpeg.check(jpeg + jpeg))
        assertNull(ChatJpeg.check(jpeg.copyOf(2) + bytes(0xFF, 0xFE, 0, 3, 65) + jpeg.drop(2)))
        assertNull(ChatJpeg.check(body + bytes(0xFF, 0xDA, 0, 2, 1, 0xFF, 0xD9)))
        val frame = jpeg.indices.first { jpeg[it] == 0xFF.toByte() && jpeg[it + 1] == 0xC0.toByte() }
        assertNull(ChatJpeg.check(jpeg.copyOf().also { it[frame + 1] = 0xC2.toByte() }))
        assertNull(ChatJpeg.check(jpeg.copyOf().also { it[frame + 4] = 12 }))
        val random = Random(5)
        repeat(20_000) {
            val changed = jpeg.copyOf()
            repeat(1 + random.nextInt(4)) { changed[random.nextInt(changed.size)] = random.nextInt().toByte() }
            ChatJpeg.check(changed)?.let { assertTrue(it.width <= 1024 && it.height <= 1024) }
        }
    }

    @Test
    fun aTableOrRestartIntervalThatDoesNotFitItsLengthIsRefused() {
        fun passes(marker: Int, vararg content: Int): Boolean {
            val segment = intArrayOf(0xFF, marker, 0, content.size + 2) + content
            val inserted = ByteArray(segment.size) { segment[it].toByte() }
            return ChatJpeg.check(jpeg.copyOf(2) + inserted + jpeg.copyOfRange(2, jpeg.size)) != null
        }
        fun ones(count: Int) = IntArray(count) { 1 }
        val counts = intArrayOf(1) + IntArray(15)
        assertTrue(passes(0xDD, 0, 4))
        assertFalse(passes(0xDD, 0))
        assertFalse(passes(0xDD, 0, 4, 0))
        assertTrue(passes(0xDB, 3, *ones(64)))
        assertFalse(passes(0xDB))
        assertFalse(passes(0xDB, 3, *ones(63)))
        // A zero in the table.
        assertFalse(passes(0xDB, 3, *ones(63), 0))
        // A table number over 3, and a 16-bit table.
        assertFalse(passes(0xDB, 4, *ones(64)))
        assertFalse(passes(0xDB, 0x10, *ones(128)))
        assertTrue(passes(0xC4, 0x11, *counts, 5))
        assertTrue(passes(0xC4, 0x11, *counts, 5, 0x01, *counts, 5))
        assertFalse(passes(0xC4))
        assertFalse(passes(0xC4, 0x11, *counts))
        assertFalse(passes(0xC4, 0x11, *counts, 5, 6))
        // Two codes of one bit, which use up the reserved one of all ones, and three.
        assertFalse(passes(0xC4, 0x11, 2, *IntArray(15), 1, 2))
        assertFalse(passes(0xC4, 0x11, 3, *IntArray(15), 1, 2, 3))
        assertFalse(passes(0xC4, 0x21, *counts, 5))
        assertFalse(passes(0xC4, 0x02, *counts, 5))
        assertFalse(passes(0xC4, 0x11, *IntArray(16)))
    }

    /** Runs parts until the sender has nothing to send; returns how many went out. */
    private fun run(sender: ChatPictureSender, receiver: ChatPictureReceiver, limit: Int = 100, answers: Boolean = true): Int {
        var sent = 0
        while (sent < limit) {
            val part = sender.nextPart() ?: break
            sent += 1
            val result = receiver.receive(part, "a")
            val answer = result.assembled?.let { receiver.finish(it, shown = true) } ?: result.answer
            sender.partAccepted()
            sender.partEnded(delivered = true)
            if (answers && answer != null) sender.received(answer, "b")
        }
        return sent
    }

    private fun sender(length: Int = 30_000, id: Int = 1) = ChatPictureSender(picture(length, id), 10_817, "b")

    @Test
    fun aPictureIsConfirmedByTheOtherAppAndALostAnswerIsAskedForAgain() {
        val sender = sender()
        val receiver = ChatPictureReceiver(sha256)
        assertNull(sender.nextPart())
        sender.connected("b")
        assertEquals(3, run(sender, receiver, answers = false))
        assertEquals(ChatPictureSender.State.AWAITING_CONFIRMATION, sender.state)
        sender.confirmationOverdue()
        assertEquals(1, run(sender, receiver))
        assertEquals(ChatPictureSender.State.CONFIRMED, sender.state)
    }

    @Test
    fun theSamePeerGetsTheRestAfterALostConnection() {
        val sender = sender()
        val receiver = ChatPictureReceiver(sha256)
        sender.connected("b")
        assertEquals(1, run(sender, receiver, limit = 1))
        assertNotNull(sender.nextPart())
        sender.disconnected()
        assertNull(sender.nextPart())
        sender.connected("b")
        assertEquals(10_817, sender.sentLength)
        assertEquals(2, run(sender, receiver))
        assertEquals(ChatPictureSender.State.CONFIRMED, sender.state)
    }

    @Test
    fun aReceiverThatLostItsBytesGetsThemAgainButNotForEver() {
        val sender = sender()
        sender.connected("b")
        assertEquals(1, run(sender, ChatPictureReceiver(sha256), limit = 1))
        assertEquals(4, run(sender, ChatPictureReceiver(sha256)))
        assertEquals(ChatPictureSender.State.CONFIRMED, sender.state)

        val hopeless = sender()
        hopeless.connected("b")
        var sent = 0
        while (sent < 50) {
            val part = hopeless.nextPart() ?: break
            sent += 1
            hopeless.partAccepted()
            hopeless.partEnded(delivered = true)
            hopeless.received(ChatPictureStatus(part.pictureId, ChatPictureStatus.State.HOLDING, 0), "b")
        }
        assertEquals(4, sent)
        assertEquals(ChatPictureSender.State.REFUSED, hopeless.state)
    }

    @Test
    fun anotherPeerGetsNothingUntilThePersonSaysSo() {
        val sender = sender()
        sender.connected("b")
        run(sender, ChatPictureReceiver(sha256), limit = 1)
        sender.disconnected()
        sender.connected("c")
        assertNull(sender.nextPart())
        sender.received(ChatPictureStatus(sender.picture.id, ChatPictureStatus.State.REFUSED, 0), "c")
        assertEquals(ChatPictureSender.State.OTHER_PEER, sender.state)
        sender.sendToCurrentPeer()
        assertEquals(0, sender.nextPart()?.offset)
    }

    @Test
    fun anAppThatNeverAnswersEndsAsUnconfirmed() {
        val sender = sender(length = 5000)
        sender.connected("b")
        var parts = 0
        while (!sender.state.isFinal && parts < 10) {
            while (sender.nextPart() != null) {
                parts += 1
                sender.partEnded(delivered = true)
            }
            sender.confirmationOverdue()
        }
        assertEquals(ChatPictureSender.State.UNCONFIRMED, sender.state)
        assertEquals(3, parts)
    }

    @Test
    fun cancellingIsFinalAndAFailedPartWaitsForThePerson() {
        val cancelled = sender()
        cancelled.connected("b")
        assertNotNull(cancelled.nextPart())
        cancelled.cancel()
        cancelled.partEnded(delivered = true)
        cancelled.disconnected()
        cancelled.connected("b")
        cancelled.resume()
        assertEquals(ChatPictureSender.State.CANCELLED, cancelled.state)
        assertNull(cancelled.nextPart())

        val stalled = sender()
        stalled.connected("b")
        val part = stalled.nextPart()!!
        // The link has not taken the part: even a refusal cannot be about it.
        stalled.received(ChatPictureStatus(part.pictureId, ChatPictureStatus.State.REFUSED, 0), "b")
        assertEquals(ChatPictureSender.State.SENDING, stalled.state)
        stalled.partAccepted()
        stalled.received(ChatPictureStatus(part.pictureId, ChatPictureStatus.State.COMPLETE, 30_000), "b")
        stalled.received(ChatPictureStatus(part.pictureId, ChatPictureStatus.State.REFUSED, 0), "z")
        stalled.received(ChatPictureStatus(part.pictureId, ChatPictureStatus.State.HOLDING, 20_000), "b")
        stalled.partEnded(delivered = false)
        assertEquals(ChatPictureSender.State.STALLED, stalled.state)
        assertNull(stalled.nextPart())
        stalled.resume()
        assertEquals(part, stalled.nextPart())
    }

    @Test
    fun badPicturesAreRefusedOnceAndForAll() {
        val receiver = ChatPictureReceiver(sha256)
        val original = picture(5000, id = 1)
        val changed = whole(original, data = original.data.copyOf().also { it[3000] = 0x56 })
        repeat(2) { assertEquals(ChatPictureStatus.State.REFUSED, receiver.receive(changed, "a").answer?.state) }
        assertEquals(ChatPictureStatus.State.REFUSED, receiver.receive(whole(picture(5000, id = 2), width = 17), "a").answer?.state)
        val unshowable = whole(picture(5000, id = 3))
        val assembled = receiver.receive(unshowable, "a").assembled!!
        assertEquals(ChatPictureStatus.State.REFUSED, receiver.finish(assembled, shown = false)?.state)
        assertNull(receiver.finish(assembled, shown = true))
        // The answer is for this picture only, not for another one under its id.
        assertNull(receiver.receive(whole(picture(5000, id = 3), width = 17), "a").answer)
        assertEquals(ChatPictureStatus.State.REFUSED, receiver.receive(unshowable, "a").answer?.state)
    }

    @Test
    fun aConfirmationCountsOnlyForTheWholeLength() {
        val sender = sender(length = 5000)
        sender.connected("b")
        assertNotNull(sender.nextPart())
        sender.partAccepted()
        sender.received(ChatPictureStatus(sender.picture.id, ChatPictureStatus.State.COMPLETE, 4999), "b")
        assertEquals(ChatPictureSender.State.SENDING, sender.state)
        sender.received(ChatPictureStatus(sender.picture.id, ChatPictureStatus.State.COMPLETE, 5000), "b")
        assertEquals(ChatPictureSender.State.CONFIRMED, sender.state)
    }

    @Test
    fun aQuestionRepeatsThePartThatWasLastWhereverItBegan() {
        val sender = ChatPictureSender(picture(12_000), 5_000, "b")
        sender.connected("b")
        assertNotNull(sender.nextPart())
        sender.partAccepted()
        sender.partEnded(delivered = true)
        sender.received(ChatPictureStatus(sender.picture.id, ChatPictureStatus.State.HOLDING, 3_000), "b")
        while (sender.nextPart() != null) {
            sender.partAccepted()
            sender.partEnded(delivered = true)
        }
        assertEquals(12_000, sender.sentLength)
        sender.confirmationOverdue()
        assertEquals(8_000, sender.nextPart()?.offset)
    }

    @Test
    fun aLateVerdictCannotFinishAPictureThatStartedAgain() {
        val receiver = ChatPictureReceiver(sha256)
        fun parts(id: Int): List<ChatPicturePart> {
            val sender = ChatPictureSender(picture(12_000, id), 10_000, "b").apply { connected("b") }
            return generateSequence { sender.nextPart()?.also { sender.partEnded(delivered = true) } }.toList()
        }
        val first = parts(1)
        receiver.receive(first[0], "a")
        val stale = receiver.receive(first[1], "a").assembled!!
        for (id in 2..5) receiver.receive(parts(id)[0], "a")
        assertEquals(10_000, receiver.receive(first[0], "a").held)
        assertNull(receiver.finish(stale, shown = true))
        assertNotNull(receiver.receive(first[1], "a").assembled)
    }

    @Test
    fun partialsAreBoundToTheirSenderAndTheFifthEvictsTheOldest() {
        val receiver = ChatPictureReceiver(sha256)
        fun first(id: Int) = sender(id = id).apply { connected("b") }.nextPart()!!
        val start = first(1)
        assertEquals(10_817, receiver.receive(start, "a").held)
        val second = part(total = 30_000, offset = 10_817, width = 16, height = 12, digest = start.digest)
        val foreign = receiver.receive(second, "z")
        assertEquals(0, foreign.answer?.held)
        assertNull(foreign.held)
        val other = receiver.receive(part(total = 30_000, offset = 10_817, width = 16, height = 12), "a")
        assertNull(other.answer)
        assertNull(other.held)
        for (id in 2..4) assertTrue(receiver.receive(first(id), "a").evicted.isEmpty())
        assertEquals(listOf(pictureId(1)), receiver.receive(first(5), "a").evicted.map { it.pictureId })
        assertEquals(0, receiver.receive(second, "a").answer?.held)
    }

    @Test
    fun underRandomLossAPictureIsConfirmedOnlyIfItWasShown() {
        for (seed in 0 until 300) {
            val random = Random(seed)
            fun chance(percent: Int) = random.nextInt(100) < percent
            val sender = ChatPictureSender(picture(12_000), 2_000, "b")
            var receiver = ChatPictureReceiver(sha256)
            var shown = 0
            var steps = 0
            sender.connected("b")
            while (!sender.state.isFinal && steps < 1000) {
                steps += 1
                if (chance(5)) {
                    sender.disconnected()
                    sender.connected("b")
                }
                if (chance(1)) receiver = ChatPictureReceiver(sha256)
                val part = sender.nextPart()
                if (part == null) {
                    sender.confirmationOverdue()
                    continue
                }
                sender.partAccepted()
                val arrives = chance(85)
                if (arrives) {
                    val result = receiver.receive(part, "a")
                    val finished =
                        result.assembled?.let {
                            shown += 1
                            receiver.finish(it, shown = true)
                        }
                    (finished ?: result.answer)?.let { if (chance(80)) sender.received(it, "b") }
                }
                // A receipt can be lost although the part arrived, never the other way round.
                sender.partEnded(delivered = arrives && chance(90))
                sender.resume()
            }
            assertTrue("seed $seed", sender.state.isFinal)
            if (sender.state == ChatPictureSender.State.CONFIRMED) assertTrue("seed $seed", shown > 0)
        }
    }
}
