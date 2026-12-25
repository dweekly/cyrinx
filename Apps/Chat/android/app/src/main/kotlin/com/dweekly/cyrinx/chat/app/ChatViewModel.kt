package com.dweekly.cyrinx.chat.app

import android.os.SystemClock
import androidx.lifecycle.ViewModel
import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatContact
import com.dweekly.cyrinx.chat.ChatContent
import com.dweekly.cyrinx.chat.ChatEnvelopeError
import com.dweekly.cyrinx.chat.ChatEvent
import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatMessageDisplayStatus
import com.dweekly.cyrinx.chat.ChatPicture
import com.dweekly.cyrinx.chat.ChatReasonStrings
import com.dweekly.cyrinx.chat.ChatTransportClient
import com.dweekly.cyrinx.chat.ChatTransportError
import com.dweekly.cyrinx.chat.SimulatedChatPair
import com.dweekly.cyrinx.chat.VirtualTimeSource
import com.dweekly.cyrinx.chat.app.live.LiveChatBench
import com.dweekly.cyrinx.chat.app.live.LiveChatTransportClient
import com.dweekly.cyrinx.chat.toHexString
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.withLock
import java.util.concurrent.atomic.AtomicLong

/**
 * Lifecycle-aware `StateFlow<ChatUiState>` boundary over an injected
 * [ChatTransportClient] (design brief: "ChatViewModel with StateFlow<ChatUiState>
 * ... lifecycle aware collection"). Owns the [SimulatedChatPair] (this stage's
 * only transport -- the live adapter arrives in C3-31 behind the same
 * [ChatTransportClient] contract), the single event-consumption loop that drives
 * [ChatProjection.reduce], and the two user-action entry points
 * ([sendMessage]/[connectToPeer]) the pinned projection calls out as mutating
 * state OUTSIDE the plain event stream (outgoing-message insertion at `send()`
 * acceptance; transient action errors).
 *
 * **Why this class owns a private [CoroutineScope] instead of using
 * `androidx.lifecycle.viewModelScope`:** `viewModelScope` resolves
 * `Dispatchers.Main.immediate` lazily, which requires either a real Android
 * `Looper` (instrumentation/Robolectric) or an explicit `Dispatchers.setMain(...)`
 * install before first use in a plain JVM unit test -- and even then, unifying
 * that installed Main dispatcher with a `kotlinx-coroutines-test` `TestScope`'s
 * OWN virtual-time scheduler (needed so `SimulatedChatPair`'s internal
 * `delay()`-based scenario timeline and this class's own collection loop drain
 * under the SAME `advanceUntilIdle()`) adds a second, easy-to-get-wrong
 * synchronization requirement on top of the virtual-clock plumbing
 * [SimulatedChatPair] already needs. Accepting [scope] as a constructor
 * parameter (defaulting to a real, ViewModel-owned scope in production) sidesteps
 * both problems: JVM tests pass a `TestScope` directly, with zero Main-dispatcher
 * ceremony, and production callers ([ChatViewModelFactory]) get a working default
 * for free. [onCleared] cancels [scope] directly rather than calling
 * `transportClient.stop()` first for a graceful teardown (CONTRACT.md section 2's
 * documented terminal-lifecycle sequence) -- DECISION (not pinned by the brief):
 * acceptable for this in-memory sample (no persisted state or pending I/O a
 * graceful `stop()` would protect), and cancelling the scope still tears down
 * every one of [SimulatedChatPair]'s own background jobs (they are children of
 * this same scope).
 */
