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
            /// The last interruption since the link's audio ran, or `ended(resume: true)` after
            /// a media reset. An attempt uses up the permission to resume.
            var interruption = StreamAudioInterruption.none
            /// Media services were lost and have not come back.
            var mediaLost = false
            /// The caller starts the link, so an interruption known by then does not stop it.
            var callerStarts = false
            var handler: @Sendable (SessionEvent) -> Void

            var mayAcquire: Bool {
                callerStarts || !mediaLost && [.none, .ended(resume: true)].contains(interruption)
            }

            /// What the link waits for, while it holds nothing.
            var waitsFor: StreamAudioInterruption {
                if hold == .held { return .none }
                return mediaLost && interruption != .ended(resume: false) ? .active : interruption
            }
        }

        private struct State {
            var links: [Int: Link] = [:]
            var lastID = 0
            /// What the held claims share.
            var settings: Settings?
            var route: SessionRouteSignature?
            /// The thread inside `operations`.
            var operating: UInt?

            func inUse(except id: Int) -> Bool {
                links.contains { $0.key != id && $0.value.hold == .held }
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
                    // A link already told to wait for its caller still does.
                    state.takeAway {
                        if $0.interruption != .ended(resume: false) { $0.interruption = .active }
                    }
                case .interruptionEnded(let resume):
                    state.concern {
                        if $0.interruption == .active { $0.interruption = .ended(resume: resume) }
                    }
                case .mediaServicesLost:
                    state.takeAway { $0.mediaLost = true }
                case .mediaServicesReset:
                    // An interruption still has to end, and with the hint to resume.
                    state.takeAway {
                        $0.mediaLost = false
                        if $0.interruption == .none { $0.interruption = .ended(resume: true) }
                    }
                case .routeChanged: break
                }
                return state.links.values.map(\.handler)
            }
            for handler in handlers { handler(event) }
        }

        func holds(_ id: Int) -> Bool { state.withLock { $0.links[id]?.hold == .held } }

        /// The interruption this link waits for or was resumed by; `none` while it holds a claim.
        func interruption(_ id: Int) -> StreamAudioInterruption {
            state.withLock { $0.links[id]?.waitsFor ?? .none }
        }

        /// The caller starts the link, whatever an interruption said about resuming. The link
        /// still hears of the end of one in progress, in case the start fails.
        func forgetInterruption(_ id: Int) {
            state.withLock {
                $0.links[id]?.callerStarts = true
                if case .ended = $0.links[id]?.interruption { $0.links[id]?.interruption = .none }
            }
        }

        /// The link's audio started. Returns false if the system took the session away meanwhile;
        /// otherwise no interruption is in progress, even if its end was never reported.
        func confirmRunning(_ id: Int) -> Bool {
            state.withLock {
                guard $0.links[id]?.hold == .held else { return false }
                $0.links[id]?.interruption = .none
                $0.links[id]?.mediaLost = false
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

        private func endOperation() {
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
                if state.links[id]?.mayAcquire == true {
                    state.links[id]?.hold = .acquiring
                    if state.links[id]?.interruption == .ended(resume: true) {
                        state.links[id]?.interruption = .none
                    }
                }
                return before
            }
            let held = before.links[id]?.hold == .held
            var active = held
            do throws(StreamAudioError) {
                if before.inUse(except: id) {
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
                        return Grant(state: granted, report: AudioSessionPolicy.report(granted, steps: steps))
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
                return Grant(state: granted, report: report)
            } catch {
                giveUp(id, active: active)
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
        /// interruption it waits for the end. Deactivates the session if this was its last use.
        private func giveUp(_ id: Int, active: Bool) {
            let last = state.withLock { state -> Bool in
                state.links[id]?.hold = .none
                state.links[id]?.callerStarts = false
                return !state.inUse(except: id)
            }
            if active, last { try? control.setActive(false) }
        }

        /// Gives the session back but stays interested in the interruption that prevented a start.
        func yield(_ id: Int) {
            if isNested { return giveUp(id, active: false) }
            beginOperation()
            defer { endOperation() }
            giveUp(id, active: holds(id))
        }

        /// Gives a claim up. The last one held deactivates the session, so other apps' audio may
        /// resume. Stop IO first.
        func release(_ id: Int) {
            // Whoever is inside `operations` holds the session or is giving it back, and
            // deactivates it when nobody else is left.
            let nested = isNested
            if !nested { beginOperation() }
            defer { if !nested { endOperation() } }
            let last = state.withLock { state -> Bool in
                guard let link = state.links[id] else { return false }
                state.links[id] = Link(handler: link.handler)
                return link.hold == .held && !state.inUse(except: id)
            }
            if last, !nested { try? control.setActive(false) }
        }
    }
#endif
