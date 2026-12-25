import AVFoundation
import Cyrinx
import CyrinxChatApp
import CyrinxChatKit
import CyrinxChatLive
import CyrinxChatLiveLink
import Foundation
import Observation

#if os(iOS)
    import UIKit
#endif

/// Owns one simulated `ChatTransportClient` pair (`SimulatedChatTransportClient
/// .makePair`) and the `ChatModel` wrapping client A, and continuously
/// advances the shared `VirtualClock` in step with real elapsed wall-clock
/// time so CONTRACT.md §3's scenario scripts (peer discovery, post-connect
/// link-budget/degraded/recovered/peer-loss timelines) play out at a
/// natural pace in the running app -- unlike `CyrinxChatApp`'s own tests
/// and `chat-model-trace-gen`, which jump the clock straight to fixed
/// checkpoints, a live, interactive app has no fixed checkpoints to jump
/// to; the user decides when to connect and send.
///
/// Every outgoing message the user actually composes is sent through
/// `ChatModel.send(_:)` with whatever text they typed. CONTRACT.md §3's
/// scripted send bodies ("hello", "will-fail", ...) are specific to the
/// deterministic test/trace-gen harness (`ChatModelScenarioDriver`), not a
/// constraint on this live session: `SimulatedChatTransportClient`'s
/// per-scenario send outcome (deliver normally / fail / duplicate-then-
/// dedup / slow) is keyed only by scenario, never by body text (Apps/Chat/
/// CyrinxChatKit/Sources/CyrinxChatKit/ChatScenario.swift's `sendOutcome`),
/// so the user can compose and send as many messages as they like and each
/// one follows that scenario's scripted outcome shape.
///
/// **Narrator send (this app's own addition, not part of CONTRACT.md).**
/// When attached to B (`ChatAppOnlyLaunchArgs.attachTo`), no CONTRACT.md §3
/// scenario script ever has A originate a message on its own -- `send()`
/// is always an external driver action, never something
/// `SimulatedChatTransportClient` does autonomously. So that this sample's
/// "receive" flow (attach to B, watch a message arrive without the user
/// doing anything) has something to show, this session plays the part of
/// that external driver for whichever side the user is NOT attached to:
/// once the ATTACHED side's own connection first reaches `.connected`, and
/// only if the active scenario has a scripted send at all
/// (`ChatModelScenarioDriver.facts(for:).hasSendStep`), it calls
/// `send(body:)` once on the OTHER (narrator) client after a short delay.
/// This never happens when attached to A (the default): A is always the
/// scripted sender already, driven by the user's own composer.
@MainActor
@Observable
final class ChatAppSession {
    let model: ChatModel
    let options: ChatLaunchArgOptions

    /// The newest live session until it has stopped: the app waits for that before it quits, also when its
    /// window is gone.
    private(set) static var live: ChatAppSession?

    /// `nonisolated(unsafe)`: see `ChatModel.transport`'s doc comment
    /// (`CyrinxChatApp` package) for the identical rationale --
    /// `VirtualClock`/`SimulatedChatTransportClient` are plain,
    /// non-`Sendable`, single-sequential-caller types by design, and this
    /// session (always driven on `@MainActor`, per this class's own
    /// isolation) is that single caller.
    private nonisolated(unsafe) let clock: VirtualClock
    private nonisolated(unsafe) let clientA: SimulatedChatTransportClient?
    private nonisolated(unsafe) let clientB: SimulatedChatTransportClient?
    /// The client this session's `model` is NOT attached to -- see the
    /// "Narrator send" section of this type's own doc comment.
    private nonisolated(unsafe) let narratorClient: SimulatedChatTransportClient?

    /// True when `-chat.simulated false`, or "Chat by sound" on the iPhone's start screen, selected the live
    /// acoustic link (Apps/Chat/LIVE.md). The simulated pair is then not created.
    let isLive: Bool

    /// What the person chose on the start screen (iOS); wins over the launch argument.
    static var choseSound: Bool?

    /// Whether the live link was asked for.
    static var liveRequested: Bool { !requestedOptions.simulated }

    private static var requestedOptions: ChatLaunchArgOptions {
        let asked = ChatLaunchArgParsing.parse()
        return .init(
            scenario: asked.scenario, seed: asked.seed, simulated: choseSound.map { !$0 } ?? asked.simulated)
    }

    private let liveClient: LiveChatTransportClient?
    private let liveBench: ChatLiveLaunchArgs.Bench?
    private var liveFailure: String?
    let speakers: SpeakerRouting

    /// The microphone was refused: only the system's settings can change that.
    private(set) var needsMicrophone = false

    /// The person left the app, which ended this live session.
    private(set) var wasLeft = false
    /// Only a new session can connect again.
    var isOver: Bool { model.hasFailed || wasLeft }

    private var tickTask: Task<Void, Never>?
    private var narratorSendTask: Task<Void, Never>?
    private var hasScheduledNarratorSend = false