class ChatViewModel(
    config: ChatLaunchConfig,
    timeSource: VirtualTimeSource = VirtualTimeSource { SystemClock.elapsedRealtime() },
    scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default),
    /** Non-null only for tests and the eventual C3-31 diagnostics-sheet export
     * (see ../../CONTRACT.md section 5's reserved `diagnosticsButton` ID and
     * DiagnosticsSheet.kt's placeholder). */
    private val modelTraceRecorder: ChatModelTraceRecorder? = null,
    /**
     * Test-only DI seam: when non-null, THIS client is used instead of
     * constructing a [SimulatedChatPair] from [config], and [config.simulated]
     * is ignored. Exists so JVM tests can drive [ChatViewModel]'s real
     * [applyEvent] collection loop with hand-built [ChatEvent]s -- in
     * particular [ChatEvent.MessageGap], which chatkit's own
     * [com.dweekly.cyrinx.chat.SimulatedChatTransportClient
     * .testOnlyInjectionSeam] cannot reach from this module: that property is
     * `internal` to `:chatkit`, and `:app` depends only on `:chatkit`'s public
     * API (`implementation(project(":chatkit"))`, no `-Xfriend-paths`),
     * matching this lane's read-only-`:chatkit` boundary. See
     * `FakeChatTransportClient` (app's own test module) and
     * ChatViewModelTest's messageGap-consumption tests. `null` (every
     * production call site, via [ChatViewModelFactory]) reproduces the
     * existing [SimulatedChatPair]-backed behavior exactly.
     */
    private val transportClientOverride: ChatTransportClient? = null,
    /** Paired with [transportClientOverride]: this client's own idHex to use
     * as [localPeerIdHex] when the override is active, since a fake transport
     * client has no PRNG-derived identity a real [SimulatedChatPair] would
     * supply. Ignored when [transportClientOverride] is null. */
    private val overrideLocalPeerIdHex: String? = null,
    /**
     * Live mode (`chat.simulated false`): builds the live transport once the microphone permission
     * is granted ([startLive]). Null without a trusted launch: live mode then only shows
     * [LIVE_TRANSPORT_NOT_YET_AVAILABLE_REASON]. Apps/Chat/LIVE.md.
     */
    private val liveTransportFactory: (suspend (CoroutineScope) -> LiveChatTransportClient)? = null,
    /** Bench automation for live mode, from intent extras; see [LiveChatBench]. */
    private val liveBench: LiveChatBench? = null,
    private val liveResultWriter: (name: String, json: String) -> Boolean = { _, _ -> false },
    private val liveLog: (String) -> Unit = {},
    /** Prepares a picture from the app's files directory for the bench. */
    private val liveBenchPicture: (name: String) -> ChatPicture? = { null },
    /** Whether the system's own decoder can show a received picture. */
    canDecodePicture: (ChatPicture) -> Boolean = ChatPictureImages::canDecode,
) : ViewModel() {
    private val ownedScope: CoroutineScope = scope
    private val timeSourceRef: VirtualTimeSource = timeSource

    private val _uiState = MutableStateFlow(ChatUiState())
    /**
     * This client's own outgoing-message `sequence` counter, mirrored locally
     * because [ChatTransportClient.send] returns only `messageIdHex`
     * (CONTRACT.md section 1.8), never the assigned `sequence` -- so
     * [sendMessage] cannot read it off the send() result the way it reads
     * `idHex`. DECISION (not pinned by any brief available to this lane):
     * starts at `1` and increments by exactly `1` per ACCEPTED `send()` (the
     * increment below only runs after `client.send(body)` has already
     * returned successfully), mirroring CONTRACT.md section 2's own pinned
     * "Outgoing sequence assignment" rule for the transport's real counter
     * exactly -- both start at 1 and increment once per accepted send(), and
     * this sample has no reconnection-scope reset (CONTRACT.md section 2:
     * "there is no reconnection-scope reset in this sample") and only ever
     * calls `send()` through this one client (see this class's own doc
     * comment: "the design brief's product scope is a single local device's
     * view of one conversation"), so nothing else can advance the transport's
     * real counter out from under this mirror. [AtomicLong] because
     * [sendMessage] launches a new coroutine per call on [ownedScope], which
     * MAY run on a multi-threaded dispatcher (matches
     * SimulatedChatTransportClient's own "[scope] ... MAY be backed by a
     * genuinely multi-threaded dispatcher" note) -- though in practice
     * chatkit's own per-client `commandInFlight` guard already serializes
     * concurrent `send()` attempts to at most one accepted call at a time, so
     * this is defense in depth, not the only thing preventing a race. */
    private val nextOutgoingSequence = AtomicLong(1L)
    private val pictures =
        ChatPictures(
            ownedScope, _uiState, { transportClient }, canDecodePicture, timeSourceRef::nowMs,
            onAccepted = { nextOutgoingSequence.getAndIncrement() },
        )
    val uiState: StateFlow<ChatUiState> = _uiState.asStateFlow()

    /** `null` when [ChatLaunchConfig.simulated] is `false` -- the live SDK
     * adapter is not available until C3-31 (CONTRACT.md section 5:
     * "`chat.simulated`, Bool, default true ... false selects the live SDK
     * adapter -- not available until C3-31"). Rather than crashing or ignoring
     * the flag, this ViewModel still starts up with an explanatory
     * disconnected banner (see `NOT_YET_AVAILABLE_REASON` below). DECISION
     * (not pinned by the brief). */
    @Volatile private var transportClient: ChatTransportClient?

    /** This client's own idHex -- [com.dweekly.cyrinx.chat.ChatMessage
     * .senderPeerIdHex] for messages THIS client sends. See
     * [withOutgoingQueuedIfAbsent]'s doc comment for why the ViewModel, not
     * the reducer, must supply this (only the transport-client OWNER knows its
     * own identity; [ChatTransportClient]'s interface deliberately does not
     * expose an `id` property, to stay adapter-agnostic for C3-31). */
    @Volatile private var localPeerIdHex: String?

    init {
        if (transportClientOverride != null) {
            // Test-only seam -- see that parameter's doc comment. Skips
            // SimulatedChatPair entirely; the fake's own `start()` (a no-op)
            // still needs calling for interface parity with the production
            // path, but nothing depends on it actually doing anything.
            transportClient = transportClientOverride
            localPeerIdHex = overrideLocalPeerIdHex
            ownedScope.launch { pictures.command.withLock { transportClientOverride.start() } }
            ownedScope.launch { transportClientOverride.events.collect(::applyEvent) }
        } else if (config.simulated) {
            val pair = SimulatedChatPair.create(config.scenario, config.seed, ownedScope, timeSourceRef)
            transportClient = pair.clientA
            localPeerIdHex = pair.clientA.id.toHexString()
            // Both clients of a simulated pair must start for discovery to arm
            // (CONTRACT.md section 2's "start() semantics (pinned)": "Discovery
            // is armed only once BOTH clients of a pair have started"). Client
            // B represents "the other simulated device" and is never otherwise
            // exposed outside this class -- the design brief's product scope is
            // a single local device's view of one conversation.
            ownedScope.launch { pictures.command.withLock { pair.clientA.start() } }
            ownedScope.launch { pair.clientB.start() }
            ownedScope.launch { pair.clientA.events.collect(::applyEvent) }
        } else if (liveTransportFactory != null) {
            // Waits for startLive() (microphone permission) or liveUnavailable().
            transportClient = null
            localPeerIdHex = null
            _uiState.value = ChatUiState(liveTransport = true, gettingReady = true)
        } else {
            transportClient = null
            localPeerIdHex = null
            // Bypasses ChatProjection.reduce (there is no ChatEvent driving
            // this -- it is a static, app-level condition evaluated once at
            // startup), so `banner` is set directly here rather than via
            // ChatBanner.mapReason: for this specific reason string, that
            // function's own "unknown reason -> raw string verbatim" fallback
            // would produce exactly this same value anyway (see
            // LIVE_TRANSPORT_NOT_YET_AVAILABLE_REASON's doc comment).
            _uiState.value =
                ChatUiState(
                    connection = ChatConnectionState.Disconnected(LIVE_TRANSPORT_NOT_YET_AVAILABLE_REASON),
                    banner = LIVE_TRANSPORT_NOT_YET_AVAILABLE_REASON,
                )
        }
    }

    /** Applies one consumed [ChatEvent] via [ChatProjection.reduce] and records
     * the resulting projection to [modelTraceRecorder] (if attached). Uses
     * [MutableStateFlow.update]'s compare-and-swap loop (not a plain `.value =`
     * assignment) so this is safe to run concurrently with [sendMessage]'s/
     * [connectToPeer]'s own state updates -- see those functions' doc
     * comments for the ordering this makes irrelevant to correctness. Recording
     * happens exactly once, using the state from whichever lambda invocation
     * `update` actually committed (its LAST invocation, by construction of
     * `MutableStateFlow.update`'s retry loop), never once per retry. */
    private fun applyEvent(event: ChatEvent) {
        val onlyPictures = pictures.handle(event)
        val peer = pictures.peer
        val isAnother = peer != null && lastPeer != null && peer != lastPeer
        if (peer != null) lastPeer = peer
        var committed: ChatUiState? = null
        _uiState.update { current ->
            val reduced = ChatProjection.reduce(current, event)
            // A picture's own messages get no row, and their statuses are not strays.
            val next =
                if (onlyPictures) {
                    reduced.copy(messages = current.messages, droppedStatusUpdates = current.droppedStatusUpdates)
                } else {
                    reduced
                }
            val withPeer = next.withPeer(peer, isAnother)
            committed = withPeer
            withPeer
        }
        modelTraceRecorder?.record(requireNotNull(committed), event.eventSeq)
        // The live link elects its peer itself (no Connect tap): record it for peer-loss guidance.
        if (event is ChatEvent.ConnectionChanged && event.state == ChatConnectionState.Connected) {
            liveClient?.diagnostics()?.connectionPeerIdHex?.let { peer ->
                _uiState.update { it.copy(connectedPeerIdHex = peer) }
            }
        }
    }

    /** The last connected device. Only [applyEvent] uses it. */
    private var lastPeer: String? = null

    private fun ChatUiState.withPeer(peer: String?, isAnother: Boolean): ChatUiState {
        val now = copy(currentPeerIdHex = peer, chatPeerIdHex = chatPeerIdHex ?: peer)
        if (!isAnother || (messages.isEmpty() && pictureRows.isEmpty())) return now
        val caption = ChatMessageGapNotice(ChatBanner.OTHER_DEVICE_CAPTION, messages.size)
        return now.copy(messageGapNotices = messageGapNotices + caption)
    }

    /** The person wants to write to [peerIdHex], the device that they were asked about. */
    fun writeTo(peerIdHex: String) = _uiState.update { it.copy(chatPeerIdHex = peerIdHex) }

    /** Whom a text or card is for: never a device that the person was not told of. */
    private val recipient: String? get() = pictures.peer?.let { _uiState.value.chatPeerIdHex ?: it }

    /**
     * Design brief: "Send failures thrown synchronously from send() (...)
     * surface as a transient composer error string, not a message row." On
     * success, inserts the outgoing message row directly (design brief:
     * "Outgoing appended at send() acceptance") via
     * [withOutgoingQueuedIfAbsent] -- idempotent, so this is correct
     * regardless of whether [applyEvent] has already processed the
     * corresponding `messageStatusChanged(queued)` transport event by the time
     * this runs (in practice it has not: [ChatTransportClient.send]'s `Queued`
     * self-emission happens synchronously, with no suspension point, before
     * `send()` returns control to this coroutine, so this call reaches
     * [MutableStateFlow.update] before [applyEvent]'s own collector coroutine
     * gets a chance to be redispatched -- but this function does not rely on
     * that ordering for correctness, only for avoiding one harmless spurious
     * [ChatUiState.droppedStatusUpdates] tick in the improbable case it is
     * ever violated).
     */
    fun sendMessage(body: String) {
        if (body.isEmpty()) return
        val recipient = recipient
        ownedScope.launch { send(ChatContent.Text(body), recipient) }
    }

    /** Sends the person's own contact card; same rules as [sendMessage]. */
    fun sendContact(contact: ChatContact) {
        val recipient = recipient
        ownedScope.launch { send(ChatContent.Contact(contact), recipient) }
    }

    /** The device a picture chosen now is for. Ask before the person starts to choose, which can take long
     * enough for another device to connect. */
    val pictureRecipient: String? get() = pictures.peer

    /** Makes a picture ready off the main thread, then queues it for [recipient]. [prepare] gives null when the original
     * cannot be opened, or not made small enough. */
    fun sendPicture(recipient: String, prepare: () -> ChatPicture?) {
        ownedScope.launch(Dispatchers.IO) {
            val picture = prepare()
            if (picture != null) {
                sendPicture(picture, recipient)
            } else {
                _uiState.update { it.copy(transientError = "This picture can't be sent.") }
            }
        }
    }

    /** Queues a picture; its row in [ChatUiState.pictureRows] shows how it goes. */
    internal fun sendPicture(picture: ChatPicture, recipient: String) {
        val queued = pictures.send(picture, recipient)
        _uiState.update { it.copy(transientError = if (queued) null else "Too many unfinished pictures. Stop one first.") }
    }

    fun cancelPicture(rowId: String) = pictures.cancel(rowId)

    fun resumePicture(rowId: String) = pictures.resume(rowId)

    fun sendPictureToCurrentPeer(rowId: String) = pictures.sendToCurrentPeer(rowId)

    /** The composer's send; returns the accepted message id, or null when refused. */
    internal suspend fun send(body: String): String? = if (body.isEmpty()) null else send(ChatContent.Text(body))

    /** Sends [content] to [recipient], the device on the screen when the person sent it, even if another
     * connects before this message's turn comes. */
    internal suspend fun send(content: ChatContent, recipient: String? = pictures.peer): String? {
        val client = transportClient ?: return null
        // Held until the row exists, so that sequences and rows keep the order of the messages, and a
        // picture's part sees that the person is waiting.
        pictures.command.withLock {
            val gapsBefore = pictures.eventGaps
            try {
                val idHex = if (recipient != null) client.send(content, onlyTo = recipient) else client.send(content)
                // Only advances after client.send() has already returned
                // successfully -- see [nextOutgoingSequence]'s doc comment for
                // why this mirrors, rather than reads, the transport's own
                // "per accepted send()" counter.
                val mirrored = nextOutgoingSequence.getAndIncrement()
                // Live: the adapter's record is the wire truth (its sequence restarts per connection).
                val record = liveClient?.diagnostics()?.outbound?.firstOrNull { it.messageIdHex == idHex }
                val sequence = record?.sequence ?: mirrored
                val sentAtMs = timeSourceRef.nowMs()
                val senderIdHex = localPeerIdHex ?: liveClient?.diagnostics()?.localWireIdHex
                _uiState.update { current ->
                    val withMessage =
                        if (senderIdHex != null) {
                            current.withOutgoingQueuedIfAbsent(idHex, sequence, content, senderIdHex, sentAtMs)
                        } else {
                            current
                        }
                    withMessage.copy(transientError = null)
                }
                pictures.messageAppeared(idHex, gapsBefore)
                // A status that arrived before the row existed was dropped by the reducer: take the
                // adapter's current one.
                liveClient?.diagnostics()?.outbound?.firstOrNull { it.messageIdHex == idHex }?.let { latest ->
                    val status =
                        when (latest.status) {
                            "transmitting" -> ChatMessageDisplayStatus.Transmitting
                            "delivered" -> ChatMessageDisplayStatus.Delivered
                            "failed" -> ChatMessageDisplayStatus.Failed(latest.failureReason ?: "failed")
                            else -> null
                        }
                    if (status != null) {
                        _uiState.update { s ->
                            // Only forward from queued: never undo a terminal update already applied.
                            s.copy(
                                messages =
                                    s.messages.map { m ->
                                        if (m.id.toHexString() == idHex && m.status == ChatMessageDisplayStatus.Queued) {
                                            m.withStatus(status)
                                        } else {
                                            m
                                        }
                                    },
                            )
                        }
                    }
                }
                return idHex
            } catch (e: ChatTransportError) {
                _uiState.update { it.copy(transientError = e.message ?: "Send failed") }
                return null
            } catch (_: ChatEnvelopeError) {
                // The simulated transport reports an over-long or malformed message this way.
                _uiState.update { it.copy(transientError = "This message can't be sent. Try a shorter one.") }
                return null
            }
        }
    }

    /** Design brief's `connectButton` flow. [ChatUiState.connectedPeerIdHex] is
     * set only on acceptance (mirrors [sendMessage]'s pattern), so a rejected
     * `connect()` (unknown peer, concurrent command, terminal client) never
     * records a bogus "connected peer" for [ChatProjection]'s peerLost-recovery
     * rule to key off of. */
    fun connectToPeer(peerIdHex: String) {
        val client = transportClient ?: return
        ownedScope.launch {
            try {
                pictures.command.withLock { client.connect(peerIdHex) }
                _uiState.update { it.copy(connectedPeerIdHex = peerIdHex, transientError = null) }
            } catch (e: ChatTransportError) {
                _uiState.update { it.copy(transientError = e.message ?: "Connect failed") }
            }
        }
    }

    fun disconnect() {
        val client = transportClient ?: return
        ownedScope.launch { pictures.command.withLock { client.disconnect() } }
    }

    /** Clears [ChatUiState.transientError] once the UI has shown it (e.g. after
     * a snackbar dismiss/timeout). */
    fun dismissTransientError() {
        _uiState.update { it.copy(transientError = null) }
    }

    /** This session is by sound: decided once, when it was created, and kept through rotations. */
    val isLive: Boolean get() = liveTransportFactory != null

    @Volatile private var liveClient: LiveChatTransportClient? = null
    private var liveStarted = false
    private var liveEnded = false
    @Volatile private var liveStart: kotlinx.coroutines.Job? = null

    /**
     * Live mode, after the microphone permission was granted: opens the audio and the link and
     * starts the transport. Idempotent (rotation calls it again).
     */
    fun startLive() {
        val factory = liveTransportFactory ?: return
        synchronized(this) {
            if (liveStarted || liveEnded) return
            liveStarted = true
        }
        liveStart = ownedScope.launch(Dispatchers.IO) {
            val client =
                try {
                    factory(ownedScope)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    liveUnavailable(AUDIO_UNAVAILABLE_REASON)
                    return@launch
                }
            // Opening the audio can take a moment; if the app left the foreground or the view
            // model was cleared meanwhile, release it at once rather than leave it running.
            synchronized(this@ChatViewModel) {
                if (liveEnded || !isActive) {
                    teardownScope.launch { client.stop() }
                    return@launch
                }
                liveClient = client
            }
            transportClient = client
            launch { client.events.collect(::applyEvent) }
            try {
                pictures.command.withLock { client.start() }
            } catch (e: ChatTransportError) {
                liveUnavailable(AUDIO_UNAVAILABLE_REASON)
                return@launch
            }
            _uiState.update { it.copy(gettingReady = false) }
            liveBench?.run(uiState, client, benchSender, { pictures.command.withLock { client.disconnect() } }, liveResultWriter, liveLog)
        }
    }

    private val benchSender =
        object : LiveChatBench.Sender {
            override suspend fun text(body: String) = send(body)

            override suspend fun card(contact: ChatContact) = send(ChatContent.Contact(contact))

            override suspend fun picture(file: String): String? {
                val recipient = pictures.peer ?: return null
                val picture = liveBenchPicture(file) ?: return null
                sendPicture(picture, recipient)
                return uiState.value.pictureRows
                    .firstOrNull { it.direction == ChatMessage.Direction.OUTGOING && it.id.endsWith(picture.id.hex) }?.id
            }
        }

    /** Live mode could not start (permission denied, no audio): shown as a disconnected reason. */
    fun liveUnavailable(reason: String) {
        _uiState.update {
            it.copy(connection = ChatConnectionState.Disconnected(reason), banner = ChatBanner.mapReason(reason))
        }
        liveLog("chat live unavailable: $reason")
        // A requested bench run ends here too, with a failed result.
        liveBench?.fail(reason, liveResultWriter, liveLog)
    }

    /** The app left the foreground (not a rotation): a live session ends, releasing the microphone
     * and speaker. The simulated transport is unaffected. */
    fun onBackgrounded() {
        // A short stop (screen flicker, a dialog) is tolerated; a stop that lasts ends the session.
        synchronized(this) {
            backgroundJob?.cancel()
            val graceMs = if (returnExpected) SYSTEM_SCREEN_GRACE_MS else BACKGROUND_GRACE_MS
            returnExpected = false
            backgroundJob =
                teardownScope.launch {
                    kotlinx.coroutines.delay(graceMs)
                    val client = synchronized(this@ChatViewModel) { liveEnded = true; liveClient }
                    if (client == null) {
                        liveStart?.cancel() // or it would still open the microphone
                        // Still opening the audio, or it never opened: nothing else will say it ended.
                        _uiState.update {
                            if (it.liveEnded) return@update it
                            it.copy(connection = ChatConnectionState.Disconnected(ChatReasonStrings.STOPPED))
                        }
                        return@launch
                    }
                    liveLog("chat live ended: in the background for ${graceMs / 1000} s")
                    // Decided: coming back to the foreground no longer stops it.
                    withContext(NonCancellable) { pictures.command.withLock { client.disconnect() } }
                }
        }
    }

    /** A system screen, such as the new-contact screen, is opening from this app and the person will
     * come back: the next stop gets [SYSTEM_SCREEN_GRACE_MS]. */
    fun onOpeningSystemScreen() {
        synchronized(this) { returnExpected = true }
    }

    /** Back in the foreground before the grace ran out: the session continues. */
    fun onForegrounded() {
        synchronized(this) {
            returnExpected = false
            backgroundJob?.cancel()
            backgroundJob = null
        }
    }

    private var backgroundJob: kotlinx.coroutines.Job? = null
    private var returnExpected = false

    override fun onCleared() {
        // The live link must stop with its audio still running, then release it; that outlives
        // this view model's own scope.
        synchronized(this) { liveEnded = true; liveClient }?.let { client ->
            teardownScope.launch { pictures.command.withLock { client.stop() } }
        }
        ownedScope.cancel()
    }

    private val teardownScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    companion object {
        const val BACKGROUND_GRACE_MS: Long = 10_000

        /** Under the live link's 150 s connection timeout: Android may give a stopped app silence
         * instead of the microphone, so the connection would not outlast that anyway. */
        const val SYSTEM_SCREEN_GRACE_MS: Long = 120_000
        const val MICROPHONE_DENIED_REASON: String = "microphoneDenied"
        const val AUDIO_UNAVAILABLE_REASON: String = "audioUnavailable"

        /** DECISION (not pinned by the brief): CONTRACT.md section 1.2's
         * `reason` vocabulary is free-text, and this condition ("live mode
         * requested, but C3-31 has not landed yet") is entirely this app's own
         * -- not one of the six simulated scenarios -- so it is written as a
         * direct human-readable sentence rather than a short code, relying on
         * [ChatBanner.mapReason]'s "unknown reason -> raw string verbatim"
         * fallback to surface it as-is. */
        const val LIVE_TRANSPORT_NOT_YET_AVAILABLE_REASON: String =
            "Live transport is not enabled on this device."
    }
}
