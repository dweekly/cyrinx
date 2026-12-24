package com.dweekly.cyrinx.messaging

import kotlinx.coroutines.ExperimentalForInheritanceCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.FlowCollector
import java.util.concurrent.atomic.AtomicBoolean

/** The events not read yet. The messenger bounds it, by the two counts. */
internal class EventQueue {
    private val waiting = ArrayDeque<SoundMessenger.Event>() // the lock for all but the next two
    private val news = Channel<Unit>(Channel.CONFLATED)
    private val collecting = AtomicBoolean()
    private var messages = 0
    private var finished = false

    val unreadEvents: Int get() = synchronized(waiting) { waiting.size }

    /** Received messages among them. */
    val unreadMessages: Int get() = synchronized(waiting) { messages }

    /**
     * An event leaves the queue only as it is handed to the collector, so a cancelled one loses none. That is why
     * this is not a `flow { }`: its `emit` looks for cancellation first, when the event has been taken.
     */
    @OptIn(ExperimentalForInheritanceCoroutinesApi::class)
    val flow: Flow<SoundMessenger.Event> = object : Flow<SoundMessenger.Event> {
        override suspend fun collect(collector: FlowCollector<SoundMessenger.Event>) {
            check(collecting.compareAndSet(false, true)) { "The events are already being collected." }
            try {
                while (true) {
                    currentCoroutineContext().ensureActive()
                    val event = take()
                    if (event != null) collector.emit(event) else if (ended()) break else news.receive()
                }
            } finally {
                collecting.set(false)
            }
        }
    }

    private fun take(): SoundMessenger.Event? =
        synchronized(waiting) {
            waiting.removeFirstOrNull().also { if (it is SoundMessenger.Event.Received) messages-- }
        }

    private fun ended() = synchronized(waiting) { finished && waiting.isEmpty() }

    fun add(event: SoundMessenger.Event) {
        synchronized(waiting) {
            if (finished) return
            waiting += event
            if (event is SoundMessenger.Event.Received) messages++
        }
        news.trySend(Unit)
    }

    /** Ends the flow once what is waiting has been read. */
    fun finish() {
        synchronized(waiting) { finished = true }
        news.trySend(Unit)
    }
}
