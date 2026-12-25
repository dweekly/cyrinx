package com.dweekly.cyrinx.chat

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.security.MessageDigest

/** Two [ChatPictureExchange]s joined by hand; the same cases as Swift's `ChatPictureExchangeTests`. */
class ChatPictureExchangeTest {
    private fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)

    private inner class Side(val id: String) {
        val exchange = ChatPictureExchange(1024, ::sha256)
        var nowMs = 0L
        var messages = 0

        /** Sends one message to [other] if there is one; returns whether there was. */
        fun turn(other: Side, delivered: Boolean = true, shown: Boolean = true): Boolean {
            val next = exchange.nextMessage(personWaiting = false, nowMs = nowMs) ?: return false
            messages += 1
            assertEquals(other.id, next.peerIdHex)
            assertFalse(exchange.accepted("$messages"))
            if (delivered) {
                other.exchange.received(next.content, id, ChatPictureExchange.Place(0))
                other.exchange.nextUndecoded()?.let { other.exchange.decoded(it, shown) }
            }
            assertTrue(exchange.ended("$messages", delivered))
            return true
        }

        fun state(row: Int = 0) = exchange.rows[row].state
    }

    private val a = Side("aaaaaaaa")
    private val b = Side("bbbbbbbb")

    init {
        a.exchange.connected(b.id)
        b.exchange.connected(a.id)
    }

    private fun picture(id: Int = 7, padding: Int = 2000): ChatPicture {
        val jpeg = File("../fixtures/picture-16x12.jpg").readBytes()
        val data = jpeg.copyOf(jpeg.size - 2) + ByteArray(padding) { 0x55 } + jpeg.takeLast(2)
        return ChatPicture(ChatPictureId(ByteArray(16) { id.toByte() }), sha256(data), 16, 12, data)
    }

    private fun sending(state: ChatPictureSender.State) = ChatPictureExchange.Row.State.Sending(state)

    @Test
    fun aPictureCrossesAndIsConfirmed() {
        val picture = picture()
        assertTrue(a.exchange.send(picture, "bbbbbbbb", ChatPictureExchange.Place(3)))
        while (a.turn(b)) Unit
        assertEquals(sending(ChatPictureSender.State.AWAITING_CONFIRMATION), a.state())
        assertEquals(ChatPictureExchange.Row.State.Received, b.state())
        assertTrue(picture.data.contentEquals(b.exchange.rows[0].picture!!.data))
        assertTrue(b.turn(a))
        assertEquals(sending(ChatPictureSender.State.CONFIRMED), a.state())
        assertEquals(ChatPictureExchange.Place(3), a.exchange.rows[0].place)
        assertFalse(a.exchange.isActive || b.exchange.isActive)
    }

    @Test
    fun thePersonGoesFirstButAnswersDoNotWait() {
        assertTrue(a.exchange.send(picture(padding = 0), "bbbbbbbb", ChatPictureExchange.Place(0)))
        assertNull(a.exchange.nextMessage(personWaiting = true, nowMs = 0))
        assertTrue(a.turn(b))
        val answer = b.exchange.nextMessage(personWaiting = true, nowMs = 0)!!.content as ChatContent.PictureStatus
        assertEquals(ChatPictureStatus.State.COMPLETE, answer.status.state)
    }

    @Test
    fun aPictureTheSystemCannotDecodeIsRefused() {
        assertTrue(a.exchange.send(picture(), "bbbbbbbb", ChatPictureExchange.Place(0)))
        while (a.turn(b, shown = false)) Unit
        assertEquals(ChatPictureExchange.Row.State.Refused, b.state())
        assertNull(b.exchange.rows[0].picture)
        assertTrue(b.turn(a))
        assertEquals(sending(ChatPictureSender.State.REFUSED), a.state())
    }

    @Test
    fun itResumesWithTheSamePeerAndAsksForAnother() {
        assertTrue(a.exchange.send(picture(), "bbbbbbbb", ChatPictureExchange.Place(0)))
        assertTrue(a.turn(b))
        a.exchange.disconnected()
        assertNull(a.exchange.nextMessage(false, 0))
        a.exchange.connected("cccccccc")
        assertEquals(sending(ChatPictureSender.State.OTHER_PEER), a.state())
        assertNull(a.exchange.nextMessage(false, 0))
        a.exchange.connected(b.id)
        while (a.turn(b)) Unit
        assertEquals(ChatPictureExchange.Row.State.Received, b.state())
        // Three parts in all: the first was not sent twice.
        assertEquals(3, a.messages)
    }

    @Test
    fun aFailedPartWaitsForThePerson() {
        assertTrue(a.exchange.send(picture(), "bbbbbbbb", ChatPictureExchange.Place(0)))
        assertTrue(a.turn(b, delivered = false))
        assertFalse(a.turn(b))
        assertEquals(sending(ChatPictureSender.State.STALLED), a.state())
        a.exchange.resume(a.exchange.rows[0].id)
        while (a.turn(b)) Unit
        assertEquals(ChatPictureExchange.Row.State.Received, b.state())
    }

    @Test
    fun aBusyLinkIsTriedAgainThenThePictureStops() {
        assertTrue(a.exchange.send(picture(), "bbbbbbbb", ChatPictureExchange.Place(0)))
        repeat(ChatPictureExchange.MAX_REFUSALS) {
            assertNotNull(a.exchange.nextMessage(false, 0))
            a.exchange.turnedAway()
        }
        assertEquals(sending(ChatPictureSender.State.STALLED), a.state())
    }

    @Test
    fun silenceAsksTwiceThenSaysUnconfirmed() {
        assertTrue(a.exchange.send(picture(), "bbbbbbbb", ChatPictureExchange.Place(0)))
        for (minute in 0..3) {
            a.nowMs = minute * ChatPictureExchange.CONFIRMATION_TIMEOUT_MS
            while (a.turn(b)) Unit
        }
        assertEquals(5, a.messages)
        assertEquals(sending(ChatPictureSender.State.UNCONFIRMED), a.state())
    }

    @Test
    fun cancelBeforeAndAfterTheLinkTookThePart() {
        assertTrue(a.exchange.send(picture(1), "bbbbbbbb", ChatPictureExchange.Place(0)))
        assertTrue(a.exchange.send(picture(2), "bbbbbbbb", ChatPictureExchange.Place(0)))
        assertNotNull(a.exchange.nextMessage(false, 0))
        assertNull(a.exchange.cancel(a.exchange.rows[0].id))
        assertTrue(a.exchange.accepted("m1"))
        assertNull(a.exchange.nextMessage(false, 0))
        assertTrue(a.exchange.ended("m1", false))
        assertNotNull(a.exchange.nextMessage(false, 0))
        assertFalse(a.exchange.accepted("m2"))
        assertEquals("m2", a.exchange.cancel(a.exchange.rows[1].id))
        assertFalse(a.exchange.isActive)
    }

    @Test
    fun theBoundsHold() {
        for (id in 0 until ChatPictureExchange.MAX_UNFINISHED_SENDS) assertTrue(a.exchange.send(picture(id), "bbbbbbbb", ChatPictureExchange.Place(0)))
        assertFalse(a.exchange.send(picture(99), "bbbbbbbb", ChatPictureExchange.Place(0)))
        // Twenty pictures of about 60 KB: the oldest are let go, the rows stay.
        for (id in 100 until 120) {
            val whole = picture(id, 60_000)
            fun part(from: Int, to: Int) =
                ChatContent.PicturePart(
                    ChatPicturePart(whole.id, whole.digest, whole.data.size, from, 16, 12, whole.data.copyOfRange(from, to)),
                )
            b.exchange.received(part(0, 32_000), a.id, ChatPictureExchange.Place(0))
            assertNull(b.exchange.nextUndecoded())
            b.exchange.received(part(32_000, whole.data.size), a.id, ChatPictureExchange.Place(0))
            b.exchange.decoded(b.exchange.nextUndecoded()!!, true)
        }
        assertEquals(20, b.exchange.rows.size)
        assertEquals(ChatPictureExchange.MAX_KEPT_BYTES / 60_646, b.exchange.rows.count { it.picture != null })
        assertNotNull(b.exchange.rows.last().picture)
    }

    @Test
    fun onlyThePeerThePersonChoseGetsIt() {
        // The person chose while b was connected; by the time the picture is ready, another device is.
        a.exchange.connected("cccccccc")
        assertTrue(a.exchange.send(picture(), b.id, ChatPictureExchange.Place(0)))
        assertEquals(sending(ChatPictureSender.State.OTHER_PEER), a.state())
        assertNull(a.exchange.nextMessage(false, 0))
        a.exchange.disconnected()
        // The same when the other device comes after a pause.
        assertTrue(a.exchange.send(picture(8), b.id, ChatPictureExchange.Place(0)))
        a.exchange.connected("cccccccc")
        assertEquals(sending(ChatPictureSender.State.OTHER_PEER), a.state(1))
        a.exchange.connected(b.id)
        while (a.turn(b)) Unit
        assertEquals(List(2) { ChatPictureExchange.Row.State.Received }, b.exchange.rows.map { it.state })
    }

    @Test
    fun lostEventsReleaseTheMessageOnItsWay() {
        assertTrue(a.exchange.send(picture(), b.id, ChatPictureExchange.Place(0)))
        assertNotNull(a.exchange.nextMessage(false, 0))
        assertFalse(a.exchange.accepted("m1"))
        a.exchange.eventsLost()
        assertEquals(sending(ChatPictureSender.State.STALLED), a.state())
        assertFalse(a.exchange.ended("m1", true))
        a.exchange.resume(a.exchange.rows[0].id)
        while (a.turn(b)) Unit
        assertEquals(ChatPictureExchange.Row.State.Received, b.state())
        // An answer is sent again, in case it was lost too.
        assertNotNull(b.exchange.nextMessage(false, 0))
        assertFalse(b.exchange.accepted("n1"))
        b.exchange.eventsLost()
        assertTrue(b.turn(a))
        assertEquals(sending(ChatPictureSender.State.CONFIRMED), a.state())
    }

    @Test
    fun anAnswerOutlivesTheConnectionButOnlyForItsDevice() {
        for (lost in listOf("waiting", "on its way", "failed", "not decoded yet")) {
            val a = Side("aaaaaaaa").apply { exchange.connected("bbbbbbbb") }
            val b = Side("bbbbbbbb").apply { exchange.connected("aaaaaaaa") }
            assertTrue(a.exchange.send(picture(), b.id, ChatPictureExchange.Place(0)))
            if (lost == "not decoded yet") {
                var whole: ChatPictureReceiver.Assembled? = null
                while (whole == null) {
                    val next = a.exchange.nextMessage(false, 0)!!
                    assertFalse(a.exchange.accepted("m"))
                    b.exchange.received(next.content, a.id, ChatPictureExchange.Place(0))
                    assertTrue(a.exchange.ended("m", true))
                    whole = b.exchange.nextUndecoded()
                }
                b.exchange.disconnected()
                b.exchange.decoded(whole, true)
            } else {
                while (a.turn(b)) Unit
                if (lost != "waiting") {
                    assertNotNull(b.exchange.nextMessage(false, 0))
                    assertFalse(b.exchange.accepted("n1"))
                }
                if (lost == "failed") assertTrue(b.exchange.ended("n1", false))
                b.exchange.disconnected()
            }
            a.exchange.disconnected()
            assertFalse(b.exchange.isActive)
            b.exchange.connected("cccccccc")
            assertFalse(b.exchange.isActive)
            assertNull(b.exchange.nextMessage(false, 0))
            a.exchange.connected(b.id)
            b.exchange.connected(a.id)
            assertTrue(b.turn(a))
            assertEquals(lost, sending(ChatPictureSender.State.CONFIRMED), a.state())
            assertFalse(b.exchange.isActive)
        }
    }

    @Test
    fun theWordOnAnUnfinishedPictureIsNotRepeated() {
        for (ending in listOf("failed", "events lost", "disconnected", "never sent", "waiting", "turned away")) {
            val a = Side("aaaaaaaa").apply { exchange.connected("bbbbbbbb") }
            val b = Side("bbbbbbbb").apply { exchange.connected("aaaaaaaa") }
            assertTrue(a.exchange.send(picture(), b.id, ChatPictureExchange.Place(0)))
            // The first part arrives, its receipt does not: the person tries again, and b says how much it holds.
            val first = a.exchange.nextMessage(false, 0)!!
            assertFalse(a.exchange.accepted("m"))
            b.exchange.received(first.content, a.id, ChatPictureExchange.Place(0))
            assertTrue(a.exchange.ended("m", false))
            a.exchange.resume(a.exchange.rows[0].id)
            assertTrue(a.turn(b))
            if (ending == "turned away") {
                assertNotNull(b.exchange.nextMessage(false, 0))
            } else if (ending != "never sent" && ending != "waiting") {
                val answer = b.exchange.nextMessage(false, 0)!!
                assertFalse(b.exchange.accepted("n"))
                a.exchange.received(answer.content, b.id, ChatPictureExchange.Place(0))
            }
            assertTrue(a.turn(b))
            assertEquals(2048, a.exchange.rows[0].length)
            when (ending) {
                "failed" -> assertTrue(b.exchange.ended("n", false))
                "events lost" -> b.exchange.eventsLost()
                "waiting" -> Unit
                "turned away" -> b.exchange.turnedAway()
                else -> b.exchange.disconnected()
            }
            b.exchange.connected(a.id)
            assertNull(ending, b.exchange.nextMessage(false, 0))
        }
    }

    @Test
    fun aWaitingPictureGoesBetweenTheTriesOfAnAnswer() {
        assertTrue(a.exchange.send(picture(1, padding = 0), b.id, ChatPictureExchange.Place(0)))
        assertTrue(a.turn(b))
        assertTrue(b.exchange.send(picture(2), a.id, ChatPictureExchange.Place(0)))
        assertTrue(b.turn(a, delivered = false))
        assertEquals(0, b.exchange.rows[1].length)
        assertTrue(b.turn(a))
        assertEquals(1024, b.exchange.rows[1].length)
        assertEquals(sending(ChatPictureSender.State.AWAITING_CONFIRMATION), a.state())
        assertTrue(b.turn(a))
        assertEquals(sending(ChatPictureSender.State.CONFIRMED), a.state())
    }

    @Test
    fun answersForDevicesThatAreGoneGiveWayFirst() {
        fun arrives(id: Int, peer: String) {
            val sender = ChatPictureSender(picture(id, padding = 0), 1024, b.id)
            sender.connected(b.id)
            b.exchange.received(ChatContent.PicturePart(sender.nextPart()!!), peer, ChatPictureExchange.Place(0))
            b.exchange.nextUndecoded()?.let { b.exchange.decoded(it, true) }
        }
        arrives(1, a.id)
        b.exchange.connected("cccccccc")
        for (id in 0 until ChatPictureExchange.MAX_ANSWERS) arrives(id, "cccccccc")
        // Nor does one for a device that is not here push out any for the one that is.
        arrives(2, a.id)
        var answered = 0
        while (true) {
            val next = b.exchange.nextMessage(false, 0) ?: break
            assertEquals("cccccccc", next.peerIdHex)
            assertFalse(b.exchange.accepted("$answered"))
            assertTrue(b.exchange.ended("$answered", true))
            answered += 1
        }
        assertEquals(ChatPictureExchange.MAX_ANSWERS, answered)
        b.exchange.connected(a.id)
        assertFalse(b.exchange.isActive)
    }

    @Test
    fun aFinalWordCountsJustAfterTheConnection() {
        assertTrue(a.exchange.send(picture(), b.id, ChatPictureExchange.Place(0)))
        while (a.turn(b)) Unit
        a.exchange.disconnected()
        assertTrue(b.turn(a))
        assertEquals(sending(ChatPictureSender.State.CONFIRMED), a.state())
    }

    @Test
    fun anAnswerThatNeverGetsThroughIsGivenUp() {
        assertTrue(a.exchange.send(picture(), b.id, ChatPictureExchange.Place(0)))
        while (a.turn(b)) Unit
        var tries = 0
        while (b.turn(a, delivered = false)) {
            tries += 1
            if (tries != 5) continue
            // The question brings the same answer, which does not start its count again.
            a.nowMs = ChatPictureExchange.CONFIRMATION_TIMEOUT_MS
            assertTrue(a.turn(b))
        }
        assertEquals(ChatPictureExchange.MAX_REFUSALS, tries)
    }

    @Test
    fun onlyConnectedSilenceCounts() {
        assertTrue(a.exchange.send(picture(), b.id, ChatPictureExchange.Place(0)))
        while (a.turn(b)) Unit
        a.exchange.disconnected()
        a.exchange.connected(b.id)
        a.nowMs = 10 * ChatPictureExchange.CONFIRMATION_TIMEOUT_MS
        assertFalse(a.turn(b))
        a.nowMs += ChatPictureExchange.CONFIRMATION_TIMEOUT_MS
        assertTrue(a.turn(b))
    }

    @Test
    fun refusalsCountForEachMessage() {
        assertTrue(b.exchange.send(picture(1), a.id, ChatPictureExchange.Place(0)))
        repeat(ChatPictureExchange.MAX_REFUSALS - 1) {
            assertNotNull(b.exchange.nextMessage(false, 0))
            b.exchange.turnedAway()
        }
        // An answer that the link takes does not start the picture's count again, nor use it up.
        assertTrue(a.exchange.send(picture(2, padding = 0), b.id, ChatPictureExchange.Place(0)))
        assertTrue(a.turn(b))
        assertNotNull(b.exchange.nextMessage(false, 0))
        b.exchange.turnedAway()
        assertEquals(sending(ChatPictureSender.State.SENDING), b.state())
        assertTrue(b.turn(a))
        val outgoing = a.exchange.rows.last { it.direction == ChatMessage.Direction.OUTGOING }
        assertEquals(sending(ChatPictureSender.State.CONFIRMED), outgoing.state)
        assertNotNull(b.exchange.nextMessage(false, 0))
        b.exchange.turnedAway()
        assertEquals(sending(ChatPictureSender.State.STALLED), b.state())
    }

    @Test
    fun picturesWaitForTheDecoderOneAtATimeAndEvictedOnesAreSkipped() {
        for (id in 1..6) {
            val whole = picture(id, padding = 0)
            val part = ChatPicturePart(whole.id, whole.digest, whole.data.size, 0, 16, 12, whole.data)
            b.exchange.received(ChatContent.PicturePart(part), a.id, ChatPictureExchange.Place(0))
        }
        // The receiver holds four: the first two are gone.
        val abandoned = List(2) { ChatPictureExchange.Row.State.Abandoned }
        val checking = List(4) { ChatPictureExchange.Row.State.Checking }
        assertEquals(abandoned + checking, b.exchange.rows.map { it.state })
        for (id in 3..6) {
            val whole = b.exchange.nextUndecoded()!!
            assertEquals(ChatPictureId(ByteArray(16) { id.toByte() }), whole.key.pictureId)
            assertNull(b.exchange.nextUndecoded())
            b.exchange.decoded(whole, true)
        }
        assertNull(b.exchange.nextUndecoded())
    }

    @Test
    fun anIdUsedTwiceDoesNotTakeOverARow() {
        fun arrives(id: Int, padding: Int) {
            val whole = picture(id, padding)
            val part = ChatPicturePart(whole.id, whole.digest, whole.data.size, 0, 16, 12, whole.data)
            b.exchange.received(ChatContent.PicturePart(part), a.id, ChatPictureExchange.Place(0))
            b.exchange.nextUndecoded()?.let { b.exchange.decoded(it, true) }
        }
        arrives(1, 0)
        // Enough others for the receiver to forget the first.
        for (id in 2..ChatPictureReceiver.MAX_FINISHED + 2) arrives(id, 0)
        while (b.exchange.nextMessage(false, 0) != null) {
            b.exchange.accepted("x")
            b.exchange.ended("x", true)
        }
        fun rows() = b.exchange.rows.map { it.copy(picture = null) }
        val before = rows()
        arrives(1, 10)
        assertEquals(before, rows())
        assertFalse(b.exchange.isActive)
        // The same picture again is confirmed again, without a second row.
        arrives(1, 0)
        assertEquals(before, rows())
        assertTrue(b.exchange.isActive)
    }

    @Test
    fun anotherDeviceGetsAFreshCountOfRefusals() {
        assertTrue(a.exchange.send(picture(), b.id, ChatPictureExchange.Place(0)))
        repeat(ChatPictureExchange.MAX_REFUSALS - 1) {
            assertNotNull(a.exchange.nextMessage(false, 0))
            a.exchange.turnedAway()
        }
        a.exchange.connected("cccccccc")
        a.exchange.sendToCurrentPeer(a.exchange.rows[0].id)
        assertEquals("cccccccc", a.exchange.nextMessage(false, 0)?.peerIdHex)
        a.exchange.turnedAway()
        assertEquals(sending(ChatPictureSender.State.SENDING), a.state())
    }

    @Test
    fun metadataIsStrippedBeforeSending() {
        fun bytes(vararg values: Int) = ByteArray(values.size) { values[it].toByte() }
        val plain = picture(padding = 0).data
        fun withInserted(extra: ByteArray) = plain.copyOf(2) + extra + plain.copyOfRange(2, plain.size)
        val extra = bytes(0xFF, 0xE1, 0, 5, 1, 2, 3, 0xFF, 0xFE, 0, 3, 9)
        assertArrayEquals(plain, ChatJpeg.stripped(withInserted(extra)))
        assertArrayEquals(plain, ChatJpeg.stripped(plain))
        assertNull(ChatJpeg.stripped(plain.copyOf(2) + bytes(0xFF, 0xE1, 0xFF, 0xFF)))
        assertNull(ChatJpeg.stripped(bytes(0xFF, 0xD8, 0xFF)))
        assertNull(ChatJpeg.stripped(withInserted(bytes(0xFF, 0xE1, 0, 0))))
    }
}
