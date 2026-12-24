#if canImport(os)
    import Foundation
    import os

    /// The one user of the process's audio session. Links hold claims on it; the session is
    /// active while a claim is held.
    ///
    /// Each link has its own claim, so what an interruption means to one link does not depend on
    /// what happened to another, or on the order in which notifications are handled.
    ///
    /// `operations` is held across every session call that changes something, so a link that
    /// stops cannot deactivate a session another has just activated. `state` is held only for a
    /// few reads and writes, never across a session call or a handler: a notification posted from
    /// inside `setActive` needs only `state`.
    final class AudioSessionOwner: Sendable {
        /// What a claim asks of the session. Links share it only with equal settings.
        struct Settings: Equatable, Sendable {
            var preferences: AudioSessionPreferences
            var sampleRate: Double
            var stereo: Bool
        }

        private enum Claim: Equatable {
            case unclaimed
            /// Session calls are in progress for this link.
            case acquiring
            case held
            /// The system took the session away; the state of that interruption.
            case lost(StreamAudioInterruption)
        }

        private struct Link {
            var claim = Claim.unclaimed
            var handler: @Sendable (SessionEvent) -> Void
        }

        private struct State {
            var links: [Int: Link] = [:]
            var lastID = 0
            /// What the held claims share.
            var settings: Settings?
            var route: SessionRouteSignature?
            /// An interruption began, and neither its end nor audio running since was seen.
            var interrupted = false
            var mediaServicesLost = false

            func inUse(except id: Int) -> Bool {
                links.contains { $0.key != id && $0.value.claim == .held }
            }
            var unavailable: Bool { interrupted || mediaServicesLost }

            /// The system deactivated the session. A link already told to wait for its caller
            /// still does.
            mutating func takeAway() {
                for id in links.keys
                where ![.unclaimed, .lost(.ended(resume: false))].contains(links[id]?.claim) {
                    links[id]?.claim = .lost(.active)
                }
            }

            mutating func end(resume: Bool) {
                for id in links.keys where links[id]?.claim == .lost(.active) {
                    links[id]?.claim = .lost(.ended(resume: resume))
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
                    state.interrupted = true
                    state.takeAway()
                case .interruptionEnded(let resume):
                    state.interrupted = false
                    // Lost media services come back with a reset, not with this.
                    if !state.mediaServicesLost { state.end(resume: resume) }
                case .mediaServicesLost:
                    state.mediaServicesLost = true
                    state.takeAway()
                case .mediaServicesReset:
                    state.mediaServicesLost = false
                    state.takeAway()
                    state.end(resume: true)
                case .routeChanged: break
                }
                return state.links.values.map(\.handler)
            }
            for handler in handlers { handler(event) }
        }

        func holds(_ id: Int) -> Bool { state.withLock { $0.links[id]?.claim == .held } }

        /// The interruption that took this link's claim; `none` once it holds a claim again.
        func interruption(_ id: Int) -> StreamAudioInterruption {
            state.withLock {
                guard case .lost(let interruption) = $0.links[id]?.claim else { return .none }
                return interruption
            }
        }

        /// The caller starts the link, whatever an interruption said about resuming.
        func forgetInterruption(_ id: Int) {
            state.withLock { if case .lost = $0.links[id]?.claim { $0.links[id]?.claim = .unclaimed } }
        }

        /// The link's audio runs, so no interruption is in progress even if its end was never
        /// reported.
        func confirmRunning(_ id: Int) {
            state.withLock { if $0.links[id]?.claim == .held { $0.interrupted = false } }
        }

        /// Claims the session. The first claim configures and activates it. Another link joins it
        /// as it is, or is refused: neither its settings nor its failure may disturb a running
        /// link. Only a link that has run on a shared session (`repairs`) configures it again
        /// after its route changed. A link that lost its claim gets a new one only if the
        /// interruption ended with the hint to resume.
        func acquire(_ id: Int, _ wanted: Settings, repairs: Bool) throws(StreamAudioError) -> Grant {
            operations.lock()
            defer { operations.unlock() }
            let before = state.withLock { state -> State in
                let before = state
                if ![.lost(.active), .lost(.ended(resume: false))].contains(state.links[id]?.claim) {
                    state.links[id]?.claim = .acquiring
                }
                return before
            }
            var active = before.links[id]?.claim == .held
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
                    if !(repairs && changed) {
                        try AudioSessionPolicy.verify(granted)
                        try hold(id)
                        let steps = ["joined the session another link configured"]
                        return Grant(state: granted, report: AudioSessionPolicy.report(granted, steps: steps))
                    }
                }
                try checkNotInterrupted(id)
                let (granted, report) = try AudioSessionPolicy.configure(
                    control, preferences: wanted.preferences, sampleRate: wanted.sampleRate,
                    stereo: wanted.stereo, activated: { active = true })
                try hold(id, configured: (wanted, SessionRouteSignature(granted)))
                return Grant(state: granted, report: report)
            } catch {
                giveUp(id, active: active)
                throw error
            }
        }

        private static let interrupted = StreamAudioError.audioSession(
            call: "configure the session", message: "interrupted")

        private func checkNotInterrupted(_ id: Int) throws(StreamAudioError) {
            if state.withLock({ $0.links[id]?.claim }) != .acquiring { throw Self.interrupted }
        }

        /// Turns `acquiring` into `held`, unless the system took the session away meanwhile.
        private func hold(_ id: Int, configured: (Settings, SessionRouteSignature)? = nil)
            throws(StreamAudioError)
        {
            let valid = state.withLock { state -> Bool in
                guard state.links[id]?.claim == .acquiring else { return false }
                state.links[id]?.claim = .held
                if let configured { (state.settings, state.route) = configured }
                return true
            }
            if !valid { throw Self.interrupted }
        }

        /// Ends a claim that did not lead to running audio. During an interruption the link then
        /// waits for its end. Deactivates the session if this was its last use.
        private func giveUp(_ id: Int, active: Bool) {
            let last = state.withLock { state -> Bool in
                if [.acquiring, .held].contains(state.links[id]?.claim) {
                    let next: Claim = state.unavailable ? .lost(.active) : .unclaimed
                    state.links[id]?.claim = next
                }
                return !state.inUse(except: id)
            }
            if active, last { try? control.setActive(false) }
        }

        /// Gives the session back but stays interested in the interruption that prevented a start.
        func yield(_ id: Int) {
            operations.lock()
            defer { operations.unlock() }
            giveUp(id, active: holds(id))
        }

        /// Gives a claim up. The last one held deactivates the session, so other apps' audio may
        /// resume. Stop IO first.
        func release(_ id: Int) {
            operations.lock()
            defer { operations.unlock() }
            let last = state.withLock { state -> Bool in
                let held = state.links[id]?.claim == .held
                state.links[id]?.claim = .unclaimed
                return held && !state.inUse(except: id)
            }
            if last { try? control.setActive(false) }
        }
    }
#endif
