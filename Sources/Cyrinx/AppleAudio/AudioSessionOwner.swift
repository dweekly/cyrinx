#if canImport(os)
    import Foundation
    import os

    /// The one user of the process's audio session. Links hold claims on it; the session is
    /// active while a claim is held.
    ///
    /// Each link has its own claim, so what an interruption means to one link does not depend on
    /// what happened to another, or on the order in which notifications are handled. Whether the
    /// link holds the session and what an interruption said about resuming are kept apart: the
    /// second outlives a failed attempt, a retry and a media reset, until audio runs again or the
    /// link gives its claim up.
    ///
    /// iOS gives these events no identity. One delivered twice, the second time after the link
    /// has started again, counts as a new one and costs another restart or wait.
    ///
    /// `operations` is held across every session call that changes something, so a link that
    /// stops cannot deactivate a session another has just activated. `state` is held only for a
    /// few reads and writes, never across a session call or a handler: a notification posted from
    /// inside `setActive` needs only `state`. An app that reacts to one by starting or stopping a
    /// link on the same thread does not wait for `operations`: the start is refused, and a stop
    /// leaves deactivation to the call in progress.
    final class AudioSessionOwner: Sendable {
        /// What a claim asks of the session. Links share it only with equal settings.
        struct Settings: Equatable, Sendable {
            var preferences: AudioSessionPreferences
            var sampleRate: Double
            var stereo: Bool
        }

        private enum Hold {
            case none
            /// Session calls are in progress for this link.
            case acquiring
            case held
        }

        private struct Link {
            var hold = Hold.none
            /// From its first attempt until its release: events concern the link even between
            /// two attempts, while it holds nothing.
            var engaged = false
            /// An interruption began since the link's audio ran, and has not ended.
            var interrupted = false
            /// An interruption ended with the hint to resume, or media services were reset. The
            /// next attempt uses this up.
            var mayResume = false
            /// An interruption ended without that hint: only the caller starts the link again.
            var needsCaller = false
            /// The caller starts the link, so an interruption known by then does not stop it.
            var callerStarts = false
            var handler: @Sendable (SessionEvent) -> Void
        }

        private struct State {
            var links: [Int: Link] = [:]
            var lastID = 0
            /// What the held claims share.
            var settings: Settings?
            var route: SessionRouteSignature?
            /// Media services were lost and have not come back: nothing can start.
            var mediaLost = false
            /// The thread inside `operations`.
            var operating: UInt?
            /// A claim ended during this operation. If none is left the session is deactivated.
            var claimEnded = false

            func inUse(except id: Int?) -> Bool {
                links.contains { $0.key != id && $0.value.hold == .held }
            }

            /// What a link waits for, while it holds nothing.
            func interruption(_ id: Int) -> StreamAudioInterruption {
                guard let link = links[id], link.engaged, link.hold != .held else { return .none }
                if link.needsCaller { return .ended(resume: false) }
                if link.interrupted || mediaLost { return .active }
                return link.mayResume ? .ended(resume: true) : .none
            }

            func mayAcquire(_ id: Int) -> Bool {
                guard let link = links[id], !mediaLost else { return false }
                return link.callerStarts || !link.interrupted && !link.needsCaller
            }

            /// Changes every engaged link.
            mutating func concern(_ change: (inout Link) -> Void) {
                for id in links.keys where links[id]!.engaged { change(&links[id]!) }
            }

            /// The system deactivated the session.
            mutating func takeAway(_ change: (inout Link) -> Void) {
                concern {
                    $0.hold = .none
                    $0.callerStarts = false
                    change(&$0)
                }
            }
        }

        /// What a link got: the session as read when its claim was made.
        struct Grant {
            var state: SessionState
            var report: AudioSessionReport
            /// The link held a claim already.
            var renewed: Bool
        }

        let control: any AudioSessionControl
        private let operations = NSLock()
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(control: any AudioSessionControl) { self.control = control }

        /// Adds a link: `handler` gets every session event, on the thread that delivers it.
        /// Returns the name its claim goes by.
        func register(_ handler: @escaping @Sendable (SessionEvent) -> Void) -> Int {
            state.withLock {
                $0.lastID += 1
                $0.links[$0.lastID] = Link(handler: handler)
                return $0.lastID
            }
        }

        /// A handler already running on another thread may still finish.
        func unregister(_ id: Int) { state.withLock { $0.links[id] = nil } }

        /// Takes a session event. The claims it voids are void before any link hears of it.
        func deliver(_ event: SessionEvent) {
            let handlers = state.withLock { state -> [@Sendable (SessionEvent) -> Void] in
                switch event {
                case .interruptionBegan:
                    state.takeAway {
                        $0.interrupted = true
                        $0.mayResume = false
                    }
                case .interruptionEnded(let resume):
                    state.concern {
                        guard $0.interrupted else { return }
                        $0.interrupted = false
                        if resume { $0.mayResume = true } else { $0.needsCaller = true }
                    }
                case .mediaServicesLost:
                    state.mediaLost = true
                    state.takeAway { _ in }
                case .mediaServicesReset:
                    // An interruption still has to end, and with the hint to resume.
                    state.mediaLost = false
                    state.takeAway { $0.mayResume = true }
                case .routeChanged: break
                }
                return state.links.values.map(\.handler)
            }
            for handler in handlers { handler(event) }
        }

        func holds(_ id: Int) -> Bool { state.withLock { $0.links[id]?.hold == .held } }

        /// The interruption this link waits for or was resumed by; `none` while it holds a claim.
        func interruption(_ id: Int) -> StreamAudioInterruption {
            state.withLock { $0.interruption(id) }
        }

        /// The caller starts the link, whatever an interruption said about resuming. The link
        /// still hears of the end of one in progress, in case the start fails.
        func forgetInterruption(_ id: Int) {
            state.withLock {
                $0.links[id]?.callerStarts = true
                $0.links[id]?.needsCaller = false
                $0.links[id]?.mayResume = false
            }
        }

        /// The link's audio started. Returns false if the system took the session away meanwhile;
        /// otherwise no interruption is in progress, even if its end was never reported.
        func confirmRunning(_ id: Int) -> Bool {
            state.withLock {
                guard $0.links[id]?.hold == .held else { return false }
                $0.links[id]?.interrupted = false
                $0.links[id]?.mayResume = false
                $0.links[id]?.needsCaller = false
                $0.links[id]?.callerStarts = false
                return true
            }
        }

        /// Whether this thread is already inside `operations`: the app called from a notification
        /// that a session call posted.
        private var isNested: Bool { state.withLock { $0.operating == Self.thread } }
        private static var thread: UInt { UInt(bitPattern: pthread_self()) }

        private func beginOperation() {
            operations.lock()
            state.withLock { $0.operating = Self.thread }
        }

        /// Deactivates the session if its last claim ended meanwhile, so other apps' audio may
        /// resume.
        private func endOperation() {
            let unused = state.withLock { state -> Bool in
                defer { state.claimEnded = false }
                return state.claimEnded && !state.inUse(except: nil)
            }
            if unused { try? control.setActive(false) }
            state.withLock { $0.operating = nil }
            operations.unlock()
        }

        /// Claims the session. The first claim configures and activates it. Another link joins it
        /// as it is, or is refused: neither its settings nor its failure may disturb a running
        /// link. Only a link that runs on a shared session (`repairs`) configures it again after
        /// its route changed. After an interruption a link gets a new claim only if that ended
        /// with the hint to resume, or if the caller starts it.
        func acquire(_ id: Int, _ wanted: Settings, repairs: Bool) throws(StreamAudioError) -> Grant {
            if isNested {
                throw .audioSession(
                    call: "configure the session", message: "called from inside another session call")
            }
            beginOperation()
            defer { endOperation() }
            let before = state.withLock { state -> State in
                let before = state
                state.links[id]?.engaged = true
                if state.mayAcquire(id) {
                    state.links[id]?.hold = .acquiring
                    state.links[id]?.mayResume = false
                }
                return before
            }
            let held = before.links[id]?.hold == .held
            let shared = before.inUse(except: id)
            var active = held
            do throws(StreamAudioError) {
                if shared {
                    guard before.settings == wanted else {
                        throw .audioSession(
                            call: "share the session", message: "another link is using it with other settings"
                        )
                    }
                    let granted = control.state()
                    // Another link may have repaired the route already.
                    let changed = SessionRouteSignature(granted) != state.withLock { $0.route }
                    if !(repairs && held && changed) {
                        try AudioSessionPolicy.verify(granted)
                        try hold(id)
                        let steps = ["joined the session another link configured"]
                        return Grant(
                            state: granted, report: AudioSessionPolicy.report(granted, steps: steps),
                            renewed: held)
                    }
                }
                try checkNotInterrupted(id)
                let (granted, report) = try AudioSessionPolicy.configure(
                    control, preferences: wanted.preferences, sampleRate: wanted.sampleRate,
                    stereo: wanted.stereo,
                    beforeActivation: { () throws(StreamAudioError) in try checkNotInterrupted(id) },
                    activated: { active = true })
                try hold(id, configured: (wanted, SessionRouteSignature(granted)))
                tellOthers(id, route: SessionRouteSignature(granted))
                return Grant(state: granted, report: report, renewed: held)
            } catch {
                giveUp(id, active: active)
                // A repair that failed half way may have changed the route all the same.
                if shared, held { tellOthers(id, route: SessionRouteSignature(control.state())) }
                throw error
            }
        }

        private static let interrupted = StreamAudioError.audioSession(
            call: "configure the session", message: "interrupted")

        private func checkNotInterrupted(_ id: Int) throws(StreamAudioError) {
            if state.withLock({ $0.links[id]?.hold }) != .acquiring { throw Self.interrupted }
        }

        /// Turns `acquiring` into `held`, unless the system took the session away meanwhile.
        private func hold(_ id: Int, configured: (Settings, SessionRouteSignature)? = nil)
            throws(StreamAudioError)
        {
            let valid = state.withLock { state -> Bool in
                guard state.links[id]?.hold == .acquiring else { return false }
                state.links[id]?.hold = .held
                if let configured { (state.settings, state.route) = configured }
                return true
            }
            if !valid { throw Self.interrupted }
        }

        /// One link configured a shared session again. The others that run on it follow if it now
        /// has another route than theirs; iOS need not announce that.
        private func tellOthers(_ id: Int, route: SessionRouteSignature) {
            let others = state.withLock { state in
                state.links.filter { $0.key != id && $0.value.hold == .held }.map(\.value.handler)
            }
            for handler in others {
                handler(.routeChanged(reason: "another link configured the session", current: route))
            }
        }

        /// Ends a claim that did not lead to running audio. The link stays engaged, so during an
        /// interruption it waits for the end. `active`: the link may have activated the session.
        private func giveUp(_ id: Int, active: Bool) {
            state.withLock {
                $0.links[id]?.hold = .none
                $0.links[id]?.callerStarts = false
                if active { $0.claimEnded = true }
            }
        }

        /// Gives the session back but stays interested in the interruption that prevented a start.
        func yield(_ id: Int) {
            let nested = isNested
            if !nested { beginOperation() }
            defer { if !nested { endOperation() } }
            giveUp(id, active: holds(id))
        }

        /// Gives a claim up, and forgets what the link waited for. Stop IO first.
        func release(_ id: Int) {
            let nested = isNested
            if !nested { beginOperation() }
            defer { if !nested { endOperation() } }
            state.withLock { state in
                guard let link = state.links[id] else { return }
                state.links[id] = Link(handler: link.handler)
                if link.hold == .held { state.claimEnded = true }
            }
        }
    }
#endif
