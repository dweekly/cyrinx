package com.dweekly.cyrinx.messaging

import android.content.Context
import com.dweekly.cyrinx.audio.LinkEvent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * **Experimental, and not published as a package.** Sends and receives messages by sound: it opens the
 * microphone and the speaker, finds a nearby device that also runs Cyrinx, connects by itself, and
 * carries your bytes both ways.
 *
 * ```kotlin
 * val messenger = SoundMessenger(context)
 * messenger.start()
 * messenger.events.collect { event ->
 *     when (event) {
 *         is SoundMessenger.Event.Connected -> messenger.send("Hello".toByteArray(), event.connection)
 *         is SoundMessenger.Event.Received -> show(event.message, event.from.peer)
 *         else -> {}
 *     }
 * }
 * ```
 *
 * Before you use it:
 * - **Anyone in earshot can receive what you send, and nothing proves who sent what you receive.**
 *   Nothing is encrypted. Check what arrives, and ask the person before you save or open it.
 * - **So far it has only been run in simulation.** The parts below it have carried messages between two
 *   Android phones with real sound.
 * - People hear it. It plays at the media volume the person has set and never changes that, so nothing
 *   connects while that is at zero.
 * - It takes time. SIMULATED, without echo or noise: connecting took 4 to 13 seconds in most runs and 35 in
 *   the slowest. Between two phones, a text of up to 238 bytes then arrives in 1 to 2 seconds on average,
 *   250 bytes in 5 to 8, and a picture of 5,400 bytes in 10 to 12. The confirmation comes after that. A real
 *   room can be slower: show people that your app is still trying.
 * - It connects to any device in earshot that runs Cyrinx, one at a time, and that device may be running a
 *   different app. Begin your messages with a mark of your own, and ignore those without it.
 * - It needs Android 9. Ask the person for `RECORD_AUDIO` before [start]; the library adds it to your
 *   manifest.
 * - Android takes the microphone away from an app that has left the screen, so call [stop] then.
 *
 * Collect [events] for as long as the messenger runs. Received messages wait for you, but only 24:
 * after that the other device is told that this one is full. If about a thousand other events pile up,
 * the messenger fails with [Failure.EventsNotRead]. What had arrived by the end can still be read
 * afterwards. **Call [stop] when you are done.** Nothing else ends
 * it: a messenger that you let go of keeps the microphone and speaker.
 *
 * A messenger runs once. After [stop], or after it failed, make a new one. You can call it from any
 * thread; it does its work on a background one.
 *
 * `docs/MESSAGING.md` says more, and `docs/ADD_TO_YOUR_APP.md` shows how to build it into an app and has
 * all the times.
 */
