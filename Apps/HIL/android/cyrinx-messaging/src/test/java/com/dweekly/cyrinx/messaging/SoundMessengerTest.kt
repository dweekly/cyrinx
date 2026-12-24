package com.dweekly.cyrinx.messaging

import com.dweekly.cyrinx.audio.LinkEvent
import com.dweekly.cyrinx.messaging.SoundMessenger.Event
import com.dweekly.cyrinx.messaging.SoundMessenger.Failure
import com.dweekly.cyrinx.messaging.SoundMessenger.Outcome
import com.dweekly.cyrinx.messaging.SoundMessenger.SendException
import com.dweekly.cyrinx.messaging.SoundMessenger.StartException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicLong

/** The messenger's own rules, over a scripted link. SoundMessengerPairTest runs the real one. */
class SoundMessengerTest {
    /** A link whose events, messages and state a test sets. */
    private class ScriptedLink : MessengerLink {
        val events = ArrayDeque<LinkEvent>()
        val messages = ArrayDeque<Pair<ByteArray, SoundMessenger.Connection>>()
        val calls = ArrayList<String>()
        var now = LinkState(tick = 1, stopped = false, failed = false, connectionOpen = false)
        var full = false
        private var commands = 100L

        override fun start() = true
        override fun send(message: ByteArray, connection: Long): Long? = if (full) null else ++commands
        override fun cancel(transfer: Long) = calls.add("cancel $transfer")
        override fun disconnect() = calls.add("disconnect")
        override fun stop() = calls.add("stop")
        override fun service() = true
        override fun nextEvent() = events.removeFirstOrNull()
        override fun nextMessage() = messages.removeFirstOrNull()
        override fun state() = now
        override fun close() {
            calls += "close"
        }

        fun event(
            kind: Int, state: Int = 0, connection: Long = 0, peer: Long = 0, command: Long = 0, transfer: Long = 0,
            outcome: Int = 0, reason: Int = 0, direction: Int = LinkCodes.DIRECTION_OUTBOUND,
        ) {
            events += LinkEvent(
                kind, 0, state, reason, outcome, direction, 0, peer, 0, 0, 0, 0, 0, 0, command, transfer,
                connection, 0, 0, 0, 0, 0, null,
            )
        }

        fun connected(id: Long, peer: Long) = event(LinkCodes.EVENT_CONNECTION, LinkCodes.CONNECTION_ACTIVE, id, peer)
    }

    private class ScriptedSound(val link: ScriptedLink = ScriptedLink(), override val needsPump: Boolean = false) : MessengerSound {
        var refusal: Exception? = null
        var trouble: String? = null
        override fun open(configuration: SoundMessenger.Configuration): MessengerLink = refusal?.let { throw it } ?: link
        override fun problem() = trouble
    }

    private val sound = ScriptedSound()
    private val link = sound.link
    private val messenger = SoundMessenger(SoundMessenger.Configuration(maxMessageBytes = 100), sound)
    private val one = SoundMessenger.Connection(1, SoundMessenger.Peer(0xA))
    private val two = SoundMessenger.Connection(2, SoundMessenger.Peer(0xB))

    private suspend fun connect() {
        messenger.start()
        link.connected(1, 0xA)
        messenger.update()
    }

    private suspend fun refusal(message: ByteArray, connection: SoundMessenger.Connection, id: SoundMessenger.SendId = SoundMessenger.SendId()) =
        try {
            messenger.send(message, connection, id)
            null
        } catch (e: SendException) {
            e.reason
        }

    private suspend fun failedStart(messenger: SoundMessenger) =
        try {
            messenger.start()
            null
        } catch (e: StartException) {
            e.reason
        }

    @Test
    fun aSendGoesOnlyToTheConnectionItNames() = runBlocking {
        assertEquals(SendException.Reason.NOT_CONNECTED, refusal(byteArrayOf(1), one))
        connect()
        assertEquals(null, refusal(byteArrayOf(1), one))
        link.connected(2, 0xB)
        messenger.update()
        assertEquals(SendException.Reason.NOT_CONNECTED, refusal(byteArrayOf(1), one))
        assertEquals(null, refusal(byteArrayOf(1), two))
        messenger.stopNow()
        val seen = messenger.events.toList()
        assertEquals(
            listOf(Event.PeerFound(one.peer), Event.Connected(one), Event.Disconnected(one), Event.PeerFound(two.peer), Event.Connected(two)),
            seen.take(5),
        )
    }

    @Test
    fun badMessagesAreRefusedAtOnce() = runBlocking {
        connect()
        assertEquals(SendException.Reason.EMPTY, refusal(ByteArray(0), one))
        assertEquals(SendException.Reason.TOO_LONG, refusal(ByteArray(101), one))
        val id = SoundMessenger.SendId()
        assertSame(id, messenger.send(ByteArray(100), one, id))
        assertEquals(SendException.Reason.DUPLICATE_ID, refusal(byteArrayOf(1), one, id))
        repeat(SoundMessenger.MAX_WAITING - 1) { assertEquals(null, refusal(byteArrayOf(1), one)) }
        assertEquals(SendException.Reason.TOO_MANY_WAITING, refusal(byteArrayOf(1), one))
    }

