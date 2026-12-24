package com.dweekly.cyrinx.messaging

import com.dweekly.cyrinx.audio.LinkEvent
import com.dweekly.cyrinx.messaging.SoundMessenger.Event
import com.dweekly.cyrinx.messaging.SoundMessenger.Failure
import com.dweekly.cyrinx.messaging.SoundMessenger.Outcome
import com.dweekly.cyrinx.messaging.SoundMessenger.SendException
import com.dweekly.cyrinx.messaging.SoundMessenger.StartException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.Timeout
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/** The messenger's own rules, over a scripted link. SoundMessengerPairTest runs the real one. */
class SoundMessengerTest {
    /** A link whose events, messages and state a test sets. */
    private class ScriptedLink : MessengerLink {
        val events = ArrayDeque<LinkEvent>()
        val messages = ArrayDeque<ReceivedMessage>()

        /** Messages the session engine holds until the store above is empty. */
        val held = ArrayDeque<ReceivedMessage>()
        var closing: Exception? = null
        var starting: Throwable? = null
        var onService = {}
        var cancelRefusals = 0
        val calls = ArrayList<String>()
        var now = LinkState(tick = 1, stopped = false, failed = false, connectionOpen = false)
        var full = false
        private var commands = 100L

        override fun start() = starting?.let { throw it } ?: true
        override fun send(message: ByteArray, connection: Long): Long? = if (full) null else ++commands
        override fun cancel(transfer: Long): Boolean {
            calls.add("cancel $transfer")
            return cancelRefusals-- <= 0
        }
        override fun disconnect() = calls.add("disconnect")
        override fun stop() = calls.add("stop")
        override fun service(): Boolean {
            onService()
            if (messages.isEmpty()) while (true) messages += held.removeFirstOrNull() ?: break
            return true
        }
        override fun nextEvent() = events.removeFirstOrNull()
        override fun nextMessage(through: Long) =
            if ((messages.firstOrNull()?.connection ?: through) > through) null else messages.removeFirstOrNull()
        override fun state() = now
        override fun close() {
            calls += "close"
            closing?.let { throw it }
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
        val opening = CountDownLatch(1)
        var gate = CountDownLatch(0) // opening waits for it
        override fun open(configuration: SoundMessenger.Configuration): MessengerLink {
            opening.countDown()
            gate.await()
            return refusal?.let { throw it } ?: link
        }
        override fun problem() = trouble
    }

    @get:Rule val limit: Timeout = Timeout.seconds(60)

    private val sound = ScriptedSound()
    private val link = sound.link
    private val messenger = SoundMessenger(SoundMessenger.Configuration(maxMessageBytes = 100), sound)
    private val one = SoundMessenger.Connection(1, SoundMessenger.Peer(0xA), messenger.owner)
    private val two = SoundMessenger.Connection(2, SoundMessenger.Peer(0xB), messenger.owner)

    private fun message(number: Int, connection: Long = 1, peer: Long = 0xA) = ReceivedMessage(byteArrayOf(number.toByte()), connection, peer)

    private fun received(events: List<Event>) = events.filterIsInstance<Event.Received>().map { it.message.single().toInt() }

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
        val sameNumbers = SoundMessenger.Connection(1, one.peer, owner = "another messenger")
        assertEquals(SendException.Reason.NOT_CONNECTED, refusal(byteArrayOf(1), sameNumbers))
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
    fun cancelWaitsForTheTransferAndAsksUntilTheLinkHasRoom() = runBlocking {
        connect()
        link.cancelRefusals = 1
        val id = messenger.send(byteArrayOf(1), one)
        messenger.cancel(id)
        messenger.update()
        assertFalse(link.calls.any { it.startsWith("cancel") })
        link.event(LinkCodes.EVENT_TRANSFER, LinkCodes.TRANSFER_ACCEPTED, command = 101, transfer = 11)
        repeat(4) { messenger.update() }
        assertEquals(listOf("cancel 11", "cancel 11"), link.calls)
    }

