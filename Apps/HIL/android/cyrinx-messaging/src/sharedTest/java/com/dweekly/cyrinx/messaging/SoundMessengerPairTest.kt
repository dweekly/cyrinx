package com.dweekly.cyrinx.messaging

import com.dweekly.cyrinx.messaging.SoundMessenger.Event
import com.dweekly.cyrinx.messaging.SoundMessenger.Outcome
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

/**
 * Two real C links through JNI, joined by perfect and silent air. SIMULATED: no microphone or speaker, and
 * it says nothing about real rooms. The unit tests run it with the C code built for this computer; it also runs
 * on a phone.
 */
class SoundMessengerPairTest {
    /** Reads one messenger's events, and hands out the ones a test waits for. */
    private class Reader(messenger: SoundMessenger, scope: CoroutineScope) {
        val connections = Channel<SoundMessenger.Connection>(Channel.UNLIMITED)
        val messages = Channel<ByteArray>(Channel.UNLIMITED)
        val outcomes = Channel<Outcome>(Channel.UNLIMITED)
        val all = scope.async {
            messenger.events.onEach {
                when (it) {
                    is Event.Connected -> connections.send(it.connection)
                    is Event.Received -> messages.send(it.message)
                    is Event.Sent -> outcomes.send(it.outcome)
                    else -> {}
                }
            }.toList()
        }
    }

    private fun joined(
        pair: Pair<SoundMessenger, SoundMessenger> = SoundMessenger.pair(),
        test: suspend CoroutineScope.(SoundMessenger, SoundMessenger, Reader, Reader) -> Unit,
    ) =
        runBlocking(Dispatchers.Default) {
            withTimeout(240_000) {
                val (a, b) = pair
                val (atA, atB) = Reader(a, this) to Reader(b, this)
                a.start()
                b.start()
                test(a, b, atA, atB)
            }
        }

    @Test
    fun messagesArriveBothWaysEachWithOneOutcome() = joined { a, b, atA, atB ->
        val (toB, toA) = atA.connections.receive() to atB.connections.receive()
        assertNotEquals(toA.peer, toB.peer)
        val hello = "hello".toByteArray()
        val answer = ByteArray(3_000) { (it % 251).toByte() }
        val first = a.send(hello, toB)
        assertArrayEquals(hello, atB.messages.receive())
        b.send(answer, toA)
        assertArrayEquals(answer, atA.messages.receive())
        assertEquals(Outcome.Delivered, atA.outcomes.receive())
        assertEquals(Outcome.Delivered, atB.outcomes.receive())
        listOf(async { a.stop() }, async { b.stop() }).awaitAll()
        val (eventsA, eventsB) = atA.all.await() to atB.all.await()
        assertEquals(1, eventsA.count { it == Event.Sent(first, Outcome.Delivered) })
        assertEquals(listOf(toB), eventsA.filterIsInstance<Event.Received>().map { it.from })
        assertEquals(1, eventsA.count { it == Event.Disconnected(toB) })
        assertEquals(Event.Stopped to Event.Stopped, eventsA.last() to eventsB.last())
    }

    @Test
    fun aDeviceThatStopsRightAfterAMessageArrivedStillConfirmsIt() = joined { a, b, atA, atB ->
        a.send("one last thing".toByteArray(), atA.connections.receive())
        atB.messages.receive()
        b.stop()
        assertEquals(Event.Stopped, atB.all.await().last())
        assertEquals(Outcome.Delivered, atA.outcomes.receive())
        a.stop(goodbyeWithinSeconds = 0)
        assertEquals(Event.Stopped, atA.all.await().last())
    }

    @Test
    fun aMessageGivenUpWhileAnotherPlaysIsNeverHeard() = joined { a, b, atA, atB ->
        val toB = atA.connections.receive()
        // Long enough to still play when a busy machine gets to the cancel.
        val (long, short) = ByteArray(20_000) { 7 } to "and this".toByteArray()
        val first = a.send(long, toB)
        val second = a.send("never mind".toByteArray(), toB)
        a.cancel(second)
        val third = a.send(short, toB)
        repeat(3) { atA.outcomes.receive() }
        assertArrayEquals(long, atB.messages.receive())
        assertArrayEquals(short, atB.messages.receive())
        listOf(async { a.stop(goodbyeWithinSeconds = 0) }, async { b.stop(goodbyeWithinSeconds = 0) }).awaitAll()
        val ended = atA.all.await().filterIsInstance<Event.Sent>().associate { it.id to it.outcome }
        assertEquals(mapOf(first to Outcome.Delivered, second to Outcome.Cancelled, third to Outcome.Delivered), ended)
        assertEquals(2, atB.all.await().count { it is Event.Received })
    }

    @Test
    fun aPairForEveryProcessorLeavesRoomForTheReaders() = runBlocking(Dispatchers.Default) {
        withTimeout(240_000) {
            List(Runtime.getRuntime().availableProcessors()) {
                async {
                    val (a, b) = SoundMessenger.pair()
                    a.start()
                    b.start()
                    a.events.first { it is Event.Connected }
                    a.stop(goodbyeWithinSeconds = 0)
                    b.stop(goodbyeWithinSeconds = 0)
                }
            }.awaitAll()
        }
        Unit
    }

    @Test
    fun twoPhonesHearEachOther() {
        val air = JoinedAir()
        val phones = List(2) { SoundMessenger(SoundMessenger.Configuration(SoundMessenger.Device.PHONE), air.End(it)) }
        air.connect(phones[0], phones[1])
        joined(phones[0] to phones[1]) { a, b, atA, atB ->
            a.send("hello".toByteArray(), atA.connections.receive())
            assertArrayEquals("hello".toByteArray(), atB.messages.receive())
            assertEquals(Outcome.Delivered, atA.outcomes.receive())
            listOf(async { a.stop() }, async { b.stop() }).awaitAll()
        }
    }
}