    @Test
    fun aFullLinkRefusesAndKeepsNothing() = runBlocking {
        connect()
        link.full = true
        assertEquals(SendException.Reason.TOO_MANY_WAITING, refusal(byteArrayOf(1), one))
        messenger.stopNow()
        assertFalse(messenger.events.toList().any { it is Event.Sent })
    }

    @Test
    fun everySendEndsOnceAndStoppingNeverClaimsTooMuch() = runBlocking {
        connect()
        val ids = List(4) { messenger.send(byteArrayOf(1), one) } // commands 101 to 104
        link.event(LinkCodes.EVENT_TRANSFER, LinkCodes.TRANSFER_TERMINAL, command = 101, transfer = 11, outcome = LinkCodes.OUTCOME_RECEIPT_CONFIRMED)
        link.event(LinkCodes.EVENT_COMMAND_REJECTED, command = 102, reason = LinkCodes.REASON_NOT_CONNECTED)
        link.event(LinkCodes.EVENT_TRANSFER, LinkCodes.TRANSFER_ACCEPTED, command = 103, transfer = 13)
        link.event(LinkCodes.EVENT_TRANSFER, LinkCodes.TRANSFER_ACCEPTED + 1, command = 103, transfer = 13)
        link.event(LinkCodes.EVENT_TRANSFER, LinkCodes.TRANSFER_ACCEPTED, command = 104, transfer = 14)
        messenger.update()
        messenger.stopNow()
        assertEquals(
            listOf(
                Event.Sent(ids[0], Outcome.Delivered),
                Event.Sent(ids[1], Outcome.NotDelivered(SoundMessenger.Reason.ConnectionEnded)),
                Event.Sent(ids[2], Outcome.Unconfirmed), Event.Sent(ids[3], Outcome.Cancelled),
                Event.Disconnected(one), Event.Stopped,
            ),
            messenger.events.toList().drop(2),
        )
    }

    @Test
    fun cancelWaitsForTheTransferAndAsksOnce() = runBlocking {
        connect()
        val id = messenger.send(byteArrayOf(1), one)
        messenger.cancel(id)
        messenger.update()
        assertFalse(link.calls.any { it.startsWith("cancel") })
        link.event(LinkCodes.EVENT_TRANSFER, LinkCodes.TRANSFER_ACCEPTED, command = 101, transfer = 11)
        repeat(3) { messenger.update() }
        assertEquals(listOf("cancel 11"), link.calls)
    }

    @Test
    fun aMessageComesBeforeTheEndOfItsConnectionAndUnreadOnesStayInTheLink() = runBlocking {
        connect()
        repeat(SoundMessenger.MAX_UNREAD_MESSAGES + 2) { link.messages += byteArrayOf(it.toByte()) to one }
        link.event(LinkCodes.EVENT_CONNECTION, LinkCodes.CONNECTION_CLOSED, connection = 1, peer = 0xA)
        messenger.update()
        assertEquals(2, link.messages.size)
        // One reader for the whole test: the rest is taken as it reads.
        val seen = async(start = CoroutineStart.UNDISPATCHED) { messenger.events.toList() }
        messenger.update()
        assertEquals(0, link.messages.size)
        messenger.stopNow()
        val events = seen.await()
        val received = events.filterIsInstance<Event.Received>()
        assertEquals(List(SoundMessenger.MAX_UNREAD_MESSAGES + 2) { it }, received.map { it.message.single().toInt() })
        assertTrue(received.all { it.from == one })
        assertTrue(events.indexOf(received.first()) < events.indexOf(Event.Disconnected(one)))
    }

    @Test
    fun stoppingSaysGoodbyeFirst() = runBlocking {
        connect()
        link.now = link.now.copy(connectionOpen = true)
        val stopping = launch(start = CoroutineStart.UNDISPATCHED) { messenger.stop(goodbyeWithinSeconds = 5) }
        messenger.update()
        messenger.update()
        assertEquals(listOf("disconnect"), link.calls)
        link.now = link.now.copy(connectionOpen = false)
        messenger.update()
        assertEquals(listOf("disconnect", "stop"), link.calls)
        assertTrue(messenger.update()) // the last sound plays out
        link.now = link.now.copy(stopped = true)
        assertFalse(messenger.update())
        stopping.join()
        assertEquals("close", link.calls.last())
        messenger.stop() // again: nothing to wait for
        assertEquals(StartException.Reason.ALREADY_STARTED, failedStart(messenger))
    }

