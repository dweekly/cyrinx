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
            val content = exchange.nextMessage(personWaiting = false, nowMs = nowMs) ?: return false
            messages += 1
            assertFalse(exchange.accepted("$messages"))
            if (delivered) other.exchange.received(content, id, 0)?.let { other.exchange.decoded(it, shown) }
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
        assertTrue(a.exchange.send(picture, 3))
        while (a.turn(b)) Unit
        assertEquals(sending(ChatPictureSender.State.AWAITING_CONFIRMATION), a.state())
        assertEquals(ChatPictureExchange.Row.State.Received, b.state())
        assertTrue(picture.data.contentEquals(b.exchange.rows[0].picture!!.data))
        assertTrue(b.turn(a))
        assertEquals(sending(ChatPictureSender.State.CONFIRMED), a.state())
        assertEquals(3, a.exchange.rows[0].precedingMessageCount)
        assertFalse(a.exchange.isActive || b.exchange.isActive)
    }

    @Test
    fun thePersonGoesFirstButAnswersDoNotWait() {
        assertTrue(a.exchange.send(picture(padding = 0), 0))
        assertNull(a.exchange.nextMessage(personWaiting = true, nowMs = 0))
        assertTrue(a.turn(b))
        val answer = b.exchange.nextMessage(personWaiting = true, nowMs = 0) as ChatContent.PictureStatus
        assertEquals(ChatPictureStatus.State.COMPLETE, answer.status.state)
    }

    @Test
    fun aPictureTheSystemCannotDecodeIsRefused() {
        assertTrue(a.exchange.send(picture(), 0))
        while (a.turn(b, shown = false)) Unit
        assertEquals(ChatPictureExchange.Row.State.Refused, b.state())
        assertNull(b.exchange.rows[0].picture)
        assertTrue(b.turn(a))
        assertEquals(sending(ChatPictureSender.State.REFUSED), a.state())
    }

    @Test
    fun itResumesWithTheSamePeerAndAsksForAnother() {
        assertTrue(a.exchange.send(picture(), 0))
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
        assertTrue(a.exchange.send(picture(), 0))
        assertTrue(a.turn(b, delivered = false))
        assertFalse(a.turn(b))
        assertEquals(sending(ChatPictureSender.State.STALLED), a.state())
        a.exchange.resume(a.exchange.rows[0].id)
        while (a.turn(b)) Unit
        assertEquals(ChatPictureExchange.Row.State.Received, b.state())
    }

    @Test
    fun aBusyLinkIsTriedAgainThenThePictureStops() {
        assertTrue(a.exchange.send(picture(), 0))
        repeat(ChatPictureExchange.MAX_REFUSALS) {
            assertNotNull(a.exchange.nextMessage(false, 0))
            a.exchange.turnedAway()
        }
        assertEquals(sending(ChatPictureSender.State.STALLED), a.state())
    }

    @Test
    fun silenceAsksTwiceThenSaysUnconfirmed() {
        assertTrue(a.exchange.send(picture(), 0))
        for (minute in 0..3) {
            a.nowMs = minute * ChatPictureExchange.CONFIRMATION_TIMEOUT_MS
            while (a.turn(b)) Unit
        }
        assertEquals(5, a.messages)
        assertEquals(sending(ChatPictureSender.State.UNCONFIRMED), a.state())
    }

    @Test
    fun cancelBeforeAndAfterTheLinkTookThePart() {
        assertTrue(a.exchange.send(picture(1), 0))
        assertTrue(a.exchange.send(picture(2), 0))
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
        for (id in 0 until ChatPictureExchange.MAX_UNFINISHED_SENDS) assertTrue(a.exchange.send(picture(id), 0))
        assertFalse(a.exchange.send(picture(99), 0))
        // Twenty pictures of about 60 KB: the oldest are let go, the rows stay.
        for (id in 100 until 120) {
            val whole = picture(id, 60_000)
            fun part(from: Int, to: Int) =
                ChatContent.PicturePart(
                    ChatPicturePart(whole.id, whole.digest, whole.data.size, from, 16, 12, whole.data.copyOfRange(from, to)),
                )
            assertNull(b.exchange.received(part(0, 32_000), a.id, 0))
            b.exchange.decoded(b.exchange.received(part(32_000, whole.data.size), a.id, 0)!!, true)
        }
        assertEquals(20, b.exchange.rows.size)
        assertEquals(ChatPictureExchange.MAX_KEPT_BYTES / 60_646, b.exchange.rows.count { it.picture != null })
        assertNotNull(b.exchange.rows.last().picture)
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
