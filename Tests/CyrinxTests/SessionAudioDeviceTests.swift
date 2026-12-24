#if os(macOS) || os(iOS)
    import CCyrinxAudioBridge
    import Foundation
    import Testing

    @testable import Cyrinx

    /// An audio unit that only remembers whether it runs.
    final class FakeAudioUnit: SessionAudioUnit, @unchecked Sendable {
        var starts = 0
        var running = false
        var fails = false
        /// Runs as the unit starts.
        var onStart: () -> Void = {}

        func start(bridge: OpaquePointer, state: SessionState, input: Bool, output: Bool)
            throws(StreamAudioError)
        {
            starts += 1
            if fails { throw .coreAudio(call: "fake unit", status: -50) }
            running = true
            onStart()
        }
        func stop() { running = false }
    }

    /// One audio session as a process has it, with any number of links on it. The links run a
    /// service pass only when a test asks, so every order of events here is the written one.
    final class SessionRig: Sendable {
        let session = FakeAudioSession()
        let owner: AudioSessionOwner

        init() { owner = AudioSessionOwner(control: session) }

        func device(_ unit: FakeAudioUnit = FakeAudioUnit(), capture: CaptureLayout = .automatic)
            -> SessionAudioDevice
        {
            SessionAudioDevice(owner: owner, unit: unit, preferences: .init(), capture: capture)
        }

        func link(_ unit: FakeAudioUnit, capture: CaptureLayout = .automatic) throws -> StreamAudioLink {
            let (_, profile) = try AudioFixture.shortReceiveProfile()
            return StreamAudioLink(
                configuration: .init(receiveProfileID: 8, capture: capture),
                device: device(unit, capture: capture), receiveProfile: profile, servicesItself: false)
        }

        /// The system interrupts audio: it deactivates the session and says so.
        func interrupt() {
            session.isActive = false
            owner.deliver(.interruptionBegan)
        }
        func endInterruption(resume: Bool) { owner.deliver(.interruptionEnded(shouldResume: resume)) }

        /// The system moves the input to another data source, as when another component asks.
        func moveMicrophone(to source: Int) {
            session.current.inputs[0].selectedDataSourceID = source
            owner.deliver(
                .routeChanged(
                    reason: "routeConfigurationChange", current: SessionRouteSignature(session.state())))
        }
    }

    /// Several links on one audio session: no link's failure, stop or probe disturbs another.
    @Suite struct SessionSharingTests {
        @Test func refusedLinkLeavesTheRunningOneAlone() async throws {
            let rig = SessionRig()
            let (first, second) = (FakeAudioUnit(), FakeAudioUnit())
            let running = try rig.link(first)
            try await running.start()
            let calls = rig.session.calls
            // Stereo needs other settings than the running link's.
            rig.session.failing = ["input=Built-In Microphone"]
            let refused = try rig.link(second, capture: .stereo)
            await #expect(throws: StreamAudioError.self) { try await refused.start() }
            #expect(rig.session.isActive && first.running && !second.running)
            #expect(rig.session.calls == calls, "a refused link does not touch the session")
            await refused.close()
            #expect(rig.session.isActive)
            await running.close()
            #expect(!rig.session.isActive)
        }

        @Test func linksWithTheSameSettingsShareTheSession() async throws {
            let rig = SessionRig()
            let (first, second) = (FakeAudioUnit(), FakeAudioUnit())
            let (a, b) = (try rig.link(first), try rig.link(second))
            try await a.start()
            let calls = rig.session.calls
            try await b.start()
            #expect(first.running && second.running)
            #expect(rig.session.calls == calls, "joining makes no session call")
            await a.close()
            #expect(rig.session.isActive && second.running)
            await b.close()
            #expect(!rig.session.isActive)
        }

        /// A running link's route has gone bad and its restart is pending. A second link is
        /// refused; repairing the route is the running link's business.
        @Test func joiningDoesNotRepairTheRoute() async throws {
            let rig = SessionRig()
            let running = try rig.link(FakeAudioUnit())
            try await running.start()
            let calls = rig.session.calls
            rig.session.current.outputs = [FakeAudioSession.headphonePort]
            let joining = try rig.link(FakeAudioUnit())
            await #expect(throws: StreamAudioError.self) { try await joining.start() }
            #expect(rig.session.calls == calls)
            #expect(rig.session.isActive)
            await joining.close()
            await running.close()
        }

        /// One link stops while another starts: the stop's deactivation never lands after the
        /// start's activation.
        @Test func stopAndStartDoNotOverlap() async throws {
            let rig = SessionRig()
            let (first, second) = (FakeAudioUnit(), FakeAudioUnit())
            let (a, b) = (try rig.link(first), try rig.link(second))
            try await a.start()
            let started = DispatchSemaphore(value: 0)
            let other = OtherStart()
            rig.session.onCall = { call in
                guard call == "active=false", other.task == nil else { return }
                other.task = Task.detached {
                    try await b.start()
                    started.signal()
                }
                // Time for the start to go through if nothing holds it back.
                _ = started.wait(timeout: .now() + 0.3)
            }
            await a.close()
            _ = try await other.task?.value
            #expect(second.running)
            #expect(rig.session.isActive)
            await b.close()
            #expect(!rig.session.isActive)
        }

        final class OtherStart: @unchecked Sendable {
            var task: Task<Void, any Error>?
        }

        /// An interrupted link does not keep the session active for others' sake or its own.
        @Test func interruptedLinkHoldsNothing() async throws {
            let rig = SessionRig()
            let (interrupted, other) = (try rig.link(FakeAudioUnit()), try rig.link(FakeAudioUnit()))
            try await interrupted.start()
            rig.interrupt()
            await interrupted.service()
            #expect(await interrupted.report().state == .interrupted)
            try await other.start()
            #expect(rig.session.isActive)
            await other.close()
            #expect(!rig.session.isActive)
            await interrupted.close()
        }
    }

    /// Which session events post to the bridge: only changes to the running route do, so the
    /// adapter's own reconfiguration cannot loop.
    @Suite struct AudioSessionWatchTests {
        static func signature(_ change: (inout SessionState) -> Void = { _ in }) throws
            -> SessionRouteSignature
        {
            let session = FakeAudioSession()
            _ = try AudioSessionPolicy.configure(
                session, preferences: .init(), sampleRate: 48_000, stereo: false)
            var state = session.state()
            change(&state)
            return SessionRouteSignature(state)
        }

        @Test func eventsBecomeNotices() throws {
            let (watch, pump) = (AudioSessionWatch(), try StreamAudioTimingTests.pump())
            func notices(_ event: SessionEvent) -> UInt32 {
                watch.handle(event)
                return pump.takeNotices()
            }
            func route(_ change: (inout SessionState) -> Void) throws -> UInt32 {
                notices(.routeChanged(reason: "test", current: try Self.signature(change)))
            }
            let headset = { (state: inout SessionState) in state.outputs = [FakeAudioSession.headphonePort] }
            #expect(try route(headset) == 0 && notices(.interruptionBegan) == 0, "nothing is attached")
            watch.attach(bridge: pump.bridge, route: try Self.signature())
            #expect(try route { _ in } == 0 && !watch.takeRouteChanged(), "the route is as it was")
            #expect(try route { $0.sampleRate = 44_100 } == CYRINX_AUDIO_BRIDGE_NOTICE_RATE)
            #expect(watch.takeRouteChanged() && !watch.takeRouteChanged())
            #expect(try route(headset) == CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            // Another component taking the session out of measurement mode is a change.
            #expect(try route { $0.isMeasurementMode = false } == CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            #expect(
                try route { $0.inputs[0].selectedDataSourceID = 2 } == CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            watch.stopped()
            #expect(try route(headset) == 0, "IO is stopped")
            for event in [SessionEvent.interruptionBegan, .interruptionEnded(shouldResume: false)] {
                #expect(notices(event) == CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION)
            }
            #expect(notices(.mediaServicesLost) == CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION)
            #expect(
                notices(.mediaServicesReset)
                    == CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION | CYRINX_AUDIO_BRIDGE_NOTICE_DEVICE_DEAD)
            watch.detach()
            #expect(notices(.interruptionBegan) == 0)
        }
    }

    /// Interruptions of one link, in every order the notifications and the caller can come in.
    @Suite struct SessionInterruptionTests {
        /// A link that was running and has seen an interruption begin.
        static func interrupted(_ rig: SessionRig, _ unit: FakeAudioUnit) async throws -> StreamAudioLink {
            let link = try rig.link(unit)
            try await link.start()
            rig.interrupt()
            await link.service()
            #expect(await link.report().state == .interrupted)
            #expect(unit.starts == 1 && !unit.running)
            return link
        }

        static func expectRunning(
            _ link: StreamAudioLink, _ unit: FakeAudioUnit, starts: Int, _ comment: Comment? = nil,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            // Two passes: neither may find anything left to undo.
            await link.service()
            await link.service()
            #expect(
                await link.report().state == .running && unit.running, comment, sourceLocation: sourceLocation
            )
            #expect(unit.starts == starts, comment, sourceLocation: sourceLocation)
        }

        @Test(arguments: [true, false]) func callerStartsBeforeTheEndIsHandled(resume: Bool) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            rig.endInterruption(resume: resume)
            try await link.start()
            await Self.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        @Test(arguments: [true, false]) func endArrivesAfterTheCallerStarted(resume: Bool) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            try await link.start()
            rig.endInterruption(resume: resume)
            await Self.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        @Test(arguments: [true, false]) func endArrivesDuringTheStart(resume: Bool) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            unit.onStart = { rig.endInterruption(resume: resume) }
            try await link.start()
            await Self.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        /// The system does not promise to report an end.
        @Test func startWorksWhenNoEndIsEverReported() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            try await link.start()
            await Self.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        /// The caller starts a link that still believes it runs, before the notice is handled.
        @Test func startSeesAnInterruptionNobodyHandledYet() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            rig.interrupt()
            try await link.start()
            #expect(rig.session.isActive)
            await Self.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        /// During a phone call `start()` says why it cannot, and the end still resumes the link.
        @Test func startDuringTheInterruptionThrowsAndTheEndResumes() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            rig.session.failing = ["active=true"]
            await #expect(throws: StreamAudioError.self) { try await link.start() }
            #expect(await link.report().state == .interrupted)
            rig.session.failing = []
            rig.endInterruption(resume: true)
            await Self.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        /// A caller's restart that fails after activation gives the session back, and the link can
        /// still be resumed.
        @Test func failedRestartGivesTheSessionBack() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            unit.fails = true
            await #expect(throws: StreamAudioError.self) { try await link.start() }
            #expect(!rig.session.isActive)
            #expect(await link.report().state == .interrupted)
            unit.fails = false
            rig.endInterruption(resume: true)
            await Self.expectRunning(link, unit, starts: 3)
            await link.close()
        }

        /// An interruption that begins while the link restarts for another reason leaves it
        /// interrupted, not failed, so the end resumes it, whether or not the end came already.
        @Test(arguments: [true, false]) func interruptionDuringARestart(endsAtOnce: Bool) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            rig.session.failing = ["active=true"]
            rig.session.onCall = { call in
                guard call == "active=true" else { return }
                rig.session.onCall = { _ in }
                rig.interrupt()
                if endsAtOnce { rig.endInterruption(resume: true) }
            }
            rig.moveMicrophone(to: 2)
            await link.service()
            #expect(await link.report().state == .interrupted)
            rig.session.failing = []
            if !endsAtOnce { rig.endInterruption(resume: true) }
            await Self.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        /// An interruption already resolved does not swallow a route change that arrives with its
        /// late end.
        @Test func lateEndDoesNotHideARouteChange() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            try await link.start()
            rig.endInterruption(resume: false)
            rig.moveMicrophone(to: 2)
            await Self.expectRunning(link, unit, starts: 3)
            await link.close()
        }

        @Test func mediaServicesResetRestartsOnce() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            rig.session.isActive = false
            rig.owner.deliver(.mediaServicesLost)
            rig.owner.deliver(.mediaServicesReset)
            await Self.expectRunning(link, unit, starts: 2)
            #expect(rig.session.isActive)
            await link.close()
        }
    }

    /// What can happen while a link starts.
    @Suite struct SessionStartTests {
        /// A refused configuration gives back a session it activated, and leaves alone one it did
        /// not.
        @Test func refusedConfigurationGivesTheSessionBack() async throws {
            let rig = SessionRig()
            rig.session.headphones = true
            rig.session.overrideWorks = false
            let refused = try rig.link(FakeAudioUnit())
            await #expect(throws: StreamAudioError.self) { try await refused.start() }
            #expect(rig.session.calls.contains("active=true") && !rig.session.isActive)
            await refused.close()

            let other = SessionRig()
            other.session.failing = ["category"]
            let inactive = try other.link(FakeAudioUnit())
            await #expect(throws: StreamAudioError.self) { try await inactive.start() }
            #expect(other.session.calls == ["category"])
            await inactive.close()
        }

        @Test func interruptionWhileTheUnitStartsIsSeen() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            unit.onStart = { rig.interrupt() }
            _ = try? await link.start()
            await link.service()
            #expect(await link.report().state != .running && !unit.running)
            await link.close()
        }

        /// The session is interrupted at each step of its configuration: the start is refused and
        /// nothing stays active.
        @Test(arguments: ["active=true", "input=Built-In Microphone", "inputChannels=1"])
        func interruptionWhileTheSessionIsConfigured(step: String) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            rig.session.onCall = { call in
                guard call == step else { return }
                rig.session.onCall = { _ in }
                rig.interrupt()
            }
            await #expect(throws: StreamAudioError.self) { try await link.start() }
            #expect(!unit.running && !rig.session.isActive)
            await link.close()
        }

        /// An interruption between planning and starting voids what planning acquired.
        @Test func interruptionBetweenPlanningAndStarting() throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let device = rig.device(unit)
            let route = try StreamAudioRoute.plan(
                input: device.defaultInput(), output: nil, preferences: .init())
            rig.interrupt()
            let pump = try StreamAudioTimingTests.pump()
            try device.start(bridge: pump.bridge, route: route, input: true, output: false)
            #expect(rig.session.isActive && unit.running)
            device.relinquish()
            #expect(!rig.session.isActive)
        }

        @Test func routeChangeWhileTheUnitStartsIsSeen() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            unit.onStart = {
                unit.onStart = {}
                rig.moveMicrophone(to: 2)
            }
            try await link.start()
            await SessionInterruptionTests.expectRunning(link, unit, starts: 2)
            #expect(await link.report().routeChanges == 1)
            await link.close()
        }

        /// The microphone changed after planning, by data source alone (same name and pattern) or
        /// by pattern alone: the start is refused.
        @Test(arguments: [true, false]) func plannedMicrophoneIsTheOneStarted(byPattern: Bool) throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let device = rig.device(unit)
            let route = try StreamAudioRoute.plan(
                input: device.defaultInput(), output: nil, preferences: .init())
            if byPattern {
                rig.session.current.inputs[0].dataSources[0].selectedPolarPattern = .cardioid
            } else {
                rig.session.current.inputs[0].dataSources[0].id = 9
                rig.session.current.inputs[0].selectedDataSourceID = 9
            }
            let pump = try StreamAudioTimingTests.pump()
            #expect(throws: StreamAudioError.self) {
                try device.start(bridge: pump.bridge, route: route, input: true, output: false)
            }
            #expect(!unit.running)
            device.relinquish()
        }

        /// A device that gave the session up posts nothing more to the bridge it had.
        @Test func relinquishedDevicePostsNothing() throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let device = rig.device(unit)
            let route = try StreamAudioRoute.plan(
                input: device.defaultInput(), output: nil, preferences: .init())
            let pump = try StreamAudioTimingTests.pump()
            try device.start(bridge: pump.bridge, route: route, input: true, output: false)
            rig.interrupt()
            #expect(pump.counters().noticesPosted == 1)
            device.relinquish()
            rig.interrupt()
            rig.moveMicrophone(to: 2)
            #expect(pump.counters().noticesPosted == 1)
        }
    }
#endif