    @Test
    fun aPeerThatNeverAnswersCannotHoldUpStopping() = runBlocking {
        connect()
        link.now = link.now.copy(connectionOpen = true)
        val stopping = launch(start = CoroutineStart.UNDISPATCHED) { messenger.stop(goodbyeWithinSeconds = 5) }
        messenger.update()
        link.now = link.now.copy(tick = 5_001)
        messenger.update()
        link.now = link.now.copy(tick = 15_001)
        assertFalse(messenger.update())
        stopping.join()
        assertEquals(listOf("disconnect", "stop", "close"), link.calls)
    }

    @Test
    fun troubleEndsItOnceAndSaysWhy() = runBlocking {
        connect()
        sound.trouble = "unplugged"
        assertFalse(messenger.update())
        assertFalse(messenger.update())
        assertEquals(
            listOf(Event.Disconnected(one), Event.Failed(Failure.SoundStopped("unplugged")), Event.Stopped),
            messenger.events.toList().drop(2),
        )
        assertEquals(listOf("close"), link.calls)
    }

    @Test
    fun lostEventsAndUnreadEventsAreFailures() = runBlocking {
        connect()
        link.event(LinkCodes.EVENT_EVENTS_LOST)
        assertFalse(messenger.update())
        assertTrue(messenger.events.toList().any { it == Event.Failed(Failure.Link("it lost events")) })

        val idle = ScriptedSound()
        val unread = SoundMessenger(SoundMessenger.Configuration(), idle)
        unread.start()
        for (i in 0..SoundMessenger.MAX_UNREAD_EVENTS) idle.link.event(LinkCodes.EVENT_PEER_FOUND, peer = i + 1L)
        assertFalse(unread.update())
        assertTrue(unread.events.toList().contains(Event.Failed(Failure.EventsNotRead)))
    }

    @Test
    fun realSoundThatStandsStillIsAFailure() = runBlocking {
        val clock = AtomicLong() // a second passes each time it is read
        val still = ScriptedSound(needsPump = true)
        val messenger = SoundMessenger(SoundMessenger.Configuration(), still) { clock.addAndGet(1_000_000_000) }
        messenger.start() // it now serves itself
        val events = messenger.events.toList()
        assertEquals(listOf(Event.Failed(Failure.SoundStopped("the microphone and speaker went silent")), Event.Stopped), events)
    }

    @Test
    fun startSaysWhyAndCanBeTriedAgain() = runBlocking {
        sound.refusal = StartException(StartException.Reason.MICROPHONE_REFUSED, "no")
        assertEquals(StartException.Reason.MICROPHONE_REFUSED, failedStart(messenger))
        sound.refusal = IllegalStateException("busy")
        assertEquals(StartException.Reason.SOUND_UNAVAILABLE, failedStart(messenger))
        sound.refusal = null
        assertEquals(null, failedStart(messenger))
        assertEquals(StartException.Reason.ALREADY_STARTED, failedStart(messenger))
        for (limit in listOf(0, -1, 65_537)) {
            assertEquals(
                StartException.Reason.INVALID_CONFIGURATION,
                failedStart(SoundMessenger(SoundMessenger.Configuration(maxMessageBytes = limit), sound)),
            )
        }
    }

    @Test
    fun stoppingBeforeStartingEndsTheEvents() = runBlocking {
        messenger.stop()
        assertEquals(listOf(Event.Stopped), messenger.events.toList())
        assertEquals(StartException.Reason.ALREADY_STARTED, failedStart(messenger))
    }

    @Test
    fun outcomesNeverClaimTooMuch() {
        fun of(outcome: Int, reason: Int = 0) = LinkCodes.outcome(outcome, reason)
        assertEquals(Outcome.Delivered, of(LinkCodes.OUTCOME_RECEIPT_CONFIRMED))
        assertEquals(Outcome.Unconfirmed, of(LinkCodes.OUTCOME_UNCONFIRMED))
        assertEquals(Outcome.Cancelled, of(LinkCodes.OUTCOME_CANCELLED, LinkCodes.REASON_CANCEL_BEFORE_RENDER))
        assertEquals(Outcome.Unconfirmed, of(LinkCodes.OUTCOME_CANCELLED, LinkCodes.REASON_CANCEL_BEFORE_RENDER + 1))
        assertEquals(Outcome.NotDelivered(SoundMessenger.Reason.Incomplete), of(LinkCodes.OUTCOME_PARTIAL))
        assertEquals(Outcome.NotDelivered(SoundMessenger.Reason.OtherDeviceFull), of(5, LinkCodes.REASON_REMOTE_REFUSED))
        assertEquals(Outcome.NotDelivered(SoundMessenger.Reason.Other(18)), of(5, 18))
    }

    /** Stops without a goodbye, playing the link's part. */
    private suspend fun SoundMessenger.stopNow() = kotlinx.coroutines.coroutineScope {
        link.now = link.now.copy(connectionOpen = false, stopped = true)
        val stopping = launch(start = CoroutineStart.UNDISPATCHED) { stop(goodbyeWithinSeconds = 0) }
        while (update()) Unit
        stopping.join()
    }
}