public class SoundMessenger internal constructor(
    private val configuration: Configuration,
    private val sound: MessengerSound,
    private val nanoTime: () -> Long = System::nanoTime,
) {
    /** Opens nothing yet: [start] does, and it also checks the configuration. Any context will do. */
    public constructor(context: Context, configuration: Configuration = Configuration()) :
        this(configuration, PhoneSound(context.applicationContext))

    /** What you can choose. The defaults suit a first try. */
    public data class Configuration(
        /** What this device is. It decides the kind of sound sent; every device listens for both kinds. */
        val device: Device = Device.PHONE,
        /**
         * The largest message to send or accept, from 1 to 65,536 bytes; 32,768 unless you change it. A
         * message has to fit the limits of both devices, so raise it on both. Two devices with different
         * limits still connect.
         */
        val maxMessageBytes: Int = 32_768,
    )

    /** The kinds of device, by what their speakers can play. */
    public enum class Device {
        /** Speakers that can play very high notes, as in a laptop. */
        COMPUTER,

        /** The smaller speaker of a phone. */
        PHONE,
    }

    /**
     * Another device. The number is one it drew when its session started, so it says nothing about who is
     * using the device, and it changes the next time.
     */
    public data class Peer(val id: Long) {
        override fun toString(): String = id.toString(16).padStart(8, '0')
    }

    /** One connection with one device. When a device comes back, that is a new connection. */
    public class Connection internal constructor(
        internal val id: Long,
        public val peer: Peer,
        /** The messenger it belongs to: the numbers of two messengers can be the same. */
        private val owner: Any,
    ) {
        override fun equals(other: Any?): Boolean =
            other is Connection && other.id == id && other.peer == peer && other.owner === owner
        override fun hashCode(): Int = id.hashCode()
        override fun toString(): String = "Connection($peer)"
    }

    /** Names one message you send, so that its [Outcome] can be matched to it. Compared by identity. */
    public class SendId

    /** How a message you sent ended. */
    public sealed interface Outcome {
        /**
         * The other device confirmed that it holds the whole message, unchanged. That does not say that its
         * app has read it, and a confirmation can be faked.
         */
        public data object Delivered : Outcome

        /** The other device does not have the whole message, and its app gets none of it. You can send it again. */
        public data class NotDelivered(val reason: Reason) : Outcome

        /** Nobody can tell. **It may have arrived, so sending it again can deliver it twice.** */
        public data object Unconfirmed : Outcome

        /** It was given up, by [cancel] or [stop], before any of it was played, so nobody heard it. */
        public data object Cancelled : Outcome
    }

    /** Why a message was not delivered. */
    public sealed interface Reason {
        /** The connection ended before the whole message was across. Send it again on the next one. */
        public data object ConnectionEnded : Reason

        /**
         * The other device refused it. It may have too many messages waiting to be read, it may accept only
         * shorter ones, or it gave up on putting this one together. Which one it was is not known here.
         */
        public data object Refused : Reason

        /** Parts of it were still missing when the retries ran out. */
        public data object Incomplete : Reason

        /** Anything else, with the number the C library gave (`CYRINX_LINK_REASON_*`). */
        public data class Other(val code: Int) : Reason
    }

    /**
     * Why a messenger ended by itself, or what went wrong as it ended. The texts are for a log, not for the
     * person. To go on, make a new messenger.
     */
    public sealed interface Failure {
        /** The microphone or speaker stopped working, or no sound has run for five seconds. */
        public data class SoundStopped(val why: String) : Failure

        /** [events] was not read for a long time: more than 1,024 were waiting. */
        public data object EventsNotRead : Failure

        /** The C library failed or refused to start. */
        public data class Link(val why: String) : Failure
    }

    /**
     * One thing that happened, as [events] gives it to you. An app needs at least [Connected], [Received], [Sent]
     * and [Failed].
     */
    public sealed interface Event {
        /** A device was heard. You may show it in a list, or ignore this: the messenger connects by itself. */
        public data class PeerFound(val peer: Peer) : Event

        /** That device has not been heard for about 90 seconds, or too many others were heard since. */
        public data class PeerLost(val peer: Peer) : Event

        /** Now you can send. There is one connection at a time. */
        public data class Connected(val connection: Connection) : Event

        /**
         * The connection ended: the other device said goodbye, or nothing was heard from it for about two and a
         * half minutes. The messenger goes on looking for a device, which may be a different one.
         */
        public data class Disconnected(val connection: Connection) : Event

        /**
         * A whole message arrived, exactly as it was sent. Never trust what it says without a check. It can come
         * shortly after its connection ended.
         */
        public class Received internal constructor(public val message: ByteArray, public val from: Connection) : Event {
            override fun toString(): String = "Received(${message.size} bytes, from=$from)"
        }

        /** Comes exactly once for every message that [send] accepted. */
        public data class Sent(val id: SendId, val outcome: Outcome) : Event

        /** The messenger ended by itself, or its sound did not close well. [Stopped] follows. */
        public data class Failed(val failure: Failure) : Event

        /** The last event. */
        public data object Stopped : Event
    }

    /** Why [start] did not work: [reason] for your code, `message` in English. */
    public class StartException internal constructor(public val reason: Reason, message: String) : Exception(message) {
        public enum class Reason {
            /** This messenger was started before. Make a new one. */
            ALREADY_STARTED,

            /** The app has no `RECORD_AUDIO` permission. */
            MICROPHONE_REFUSED,

            /** The microphone or speaker can't be opened as needed. The message says why. */
            SOUND_UNAVAILABLE,

            /** Android 8 or older. */
            NOT_SUPPORTED_HERE,

            /** [Configuration.maxMessageBytes] is out of range. */
            INVALID_CONFIGURATION,
        }
    }

    /** Why [send] refused a message: [reason] for your code, `message` in English. Nothing of it was sent. */
    public class SendException internal constructor(public val reason: Reason, message: String) : Exception(message) {
        public enum class Reason {
            /**
             * That connection has ended, or the messenger is stopping. Nothing was sent, also not to a device
             * that has connected since. Wait for the next [Event.Connected].
             */
            NOT_CONNECTED,

            /** A message needs at least one byte. */
            EMPTY,

            /** Longer than [Configuration.maxMessageBytes]. */
            TOO_LONG,

            /** Too many messages are still on their way: 4, as a rule. Wait for an [Event.Sent]. */
            TOO_MANY_WAITING,

            /** This [SendId] is in use for a message still on its way. */
            DUPLICATE_ID,
        }
    }

    private val queue = EventQueue()

    /**
     * What happens, in order. It ends after [Event.Stopped]. Collect it in one place at a time: a second
     * collector gets an [IllegalStateException]. When a collector is cancelled, the next one goes on with
     * the event after the last that was handed over. Events from before you began to collect are kept.
     */
    public val events: Flow<Event> = queue.flow

    private class Send(val id: SendId) {
        var transfer = 0L

        /** Some of it may have been played. */
        var maybeHeard = false
        var cancelRequested = false
        var cancelQueued = false
    }

    private sealed interface Phase {
        data object Idle : Phase
        data object Starting : Phase

        /** Stopped while the sound was opening. Whoever opens it closes it again. */
        data object Abandoned : Phase
        data object Running : Phase

        /** Saying goodbye, with a receipt still owed perhaps, until this tick of the link's clock. */
        data class Closing(val until: Long) : Phase

        /** The link was told to stop, and may play out its last sound until this tick. */
        data class Draining(val until: Long) : Phase
        data object Stopped : Phase
    }

    /** Held for every use of what follows. The link decodes under it, so callers suspend, not block. */
    private val mutex = Mutex()
    private var phase: Phase = Phase.Idle
    private var link: MessengerLink? = null
    private val peers = HashSet<Peer>()
    private var connection: Connection? = null
    private val sends = LinkedHashMap<Long, Send>() // by the link's command number
    private var disconnectQueued = false
    private var stopQueued = false
    private var lastClock = -1L
    private var lastClockChange = 0L
    private val ended = CompletableDeferred<Unit>()

    /** Tells this messenger's connections apart from another's. Not `this`, which a saved one would keep. */
    internal val owner = Any()

    /**
     * Opens the microphone and speaker and begins to look for a device. It returns once the sound runs, not
     * once a device is found: that is [Event.Connected], which never comes if nobody is in earshot.
     *
     * Ask the person for `RECORD_AUDIO` first.
     *
     * Throws [StartException]; after any reason but [StartException.Reason.ALREADY_STARTED] you may try again. If
     * the calling coroutine is cancelled meanwhile, the messenger stops.
     */
    public suspend fun start() {
        mutex.withLock {
            if (phase != Phase.Idle) throw StartException(StartException.Reason.ALREADY_STARTED, "This messenger was started before. Make a new one.")
            if (configuration.maxMessageBytes !in 1..LARGEST_MESSAGE) {
                throw StartException(StartException.Reason.INVALID_CONFIGURATION, "maxMessageBytes must be from 1 to $LARGEST_MESSAGE.")
            }
            phase = Phase.Starting
        }
        try {
            // Not cancellable: what was opened has to be kept or closed.
            withContext(NonCancellable + Dispatchers.IO) { open() }
            currentCoroutineContext().ensureActive()
        } catch (e: CancellationException) {
            withContext(NonCancellable + Dispatchers.IO) { mutex.withLock { finish(null) } } // closing can block
            throw e
        }
    }

    private suspend fun open() {
        val opened = try {
            Result.success(sound.open(configuration))
        } catch (t: Throwable) {
            Result.failure(t)
        }
        mutex.withLock {
            val abandoned = phase == Phase.Abandoned
            opened.onFailure {
                if (abandoned) finish(null) else phase = Phase.Idle
                if (it is StartException || it is Error) throw it
                throw StartException(StartException.Reason.SOUND_UNAVAILABLE, "The microphone or speaker can't be used: ${it.message}")
            }
            val link = opened.getOrThrow()
            this.link = link
            if (abandoned) return finish(null)
            val refused = try {
                if (link.start()) null else StartException(StartException.Reason.SOUND_UNAVAILABLE, "The link is busy.")
            } catch (e: Exception) {
                StartException(StartException.Reason.SOUND_UNAVAILABLE, "The link can't start: ${e.message}")
            } catch (e: Error) {
                e
            }
            if (refused != null) {
                this.link = null
                phase = Phase.Idle
                empty(link)?.let(refused::addSuppressed)
                throw refused
            }
            phase = Phase.Running
            lastClockChange = nanoTime()
            if (sound.needsPump) pump()
        }
    }

    /**
     * Queues a message for the device of [connection], and does not wait until it is played. If that connection
     * has ended, the message is not sent, even when another device has taken its place.
     *
     * Messages go out one at a time, in the order you queued them, so a short one waits for a long one before
     * it. At most 4 can be on their way. Up to 238 bytes travel in one short sound; anything longer needs sounds
     * of about 4 seconds.
     *
     * What became of it arrives as one [Event.Sent] with the same [id]. That usually takes seconds, but it can
     * take minutes when the other device has gone. It can also come before this returns, so make the [SendId]
     * yourself and note it first if you need to match them.
     *
     * Throws [SendException]. A message that was refused in this way was not sent and gets no event.
     */
    public suspend fun send(message: ByteArray, connection: Connection, id: SendId = SendId()): SendId =
        mutex.withLock {
            val link = link
            if (phase != Phase.Running || link == null || this.connection != connection) refuse(SendException.Reason.NOT_CONNECTED, "That device is no longer connected.")
            if (message.isEmpty()) refuse(SendException.Reason.EMPTY, "The message is empty.")
            if (message.size > configuration.maxMessageBytes) refuse(SendException.Reason.TOO_LONG, "The message is longer than ${configuration.maxMessageBytes} bytes.")
            if (sends.values.any { it.id === id }) refuse(SendException.Reason.DUPLICATE_ID, "That id is in use for another message.")
            val command = if (sends.size < MAX_WAITING) link.send(message, connection.id) else null
            sends[command ?: refuse(SendException.Reason.TOO_MANY_WAITING, "Too many messages are still being sent.")] = Send(id)
            id
        }

    private fun refuse(reason: SendException.Reason, message: String): Nothing = throw SendException(reason, message)

    /**
     * Asks to give up a message. This cannot call it back: what was played may have been heard, and then
     * its outcome is [Outcome.Unconfirmed] or even [Outcome.Delivered]. Its [Event.Sent] still comes. Does
     * nothing for a message that has ended.
     */
    public suspend fun cancel(id: SendId) {
        mutex.withLock { sends.values.firstOrNull { it.id === id }?.cancelRequested = true } // the next update asks
    }

    /**
     * Says goodbye, stops the sound and ends [events]. Returns when that is done. If the calling coroutine
     * is cancelled, the stopping goes on without it.
     *
     * While connected, it first tries to tell the other device, and to deliver a receipt this device still
     * owes. That needs a turn to speak and so can take a while: at most [goodbyeWithinSeconds] of sound, up to
     * 600, and then up to 10 seconds more for the last sound to play out. With 0 the goodbye is skipped, and the
     * other device notices only after about two and a half minutes of silence. Messages of your own that are not
     * finished are given up, and each still gets its [Event.Sent].
     */
    public suspend fun stop(goodbyeWithinSeconds: Int = 30) {
        withContext(NonCancellable) {
            mutex.withLock {
                when (phase) {
                    Phase.Idle -> finish(null)
                    Phase.Starting -> phase = Phase.Abandoned
                    Phase.Running -> phase = Phase.Closing((link?.state()?.tick ?: 0) + goodbyeWithinSeconds.coerceIn(0, 600) * 1_000L)
                    else -> {}
                }
            }
        }
        ended.await()
    }

    // ---------------- The work ----------------

    /** Serves the link about 100 times a second until the messenger has stopped. */
    private fun pump() {
        CoroutineScope(SupervisorJob() + Dispatchers.Default).launch {
            while (update()) delay(10)
        }
    }

    /** Does the work that is due. False once the messenger has stopped. */
    internal suspend fun update(): Boolean =
        mutex.withLock {
            val link = link ?: return phase != Phase.Stopped && phase != Phase.Idle
            try {
                serve(link)
            } catch (e: Exception) {
                finish(Failure.Link(e.message ?: "the link failed"))
            }
            phase != Phase.Stopped
        }

    private fun serve(link: MessengerLink) {
        val healthy = link.service()
        // First what happened and arrived, then what went wrong.
        while (true) {
            handle(link.nextEvent() ?: break, link)
            if (phase == Phase.Stopped) return
        }
        // Once stopping, everything is taken: what stays in the link is lost with it.
        takeMessages(link, all = phase != Phase.Running)
        for (send in sends.values) {
            if (send.cancelRequested && !send.cancelQueued && send.transfer != 0L) send.cancelQueued = link.cancel(send.transfer)
        }
        val state = link.state()
        val problem = sound.problem() ?: stalled(state)
        when {
            problem != null -> finish(Failure.SoundStopped(problem))
            state.failed || !healthy && state.stopped && phase == Phase.Running -> finish(Failure.Link("the link failed"))
            queue.unreadEvents > MAX_UNREAD_EVENTS -> finish(Failure.EventsNotRead)
            else -> goOnStopping(link, state)
        }
    }

    /** The sound clock moves only while audio runs. With real sound, five seconds without it is a failure. */
    private fun stalled(state: LinkState): String? {
        if (!sound.needsPump) return null
        val now = nanoTime()
        if (state.tick != lastClock) {
            lastClock = state.tick
            lastClockChange = now
        }
        return if (now - lastClockChange > 5_000_000_000) "the microphone and speaker went silent" else null
    }

    private fun goOnStopping(link: MessengerLink, state: LinkState) {
        val closing = phase as? Phase.Closing
        if (closing != null) {
            if (state.connectionOpen && state.tick < closing.until) {
                if (!disconnectQueued) disconnectQueued = link.disconnect()
                return
            }
            phase = Phase.Draining(state.tick + DRAIN_MILLISECONDS)
        }
        val draining = phase as? Phase.Draining ?: return
        if (!stopQueued) {
            stopQueued = link.stop() // carried out in the next update
        } else if (state.stopped || state.tick >= draining.until) {
            finish(null)
        }
    }

    /**
     * Closes the link and ends everything, once. What had arrived is still handed over: its sender may
     * have been told that it was delivered.
     */
    private fun finish(failure: Failure?) {
        if (phase == Phase.Stopped) return
        phase = Phase.Stopped
        val trouble = link?.let(::empty)
        link = null
        for (send in sends.values) {
            val unheard = if (failure == null) Outcome.Cancelled else Outcome.NotDelivered(Reason.ConnectionEnded)
            queue.add(Event.Sent(send.id, if (send.maybeHeard) Outcome.Unconfirmed else unheard))
        }
        sends.clear()
        endConnection()
        val reported = failure ?: trouble?.let { Failure.SoundStopped("it did not close well: ${it.message}") }
        if (reported != null) queue.add(Event.Failed(reported))
        queue.add(Event.Stopped)
        queue.finish()
        ended.complete(Unit)
    }

    /** The messenger ends whatever goes wrong here, so nothing is thrown. Returns why closing failed. */
    private fun empty(link: MessengerLink): Throwable? {
        var trouble: Throwable? = null
        try {
            takeMessages(link, all = true)
            // Brings the ones that waited for room in the link's store, and perhaps a last receipt.
            link.service()
            while (true) handle(link.nextEvent() ?: break, link)
            takeMessages(link, all = true)
        } catch (_: Exception) {
        } catch (e: Error) {
            trouble = e // still close the link
        }
        try {
            link.close()
        } catch (t: Throwable) {
            trouble = trouble ?: t
        }
        return trouble
    }

    private fun made(id: Long, peer: Long) = Connection(id, Peer(peer), owner)

    private fun endConnection() {
        connection?.let { queue.add(Event.Disconnected(it)) }
        connection = null
    }

    /**
     * Messages are read from the link's own store, so a lost event cannot lose one. While too many wait to
     * be read, the rest stay there, and the link tells the other device when it is full.
     */
    private fun takeMessages(link: MessengerLink, all: Boolean = false, through: Long = Long.MAX_VALUE) {
        while (all || queue.unreadMessages < MAX_UNREAD_MESSAGES) {
            val message = link.nextMessage(through) ?: return
            queue.add(Event.Received(message.bytes, made(message.connection, message.peer)))
        }
    }

    private fun handle(event: LinkEvent, link: MessengerLink) {
        val peer = Peer(event.peerWireId)
        when (event.kind) {
            LinkCodes.EVENT_PEER_FOUND -> if (peers.add(peer)) queue.add(Event.PeerFound(peer))
            LinkCodes.EVENT_PEER_LOST -> if (peers.remove(peer)) queue.add(Event.PeerLost(peer))
            LinkCodes.EVENT_CONNECTION -> handleConnection(event, made(event.connection, event.peerWireId), link)
            LinkCodes.EVENT_TRANSFER -> if (event.direction == LinkCodes.DIRECTION_OUTBOUND) handleSend(event)
            LinkCodes.EVENT_COMMAND_REJECTED -> {
                val send = sends.remove(event.command)
                if (send != null) queue.add(Event.Sent(send.id, Outcome.NotDelivered(LinkCodes.reason(event.reason))))
                if (event.command == LinkCodes.START_COMMAND) finish(Failure.Link("it refused to start"))
            }
            // What was lost could be a connection's end or a message's outcome, which never come again. Or the
            // news that a message is being played.
            LinkCodes.EVENT_EVENTS_LOST -> {
                sends.values.forEach { it.maybeHeard = true }
                finish(Failure.Link("it lost events"))
            }
        }
    }

    private fun handleConnection(event: LinkEvent, about: Connection, link: MessengerLink) {
        when (event.state) {
            LinkCodes.CONNECTION_ACTIVE -> {
                if (about == connection) return
                endConnection()
                connection = about
                if (peers.add(about.peer)) queue.add(Event.PeerFound(about.peer))
                queue.add(Event.Connected(about))
            }
            LinkCodes.CONNECTION_CLOSED, LinkCodes.CONNECTION_FAILED -> {
                takeMessages(link, through = about.id) // what it brought comes before its end
                if (connection?.id == about.id) endConnection()
            }
        }
    }

    private fun handleSend(event: LinkEvent) {
        if (event.state == LinkCodes.TRANSFER_TERMINAL) {
            sends.remove(event.command)?.let { queue.add(Event.Sent(it.id, LinkCodes.outcome(event.outcome, event.reason))) }
            return
        }
        val send = sends[event.command] ?: return
        send.transfer = event.transfer
        if (event.state != LinkCodes.TRANSFER_ACCEPTED) send.maybeHeard = true
    }

    public companion object {
        internal const val LARGEST_MESSAGE = 65_536

        /** The most messages on their way at once: what the Android binding's link holds. */
        internal const val MAX_WAITING = 4

        /** Received messages waiting to be read here before the rest stay in the link. */
        internal const val MAX_UNREAD_MESSAGES = 16
        internal const val MAX_UNREAD_EVENTS = 1_024
        private const val DRAIN_MILLISECONDS = 10_000L

        /**
         * Two messengers in one program that hear each other perfectly and silently, one a computer and one
         * a phone: for a first try and for tests on a device or an emulator. No microphone, speaker or
         * permission is used. Once both are started, time runs as fast as the processor allows, so stop both
         * when you are done. Success here says nothing about real rooms, and how long it takes says nothing about
         * real times.
         */
        public fun pair(maxMessageBytes: Int = 32_768): Pair<SoundMessenger, SoundMessenger> {
            val air = JoinedAir()
            val a = SoundMessenger(Configuration(Device.COMPUTER, maxMessageBytes), air.End(0))
            val b = SoundMessenger(Configuration(Device.PHONE, maxMessageBytes), air.End(1))
            air.connect(a, b)
            return a to b
        }
    }
}
