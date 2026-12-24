package com.dweekly.cyrinx.messaging

import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import java.util.concurrent.atomic.AtomicInteger

/** The events not read yet. The messenger bounds it, by the two counts. */
internal class EventQueue {
    private val waiting = Channel<SoundMessenger.Event>(Channel.UNLIMITED)
    private val events = AtomicInteger()
    private val messages = AtomicInteger()

    val unreadEvents: Int get() = events.get()

    /** Received messages among them. */
    val unreadMessages: Int get() = messages.get()

    val flow: Flow<SoundMessenger.Event> = flow {
        for (event in waiting) {
            events.decrementAndGet()
            if (event is SoundMessenger.Event.Received) messages.decrementAndGet()
            emit(event)
        }
    }

    fun add(event: SoundMessenger.Event) {
        events.incrementAndGet()
        if (event is SoundMessenger.Event.Received) messages.incrementAndGet()
        waiting.trySend(event)
    }

    /** Ends the flow once what is waiting has been read. */
    fun finish() {
        waiting.close()
    }
}
