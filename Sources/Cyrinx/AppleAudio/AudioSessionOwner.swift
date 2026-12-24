#if canImport(os)
    import Foundation
    import os

    /// The one user of the process's audio session. Links hold claims on it; the session is
    /// active while a claim is valid.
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

        private struct State {
            var claims: Set<Int> = []
            var settings: Settings?
            /// Advances each time the system takes the session away, which voids every claim.
            var epoch = 0
            var interruption = StreamAudioInterruption.none
            var handlers: [Int: @Sendable (SessionEvent) -> Void] = [:]
            var lastID = 0
        }

        /// What a link got: the session as read when its claim was made.
        struct Grant {
            var state: SessionState
            var report: AudioSessionReport
            /// The owner's epoch when it began.
            var epoch: Int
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
                $0.handlers[$0.lastID] = handler
                return $0.lastID
            }
        }

        /// A handler already running on another thread may still finish.
        func unregister(_ id: Int) { state.withLock { $0.handlers[id] = nil } }

        /// Takes a session event. When it means the system deactivated the session, every claim is
        /// void before any link hears of it.
        func deliver(_ event: SessionEvent) {
            let handlers = state.withLock { state -> [@Sendable (SessionEvent) -> Void] in
                switch event {
                case .interruptionBegan, .mediaServicesLost, .mediaServicesReset:
                    state.epoch += 1
                    state.claims = []
                    state.interruption = event == .mediaServicesReset ? .ended(resume: true) : .active
                case .interruptionEnded(let resume): state.interruption = .ended(resume: resume)
                case .routeChanged: break
                }
                return Array(state.handlers.values)
            }
            for handler in handlers { handler(event) }
        }

        func holds(_ id: Int) -> Bool { state.withLock { $0.claims.contains(id) } }
        var epoch: Int { state.withLock { $0.epoch } }
        /// The last interruption, for a link that lost its claim to it.
        var interruption: StreamAudioInterruption { state.withLock { $0.interruption } }

        /// Claims the session. The first claim configures and activates it. Another link joins it
        /// as it is, or is refused: neither its settings nor its failure may disturb a running
        /// link. `reconfigure` is for a link that holds a claim and whose route changed.
        func acquire(_ id: Int, _ wanted: Settings, reconfigure: Bool) throws(StreamAudioError)
            -> Grant
        {
            operations.lock()
            defer { operations.unlock() }
            let before = state.withLock { $0 }
            let held = before.claims.contains(id)
            let shared = !before.claims.subtracting([id]).isEmpty
            if shared, before.settings != wanted {
                throw .audioSession(
                    call: "share the session", message: "another link is using it with other settings")
            }
            if shared, !(held && reconfigure) {
                let granted = control.state()
                try AudioSessionPolicy.verify(granted)
                try claim(id, wanted, since: before.epoch)
                let steps = ["joined the session another link configured"]
                return Grant(
                    state: granted, report: AudioSessionPolicy.report(granted, steps: steps),
                    epoch: before.epoch)
            }
            var active = held
            do throws(StreamAudioError) {
                let (granted, report) = try AudioSessionPolicy.configure(
                    control, preferences: wanted.preferences, sampleRate: wanted.sampleRate,
                    stereo: wanted.stereo, activated: { active = true })
                try claim(id, wanted, since: before.epoch)
                return Grant(state: granted, report: report, epoch: before.epoch)
            } catch {
                let unused = state.withLock { state -> Bool in
                    state.claims.remove(id)
                    return state.claims.isEmpty
                }
                if active, unused { try? control.setActive(false) }
                throw error
            }
        }

        /// Records the claim, unless the system took the session away meanwhile.
        private func claim(_ id: Int, _ settings: Settings, since epoch: Int) throws(StreamAudioError) {
            let valid = state.withLock { state -> Bool in
                guard state.epoch == epoch else { return false }
                state.claims.insert(id)
                state.settings = settings
                return true
            }
            guard valid else {
                throw .audioSession(call: "configure the session", message: "interrupted meanwhile")
            }
        }

        /// Gives a claim up. The last valid one deactivates the session, so other apps' audio may
        /// resume. Stop IO first.
        func release(_ id: Int) {
            operations.lock()
            defer { operations.unlock() }
            let last = state.withLock { $0.claims.remove(id) != nil && $0.claims.isEmpty }
            if last { try? control.setActive(false) }
        }
    }
#endif