    @Test
    fun aMessageComesBeforeTheEndOfItsConnectionAndUnreadOnesStayInTheLink() = runBlocking {
        connect()
        repeat(SoundMessenger.MAX_UNREAD_MESSAGES + 2) { link.messages += message(it) }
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
    fun aMessageNeverComesBeforeItsConnection() = runBlocking {
        connect()
        link.event(LinkCodes.EVENT_CONNECTION, LinkCodes.CONNECTION_CLOSED, connection = 1, peer = 0xA)
        link.connected(2, 0xB)
        link.messages += listOf(message(1), message(2, connection = 2, peer = 0xB))
        messenger.update()
        messenger.stopNow()
        val events = messenger.events.toList()
        val from = { connection: SoundMessenger.Connection -> events.indexOfFirst { it is Event.Received && it.from == connection } }
        assertTrue(from(one) < events.indexOf(Event.Disconnected(one)))
        assertTrue(events.indexOf(Event.Connected(two)) < from(two))
        assertEquals(listOf(1, 2), received(events))
    }

    @Test
    fun whatHadArrivedOutlivesStopAndFailure() = runBlocking {
        for (fail in listOf(false, true)) {
            val sound = ScriptedSound()
            val messenger = SoundMessenger(SoundMessenger.Configuration(), sound)
            messenger.start()
            sound.link.connected(1, 0xA)
            messenger.update()
            val id = messenger.send(byteArrayOf(1), messenger.connected())
            repeat(20) { sound.link.messages += message(it) }
            repeat(4) { sound.link.held += message(20 + it) }
            messenger.update()
            if (fail) sound.link.event(LinkCodes.EVENT_EVENTS_LOST) else launch(start = CoroutineStart.UNDISPATCHED) { messenger.stop(0) }
            sound.link.now = sound.link.now.copy(stopped = !fail)
            while (messenger.update()) Unit
            val events = messenger.events.toList()
            assertEquals(List(24) { it }, received(events))
            assertEquals(1, events.count { it is Event.Sent && it.id === id })
        }
    }

    /** Reads up to the connection; what follows stays for the next collector. */
    private suspend fun SoundMessenger.connected() = (events.first { it is Event.Connected } as Event.Connected).connection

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
    fun stopWhileOpeningWaitsAndClosesWhatWasOpened() = runBlocking {
        sound.gate = CountDownLatch(1)
        val starting = launch(Dispatchers.Default) { messenger.start() }
        sound.opening.await()
        val stopping = launch(start = CoroutineStart.UNDISPATCHED) { messenger.stop() }
        val waited = stopping.isActive
        sound.gate.countDown()
        assertTrue(waited)
        stopping.join()
        starting.join()
        assertEquals(listOf("close"), link.calls)
        assertEquals(listOf(Event.Stopped), messenger.events.toList())
    }

    @Test
    fun stopWhileOpeningAlsoEndsWhenOpeningFails() = runBlocking {
        sound.gate = CountDownLatch(1)
        sound.refusal = IllegalStateException("busy")
        val starting = async(Dispatchers.Default) { failedStart(messenger) }
        sound.opening.await()
        val stopping = launch(start = CoroutineStart.UNDISPATCHED) { messenger.stop() }
        val waited = stopping.isActive
        sound.gate.countDown()
        assertTrue(waited)
        stopping.join()
        assertEquals(StartException.Reason.SOUND_UNAVAILABLE, starting.await())
        assertEquals(listOf(Event.Stopped), messenger.events.toList())
    }

    @Test
    fun aCancelledStartLetsGoOfTheSound() = runBlocking {
        val sound = ScriptedSound(needsPump = true)
        val messenger = SoundMessenger(SoundMessenger.Configuration(), sound)
        sound.gate = CountDownLatch(1)
        val starting = launch(Dispatchers.Default) { messenger.start() }
        sound.opening.await()
        starting.cancel()
        sound.gate.countDown()
        starting.join()
        assertEquals("close", sound.link.calls.last())
        assertEquals(listOf(Event.Stopped), messenger.events.toList())
        messenger.stop() // returns
    }

    @Test
    fun troubleWhileClosingStillEndsEverything() = runBlocking {
        connect()
        link.closing = IllegalStateException("release failed")
        messenger.stopNow()
        val why = Failure.SoundStopped("it did not close well: release failed")
        assertEquals(listOf(Event.Failed(why), Event.Stopped), messenger.events.toList().takeLast(2))
        val steps = ArrayList<Int>()
        val thrown = runCatching { doAll(listOf({ steps += 1; error("first") }, { steps += 2; error("second") }, { steps += 3 })) }
        assertEquals("first" to listOf(1, 2, 3), thrown.exceptionOrNull()?.message to steps)
    }

    @Test
    fun aReceiptInTheLastMomentStillCounts() = runBlocking {
        connect()
        val id = messenger.send(byteArrayOf(1), one) // command 101
        link.event(LinkCodes.EVENT_TRANSFER, LinkCodes.TRANSFER_ACCEPTED + 1, command = 101, transfer = 11)
        messenger.update()
        var services = 0
        link.onService = {
            services += 1
            // The first is the update's, the second the one that ends the messenger.
            if (services == 2) link.event(LinkCodes.EVENT_TRANSFER, LinkCodes.TRANSFER_TERMINAL, command = 101, transfer = 11, outcome = LinkCodes.OUTCOME_RECEIPT_CONFIRMED)
        }
        sound.trouble = "unplugged"
        assertFalse(messenger.update())
        assertEquals(listOf(Event.Sent(id, Outcome.Delivered)), messenger.events.toList().filterIsInstance<Event.Sent>())
    }

    @Test
    fun afterLostEventsNoSendIsCalledUnheard() = runBlocking {
        connect()
        val id = messenger.send(byteArrayOf(1), one)
        link.event(LinkCodes.EVENT_EVENTS_LOST)
        assertFalse(messenger.update())
        assertTrue(messenger.events.toList().contains(Event.Sent(id, Outcome.Unconfirmed)))
    }

    @Test
    fun aFailedStartAlsoReportsThatClosingFailed() = runBlocking {
        val release = IllegalStateException("release failed")
        link.starting = IllegalStateException("start failed")
        link.closing = release
        val why = runCatching { messenger.start() }.exceptionOrNull() as StartException
        assertEquals(StartException.Reason.SOUND_UNAVAILABLE, why.reason)
        assertEquals(listOf<Throwable>(release), why.suppressed.toList())
    }

    @Test
    fun aMissingNativeFunctionLeavesNothingBehind() = runBlocking {
        link.starting = UnsatisfiedLinkError("no such function")
        assertTrue(runCatching { messenger.start() }.exceptionOrNull() is UnsatisfiedLinkError)
        assertEquals(listOf("close"), link.calls)
        messenger.stop()
        assertEquals(listOf<Event>(Event.Stopped), messenger.events.toList())
    }

    @Test
    fun aStartThatThrowsClosesTheSoundAndCanBeTriedAgain() = runBlocking {
        link.starting = IllegalStateException("no")
        assertEquals(StartException.Reason.SOUND_UNAVAILABLE, failedStart(messenger))
        assertEquals(listOf("close"), link.calls)
        link.starting = null
        assertEquals(null, failedStart(messenger))
    }

    @Test
    fun devicesAreReleasedOnlyAfterTheirThreadsEnded() {
        val threadEnds = CountDownLatch(1)
        val released = CountDownLatch(1)
        val stuck = { millis: Long -> millis > 5_000 && threadEnds.await(millis, TimeUnit.MILLISECONDS) }
        assertEquals("an audio thread is stuck", runCatching { closeSound(stuck, listOf(released::countDown)) }.exceptionOrNull()?.message)
        assertFalse(released.await(50, TimeUnit.MILLISECONDS))
        threadEnds.countDown()
        assertTrue(released.await(30, TimeUnit.SECONDS))

        val steps = ArrayList<String>()
        val throwing = { _: Long -> steps += "stop"; if (steps.size == 1) error("device") else true }
        assertEquals("device", runCatching { closeSound(throwing, listOf({ steps += "release" })) }.exceptionOrNull()?.message)
        assertEquals(listOf("stop", "stop", "release"), steps)
    }

    @Test
    fun aRefusedStartIsAFailure() = runBlocking {
        messenger.start()
        link.event(LinkCodes.EVENT_COMMAND_REJECTED, command = LinkCodes.START_COMMAND, reason = 17)
        assertFalse(messenger.update())
        assertEquals(listOf(Event.Failed(Failure.Link("it refused to start")), Event.Stopped), messenger.events.toList())
    }

    @Test
    fun aCancelledCollectorLosesNothingAndASecondOneIsRefused() = runBlocking {
        val queue = EventQueue()
        repeat(2_000) { round ->
            val seen = ArrayList<Event>()
            val collecting = launch(Dispatchers.Default) { queue.flow.collect { seen += it } }
            val event = Event.PeerFound(SoundMessenger.Peer(round.toLong()))
            queue.add(event)
            collecting.cancel()
            collecting.join()
            if (seen.isEmpty()) assertEquals(event, queue.flow.first()) else assertEquals(listOf<Event>(event), seen)
            assertEquals(0, queue.unreadEvents)
        }
        val collecting = launch(start = CoroutineStart.UNDISPATCHED) { queue.flow.toList() }
        assertTrue(runCatching { queue.flow.first() }.exceptionOrNull() is IllegalStateException)
        queue.finish()
        collecting.join()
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
        assertEquals(Outcome.NotDelivered(SoundMessenger.Reason.Incomplete), of(LinkCodes.OUTCOME_PARTIAL, LinkCodes.REASON_RETRIES_EXHAUSTED))
        assertEquals(Outcome.NotDelivered(SoundMessenger.Reason.Refused), of(LinkCodes.OUTCOME_PARTIAL, LinkCodes.REASON_REMOTE_REFUSED))
        assertEquals(Outcome.NotDelivered(SoundMessenger.Reason.Refused), of(5, LinkCodes.REASON_REMOTE_REFUSED))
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