    /// Real-time tick granularity for the virtual-clock-pacing loop: 50
    /// ticks/second (20 ms) is smooth enough for UI state changes
    /// (connection banner, link-budget badge, message status) to read as
    /// animated rather than jumpy, while cheap enough to run for an entire
    /// app session. Not derived from any CONTRACT.md-pinned value -- purely
    /// a UI-smoothness heuristic for this sample, safe to retune.
    private static let tickInterval = Duration.milliseconds(20)

    /// Real-time delay, after the attached side's connection first reaches
    /// `.connected`, before the narrator client sends -- approximates
    /// CONTRACT.md §3's own `sendAtMs (300) - connectAtMs (100) -
    /// connectHandshakeDelayMs (50) = 150` gap between `connected` and the
    /// scripted send in every one of its four send-having scenario tables.
    /// Not itself CONTRACT.md-pinned (the narrator mechanism is this app's
    /// own addition, not a scenario script), but the delay is chosen to
    /// echo the shape of the real pinned timelines rather than being
    /// arbitrary.
    private static let narratorSendDelay = Duration.milliseconds(150)

    /// Live mode only: asks for (or reads) microphone permission before any audio opens, then
    /// builds the session. A denial gives a session that shows why and opens nothing.
    static func makeLive() async -> ChatAppSession {
        isOpening = true
        leftWhileOpening = false
        defer { isOpening = false }
        let granted: Bool
        #if os(macOS)
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: granted = true
            case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .audio)
            default: granted = false
            }
        #else
            // The permission that the audio session itself goes by.
            granted = await AVAudioApplication.requestRecordPermission()
        #endif
        var port: Result<CLinkPort, DeviceLiveLink.Failure>?
        if granted {
            // Not on the main actor: opening the devices takes a moment.
            let speakers = ChatLiveLaunchArgs.speakers()
            port = await Task.detached { () -> Result<CLinkPort, DeviceLiveLink.Failure> in
                do throws(DeviceLiveLink.Failure) {
                    return .success(try DeviceLiveLink.makePort(.init(speakers: speakers)))
                } catch { return .failure(error) }
            }.value
        }
        let session = ChatAppSession(livePort: port)
        live = session
        #if os(iOS)
            if leftWhileOpening { session.leave() }
        #endif
        return session
    }

    private static var isOpening = false
    private static var leftWhileOpening = false

    #if os(iOS)
        /// The person left the app, perhaps while its sound was still being opened.
        static func personLeft() {
            if isOpening { leftWhileOpening = true } else { live?.leave() }
        }
    #endif

    /// True while a bench run (launch arguments) drives this session; the route stays fixed then.
    var isBench: Bool {
        isLive && liveBench != nil
    }

    init(
        options: ChatLaunchArgOptions? = nil,
        attachToB: Bool = ChatAppOnlyLaunchArgs.parseAttachToB(),
        livePort: Result<CLinkPort, DeviceLiveLink.Failure>? = nil
    ) {
        let options = options ?? Self.requestedOptions
        self.options = options
        let clock = VirtualClock()
        self.clock = clock
        speakers = ChatLiveLaunchArgs.speakers()
        liveBench = ChatLiveLaunchArgs.bench()
        if !options.simulated {
            isLive = true
            clientA = nil
            clientB = nil
            narratorClient = nil
            switch livePort {
            case nil:
                liveClient = nil
                needsMicrophone = true
                liveFailure = "Microphone access denied."
                model = ChatModel(transport: UnavailableTransport(reason: Self.microphoneDenied))
            case .success(let port):
                let client = LiveChatTransportClient(port: port)
                liveClient = client
                model = ChatModel(transport: client)
            case .failure(let error):
                liveClient = nil
                liveFailure = "Audio unavailable. \(error)"
                model = ChatModel(transport: UnavailableTransport(reason: Self.audioUnavailable))
            }
            return
        }
        isLive = false
        liveClient = nil
        let pair = SimulatedChatTransportClient.makePair(
            scenario: options.scenario, seed: options.seed, clock: clock
        )
        self.clientA = pair.a
        self.clientB = pair.b
        // See `ChatAppOnlyLaunchArgs.attachTo`'s doc comment: attaching to
        // B (rather than the default A) is this sample's own affordance
        // for exercising the "receive an incoming message" flow, since no
        // CONTRACT.md §3 scenario script ever has A receive one.
        self.model = ChatModel(transport: attachToB ? pair.b : pair.a)
        self.narratorClient = attachToB ? pair.a : pair.b
    }

    #if os(macOS)
        private static let microphoneDenied = "Microphone access denied."
        private static let audioUnavailable = "Audio unavailable."
    #else
        private static let microphoneDenied =
            "The app can't hear the other device. Allow Cyrinx Chat to use the microphone in Settings."
        private static let audioUnavailable =
            "The iPhone's own microphone and speaker are in use elsewhere. Disconnect headphones and end any call."
    #endif

    /// Starts model event consumption, starts both simulated clients, and
    /// begins the real-time clock-pacing loop. Idempotent -- a second call
    /// is a no-op. Call once, e.g. from the root view's `.task`.
    func start() {
        guard tickTask == nil else { return }
        model.start()
        let referenceInstant = Date()

        if isLive {
            startLive()
            return
        }
        tickTask = Task { [weak self] in
            guard let self, let clientA = self.clientA, let clientB = self.clientB else { return }
            do {
                try await clientA.start()
                try await clientB.start()
            } catch {
                // `start()` only throws for an already-terminal client
                // (CONTRACT.md §2), which a freshly constructed pair never
                // is.
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                guard !Task.isCancelled else { break }
                let elapsedMs = Int64(Date().timeIntervalSince(referenceInstant) * 1_000)
                self.clock.advance(toMs: max(elapsedMs, self.clock.nowMs))
                self.scheduleNarratorSendIfNewlyConnected()
            }
        }
    }

    /// See this type's own "Narrator send" doc comment. Checked once per
    /// tick; only ever schedules the narrator's send the FIRST time
    /// `model.connection` is observed `.connected` (`hasScheduledNarratorSend`
    /// latches so a later disconnect/reconnect never re-fires it).
    private func scheduleNarratorSendIfNewlyConnected() {
        guard !hasScheduledNarratorSend, case .connected = model.connection else { return }
        hasScheduledNarratorSend = true
        let facts = ChatModelScenarioDriver.facts(for: options.scenario)
        guard facts.hasSendStep else { return }
        narratorSendTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: Self.narratorSendDelay)
            guard !Task.isCancelled else { return }
            _ = try? await self.narratorClient?.send(body: facts.sendBody)
        }
    }

    /// Cancels the pacing loop and tears down the model/transport.
    /// Idempotent.
    func stop() async {
        tickTask?.cancel()
        tickTask = nil
        narratorSendTask?.cancel()
        narratorSendTask = nil
        #if os(iOS)
            if isLive { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
        await model.teardown()
        if Self.live === self { Self.live = nil }
    }

    #if os(iOS)
        /// Lets the phone lock again once the session is over.
        func letScreenLock() {
            if isOver { UIApplication.shared.isIdleTimerDisabled = false }
        }

        /// The person left the app: tells the other device, and lets go of the microphone and speaker. What was
        /// said stays on the screen. iOS allows some seconds for this; whether the sound still plays then has
        /// not been tried on a phone.
        func leave() {
            guard isLive, !isBench, !isOver, let liveClient else { return }
            wasLeft = true
            goodbyeTask = UIApplication.shared.beginBackgroundTask(withName: "Say goodbye") { [weak self] in
                self?.goodbyeEnded()
            }
            Task {
                await liveClient.stop()
                goodbyeEnded()
            }
        }

        private func goodbyeEnded() {
            UIApplication.shared.endBackgroundTask(goodbyeTask)
            goodbyeTask = .invalid
        }

        @ObservationIgnored private var goodbyeTask = UIBackgroundTaskIdentifier.invalid
    #endif

    /// Writes a failed bench result (never over an existing file) and exits unsuccessfully.
    private static func failBench(_ bench: ChatLiveLaunchArgs.Bench, reason: String) -> Never {
        if let path = bench.options.resultPath {
            let result: [String: Any] = ["end": Self.benchLabel, "pass": false, "error": reason, "messages": []]
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path), options: [.withoutOverwriting])
            }
        }
        FileHandle.standardError.write(Data("chat bench: \(reason)\n".utf8))
        exit(1)
    }

    #if os(macOS)
        private static let benchLabel = "mac-app"
    #else
        private static let benchLabel = "iphone-app"
    #endif

    /// Live mode: starts the link, then, with the bench launch arguments, sends what they ask for
    /// once connected, writes the result file and quits (`LiveChatBenchDriver`).
    private func startLive() {
        guard !wasLeft else { return }
        #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = true  // a locked phone neither hears nor plays
        #endif
        tickTask = Task { [weak self] in
            guard let self else { return }
            let bench = self.liveBench
            if let bench, bench.resultRefused { Self.failBench(bench, reason: "resultNameRefused") }
            guard let client = self.liveClient else {
                // A bench run whose audio never opened still ends, with a failed result.
                if let bench { Self.failBench(bench, reason: self.liveFailure ?? "audioUnavailable") }
                return
            }
            do { try await client.start() } catch {
                if let bench { Self.failBench(bench, reason: "linkStartFailed") }
                return
            }
            guard let bench else { return }
            let driver = LiveChatBenchDriver(
                model: self.model, client: client, options: bench.options, label: Self.benchLabel)
            let passed = await driver.run()
            // Cancelled (the session was replaced): neither publish nor quit.
            guard !Task.isCancelled else { return }
            exit(passed ? 0 : 1)
        }
    }
}
