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

        func device(
            _ unit: FakeAudioUnit = FakeAudioUnit(), capture: CaptureLayout = .automatic,
            preferences: AudioSessionPreferences = .init()
        ) -> SessionAudioDevice {
            SessionAudioDevice(owner: owner, unit: unit, preferences: preferences, capture: capture)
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
            guard !session.current.inputs.isEmpty else { return }
            session.current.inputs[0].selectedDataSourceID = source
            owner.deliver(
                .routeChanged(
                    reason: "routeConfigurationChange", current: SessionRouteSignature(session.current)))
        }
    }

    extension SessionRig {
        enum Event: String, CaseIterable { case interruption, briefInterruption, microphone, headphones }

        func happen(_ event: Event) {
            switch event {
            case .interruption:
                interrupt()
                session.failing = ["active=true"]
            case .briefInterruption:
                interrupt()
                endInterruption(resume: true)
            case .microphone: moveMicrophone(to: 2)
            case .headphones: plugHeadphones()
            }
        }

        func plugHeadphones() {
            session.current.outputs = [FakeAudioSession.headphonePort]
            owner.deliver(
                .routeChanged(reason: "newDeviceAvailable", current: SessionRouteSignature(session.current)))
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

        /// Links that want different things of the session cannot share it, even when both would
        /// work on it as it is.
        @Test func otherPreferencesAreRefused() throws {
            let rig = SessionRig()
            let first = rig.device()
            _ = try first.defaultInput()
            let other = rig.device(preferences: .init(microphone: .front))
            #expect(throws: StreamAudioError.self) { try other.defaultInput() }
            first.relinquish()
            _ = try other.defaultInput()
            other.relinquish()
            #expect(!rig.session.isActive)
        }

        /// One of two links configures the session again after a route change and fails: the
        /// session stays active for the other.
        @Test func failedReconfigurationLeavesTheOtherLinkActive() async throws {
            let rig = SessionRig()
            let (first, second) = (FakeAudioUnit(), FakeAudioUnit())
            let (a, b) = (try rig.link(first), try rig.link(second))
            try await a.start()
            try await b.start()
            rig.moveMicrophone(to: 2)
            rig.session.failing = ["category"]
            await a.service()
            #expect(rig.session.isActive && !rig.session.calls.contains("active=false"))
            // The other link's restart succeeds, and both end on the repaired route.
            rig.session.failing = []
            await b.service()
            await a.service()
            #expect(first.running && second.running)
            #expect(rig.session.current.inputs[0].selectedDataSourceID == 1)
            for link in [a, b] {
                #expect(await link.report().session?.inputs[0].selectedDataSourceID == 1)
            }
            await a.close()
            #expect(rig.session.isActive && second.running)
            await b.close()
            #expect(!rig.session.isActive)
        }

        /// A link's repair changes the shared route and then fails. The other link hears of it.
        @Test func failedRepairStillTellsTheOthers() async throws {
            let rig = SessionRig()
            let (a, b) = (try rig.link(FakeAudioUnit()), try rig.link(FakeAudioUnit()))
            try await a.start()
            rig.moveMicrophone(to: 2)
            try await b.start()
            rig.session.onCall = { call in
                // The category call itself moves the microphone back.
                if call == "input=Built-In Microphone" {
                    rig.session.current.inputs[0].selectedDataSourceID = 1
                }
            }
            rig.session.failing = ["input=Built-In Microphone"]
            await a.service()
            rig.session.failing = []
            await b.service()
            #expect(rig.session.current.inputs[0].selectedDataSourceID == 1)
            for link in [a, b] {
                #expect(await link.report().session?.inputs[0].selectedDataSourceID == 1)
            }
            await a.close()
            await b.close()
        }

        /// The route changes between a probe's two reads. The probe is refused without a call that
        /// would disturb the running link; repairing the route is that link's business.
        @Test func probeDoesNotRepairTheRoute() async throws {
            let rig = SessionRig()
            let running = try rig.link(FakeAudioUnit())
            try await running.start()
            let calls = rig.session.calls
            try Self.probe(rig)
            #expect(rig.session.calls == calls)
            await running.close()
        }

        /// A probe whose route changes between its reads. Synchronous, as a device is not Sendable.
        static func probe(_ rig: SessionRig) throws {
            let probe = rig.device()
            _ = try probe.defaultInput()
            rig.plugHeadphones()
            #expect(throws: StreamAudioError.self) { try probe.defaultOutput() }
            probe.relinquish()
        }

        /// Two running links hear of the same route change: the first to restart configures the
        /// session again, and the second finds it repaired.
        @Test func oneOfTwoLinksRepairsTheRoute() async throws {
            let rig = SessionRig()
            let (first, second) = (FakeAudioUnit(), FakeAudioUnit())
            let (a, b) = (try rig.link(first), try rig.link(second))
            try await a.start()
            try await b.start()
            rig.moveMicrophone(to: 2)
            await a.service()
            let calls = rig.session.calls
            await SessionInterruptionTests.expectRunning(b, second, starts: 1)
            #expect(rig.session.calls == calls && first.running)
            await a.close()
            await b.close()
        }

        /// The planned data source is replaced, so the first link's repair ends on another route. The
        /// second link moves to it without configuring the session under the first.
        @Test func secondLinkFollowsARepairToAnotherRoute() async throws {
            let rig = SessionRig()
            let (first, second) = (FakeAudioUnit(), FakeAudioUnit())
            let (a, b) = (try rig.link(first), try rig.link(second))
            try await a.start()
            try await b.start()
            rig.session.current.availableInputs[0].dataSources[0].id = 9
            rig.moveMicrophone(to: 2)
            await a.service()
            #expect(rig.session.current.inputs[0].selectedDataSourceID == 9)
            let calls = rig.session.calls
            await SessionInterruptionTests.expectRunning(b, second, starts: 2)
            #expect(rig.session.calls == calls && first.running)
            await a.close()
            await b.close()
        }

        /// The live link plans with one device and opens another, so the plan itself tells
        /// microphones apart that share a port and a name.
        @Test func liveLinkComparesTheMicrophone() throws {
            let rig = SessionRig()
            let planned = try #require(try rig.device().defaultInput())
            rig.session.current.availableInputs[0].dataSources[0].id = 9
            let other = try #require(try rig.device().defaultInput())
            #expect(planned.name == other.name && planned.uid == other.uid)
            #expect(LiveLinkAudioIO.same(planned, planned) && !LiveLinkAudioIO.same(other, planned))
        }

        /// The system names a selected data source that its own list does not contain.
        @Test func liveLinkComparesAnUnlistedMicrophone() throws {
            func description(_ id: Int) throws -> AudioDeviceDescription {
                var state = FakeAudioSession().state()
                state.inputs = [FakeAudioSession().state().availableInputs[0]]
                state.inputs[0].dataSources = []
                state.inputs[0].selectedDataSourceID = id
                return try #require(AudioSessionPolicy.inputDescription(state))
            }
            #expect(try LiveLinkAudioIO.same(description(8), description(8)))
            #expect(try !LiveLinkAudioIO.same(description(8), description(9)))
        }

        /// A link told to wait for its caller is not resumed by an interruption of another link.
        @Test func anotherLinksInterruptionDoesNotResume() async throws {
            let rig = SessionRig()
            let (waitingUnit, otherUnit) = (FakeAudioUnit(), FakeAudioUnit())
            let waiting = try await SessionInterruptionTests.interrupted(rig, waitingUnit)
            rig.endInterruption(resume: false)
            await waiting.service()
            let other = try rig.link(otherUnit)
            try await other.start()
            rig.interrupt()
            rig.endInterruption(resume: true)
            await SessionInterruptionTests.expectRunning(other, otherUnit, starts: 2)
            await waiting.service()
            #expect(await waiting.report().state == .interrupted && !waitingUnit.running)
            try await waiting.start()
            #expect(waitingUnit.running)
            await waiting.close()
            await other.close()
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

    /// A link that loses its claim, or is asked for, from inside another's session call.
    @Suite struct SessionReentryTests {
        /// A link loses its claim while it looks at a changed route, and another link takes the
        /// session over. The first may join it, but no longer repairs it under the other.
        @Test func lostClaimDoesNotRepairTheRoute() throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let (first, second) = (rig.device(unit), rig.device())
            let route = try StreamAudioRoute.plan(
                input: first.defaultInput(), output: nil, preferences: .init())
            let pump = try StreamAudioTimingTests.pump()
            try first.start(bridge: pump.bridge, route: route, input: true, output: false)
            rig.moveMicrophone(to: 2)
            var calls: [String] = []
            rig.session.onStep = {
                rig.session.onStep = {}
                rig.interrupt()
                rig.endInterruption(resume: true)
                _ = try? second.defaultInput()
                rig.moveMicrophone(to: 2)
                calls = rig.session.calls
            }
            _ = try? first.defaultInput()
            #expect(!calls.isEmpty && rig.session.calls == calls)
            // Nor once it has joined: it has not run on this session.
            rig.moveMicrophone(to: 3)
            _ = try? first.defaultOutput()
            #expect(rig.session.calls == calls)
            first.relinquish()
            second.relinquish()
            #expect(!rig.session.isActive)
        }

        /// The app hears of a session change on the thread that makes it, and asks for a probe
        /// there. The probe is refused, not deadlocked, and the outer start goes on.
        @Test(.timeLimit(.minutes(1))) func probeFromInsideASessionCallIsRefused() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            var refused = false
            rig.session.onCall = { call in
                guard call == "active=true" else { return }
                rig.session.onCall = { _ in }
                let probe = rig.device()
                refused = (try? probe.defaultInput()) == nil
                probe.relinquish()
            }
            try await link.start()
            #expect(refused && unit.running && rig.session.isActive)
            await link.close()
            #expect(!rig.session.isActive)
        }

        /// The app stops the only other running device from inside a session call, which then
        /// fails: nobody is left, and the session does not stay active.
        @Test(.timeLimit(.minutes(1))) func stopFromInsideASessionCallDeactivates() throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let (repairing, other) = (rig.device(unit), rig.device())
            let route = try StreamAudioRoute.plan(
                input: repairing.defaultInput(), output: nil, preferences: .init())
            let pump = try StreamAudioTimingTests.pump()
            try repairing.start(bridge: pump.bridge, route: route, input: true, output: false)
            _ = try other.defaultInput()
            rig.moveMicrophone(to: 2)
            rig.session.failing = ["category"]
            var activeInside = false
            rig.session.onCall = { call in
                guard call == "category" else { return }
                other.relinquish()
                activeInside = rig.session.isActive
            }
            #expect(throws: StreamAudioError.self) { try repairing.defaultInput() }
            #expect(activeInside && !rig.session.isActive)
            #expect(rig.session.calls.filter { $0 == "active=false" }.count == 1)
            repairing.relinquish()
        }

        /// The same while another device looks at the session and is refused it.
        @Test(.timeLimit(.minutes(1)), arguments: [true, false])
        func stopWhileAnotherIsRefusedDeactivates(yielding: Bool) throws {
            let rig = SessionRig()
            let (holding, joining) = (rig.device(), rig.device())
            _ = try holding.defaultInput()
            rig.plugHeadphones()
            rig.session.onStep = {
                rig.session.onStep = {}
                if yielding { holding.yield() } else { holding.relinquish() }
            }
            #expect(throws: StreamAudioError.self) { try joining.defaultInput() }
            #expect(!rig.session.isActive)
            holding.relinquish()
            joining.relinquish()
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
            #expect(try route { _ in } == 0, "the route is as it was")
            #expect(try route { $0.sampleRate = 44_100 } == CYRINX_AUDIO_BRIDGE_NOTICE_RATE)
            #expect(try route(headset) == CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            // Another component taking the session out of measurement mode is a change.
            #expect(try route { $0.isMeasurementMode = false } == CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            #expect(
                try route { $0.inputs[0].selectedDataSourceID = 2 } == CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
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

        /// The caller resumed without the system ever reporting an end. A later restart that fails
        /// for its own reasons is a failure, not that old interruption, and holds nothing.
        @Test(arguments: ["unit", "category"])
        func oldInterruptionDoesNotExcuseAFailure(failing: String) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            try await link.start()
            if failing == "unit" { unit.fails = true } else { rig.session.failing = [failing] }
            rig.moveMicrophone(to: 2)
            await link.service()
            guard case .failed = await link.report().state else {
                Issue.record("a failed restart is reported as something else")
                return
            }
            #expect(!rig.session.isActive)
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
            #expect(await link.report().interruptions == 1)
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

        /// The caller starts a link after a media reset it has not handled yet.
        @Test func startAfterAMediaResetRestartsOnce() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            rig.session.isActive = false
            rig.owner.deliver(.mediaServicesReset)
            try await link.start()
            await Self.expectRunning(link, unit, starts: 2)
            #expect(await link.report().deviceLosses == 1)
            await link.close()
        }

        /// The end of an interruption does not bring lost media services back.
        @Test func interruptionEndDoesNotEndAMediaLoss() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await Self.interrupted(rig, unit)
            rig.owner.deliver(.mediaServicesLost)
            let calls = rig.session.calls
            rig.endInterruption(resume: true)
            await link.service()
            #expect(await link.report().state == .interrupted)
            #expect(rig.session.calls == calls)
            rig.owner.deliver(.mediaServicesReset)
            await Self.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        /// A notice about a route that has been repaired since does not restart IO.
        @Test func lateRouteNoticeChangesNothing() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            var old = rig.session.current
            old.inputs[0].selectedDataSourceID = 2
            rig.owner.deliver(.routeChanged(reason: "late", current: SessionRouteSignature(old)))
            await Self.expectRunning(link, unit, starts: 1)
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

    /// Whether an interruption's end lets the link resume, whatever else happens around it.
    @Suite struct SessionResumeTests {
        /// Media services coming back does not overrule an interruption that ended without the
        /// hint to resume, in whichever order the two arrive.
        @Test(arguments: [true, false]) func mediaResetDoesNotOverruleNoResume(endFirst: Bool) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await SessionInterruptionTests.interrupted(rig, unit)
            rig.owner.deliver(.mediaServicesLost)
            if endFirst { rig.endInterruption(resume: false) }
            rig.owner.deliver(.mediaServicesReset)
            if !endFirst { rig.endInterruption(resume: false) }
            await link.service()
            await link.service()
            #expect(await link.report().state == .interrupted)
            #expect(unit.starts == 1 && !unit.running && !rig.session.isActive)
            try await link.start()
            await SessionInterruptionTests.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        /// A link that waits for its caller is started during another interruption, and a media
        /// reset stops that start. The other interruption still decides.
        @Test(arguments: [true, false]) func laterInterruptionIsNotForgotten(resume: Bool) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await SessionInterruptionTests.interrupted(rig, unit)
            rig.endInterruption(resume: false)
            await link.service()
            let other = try rig.link(FakeAudioUnit())
            try await other.start()
            rig.interrupt()
            rig.session.onCall = { call in
                guard call == "category" else { return }
                rig.session.onCall = { _ in }
                rig.owner.deliver(.mediaServicesReset)
            }
            await #expect(throws: StreamAudioError.self) { try await link.start() }
            rig.endInterruption(resume: resume)
            await link.service()
            await link.service()
            #expect(await link.report().state == (resume ? .running : .interrupted))
            #expect(unit.running == resume && unit.starts == (resume ? 2 : 1))
            await link.close()
            await other.close()
        }

        /// Nothing starts while media services are lost, whoever asks, and the reset resumes the
        /// link that ran.
        @Test func nothingStartsWithoutMediaServices() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let (link, fresh) = (try rig.link(unit), try rig.link(FakeAudioUnit()))
            try await link.start()
            rig.session.isActive = false
            rig.owner.deliver(.mediaServicesLost)
            let calls = rig.session.calls
            await #expect(throws: StreamAudioError.self) { try await link.start() }
            await #expect(throws: StreamAudioError.self) { try await fresh.start() }
            #expect(rig.session.calls == calls)
            rig.owner.deliver(.mediaServicesReset)
            await SessionInterruptionTests.expectRunning(link, unit, starts: 2)
            try await fresh.start()
            await link.close()
            await fresh.close()
        }

        /// A restart's first attempt fails, and an interruption that ends without the hint to
        /// resume comes while it gives the session back: there is no second attempt.
        @Test func noResumeBetweenTwoAttempts() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            rig.session.failing = ["input=Built-In Microphone"]
            rig.session.onCall = { call in
                guard call == "active=false" else { return }
                rig.session.onCall = { _ in }
                rig.session.failing = []
                rig.interrupt()
                rig.endInterruption(resume: false)
            }
            rig.moveMicrophone(to: 2)
            await link.service()
            await link.service()
            #expect(await link.report().state == .interrupted)
            #expect(unit.starts == 1 && !unit.running && !rig.session.isActive)
            await link.close()
        }

        /// A caller's restart fails for the interruption's sake, and the end comes during it: the
        /// link resumes.
        @Test func endDuringAFailedStartResumes() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try await SessionInterruptionTests.interrupted(rig, unit)
            rig.session.failing = ["active=true"]
            rig.session.onCall = { call in
                guard call == "active=true" else { return }
                rig.session.onCall = { _ in }
                rig.endInterruption(resume: true)
            }
            await #expect(throws: StreamAudioError.self) { try await link.start() }
            rig.session.failing = []
            await SessionInterruptionTests.expectRunning(link, unit, starts: 2)
            await link.close()
        }

        /// A caller's restart after a finished interruption or reset fails for its own reasons:
        /// nothing would ever resume the link, so it has failed.
        @Test(arguments: [true, false]) func failedStartWithNothingToWaitFor(reset: Bool) async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            rig.interrupt()
            if reset { rig.owner.deliver(.mediaServicesReset) }
            rig.endInterruption(resume: true)
            unit.fails = true
            await #expect(throws: StreamAudioError.self) { try await link.start() }
            guard case .failed = await link.report().state else {
                Issue.record("still waits for something")
                return
            }
            #expect(!rig.session.isActive)
            unit.fails = false
            try await link.start()
            await SessionInterruptionTests.expectRunning(link, unit, starts: 3)
            await link.close()
        }

        /// An interruption that ends without the hint to resume, during an automatic restart for
        /// another reason: the link waits for its caller, whichever step it came at.
        @Test func noResumeDuringARestart() async throws {
            for step in 0..<20 {
                let (rig, unit) = (SessionRig(), FakeAudioUnit())
                let link = try rig.link(unit)
                try await link.start()
                rig.moveMicrophone(to: 2)
                var countdown = step
                rig.session.onStep = {
                    countdown -= 1
                    guard countdown == -1 else { return }
                    rig.interrupt()
                    rig.endInterruption(resume: false)
                }
                await link.service()
                rig.session.onStep = {}
                let interrupted = countdown < 0
                #expect(unit.starts == (interrupted ? 1 : 2), "step \(step)")
                #expect(await link.report().state == (interrupted ? .interrupted : .running), "step \(step)")
                await link.service()
                let state = await link.report().state
                #expect(state == (interrupted ? .interrupted : .running), "step \(step)")
                #expect(unit.running == rig.session.isActive && unit.running == (state == .running))
                await link.close()
            }
        }

        /// The same as the unit starts: the restart does not count as one.
        @Test func noResumeWhileTheUnitRestarts() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            unit.onStart = {
                rig.interrupt()
                rig.endInterruption(resume: false)
            }
            rig.moveMicrophone(to: 2)
            await link.service()
            let report = await link.report()
            #expect(report.state == .interrupted && !unit.running && !rig.session.isActive)
            #expect(report.lifecycle.filter { $0 == .running }.count == 1)
            await link.close()
        }

        /// Interrupted while it is being configured, a session is not activated any more.
        @Test func interruptedConfigurationDoesNotActivate() throws {
            let rig = SessionRig()
            let device = rig.device()
            rig.session.onCall = { call in
                if call == "category" { rig.interrupt() }
            }
            #expect(throws: StreamAudioError.self) { try device.defaultInput() }
            #expect(!rig.session.calls.contains("active=true"))
            device.relinquish()
        }
    }

    /// What can happen while a link starts.
    @Suite struct SessionStartTests {
        /// Each kind of event at every step of a start, and of a restart: between any two session
        /// calls or reads, and as the unit starts. Afterwards the link runs on the active session
        /// and the microphone it reports, or it runs nothing; a restart never ends in `failed`.
        @Test(arguments: SessionRig.Event.allCases, [false, true])
        func eventAtEveryStep(event: SessionRig.Event, restarting: Bool) async throws {
            var step = 0
            var reached = true
            while reached {
                reached = false
                let (rig, unit) = (SessionRig(), FakeAudioUnit())
                let link = try rig.link(unit)
                if restarting { try await link.start() }
                var countdown = step
                let happen = {
                    countdown -= 1
                    guard countdown == -1 else { return }
                    reached = true
                    rig.happen(event)
                }
                if restarting { rig.moveMicrophone(to: 2) }
                rig.session.onStep = happen
                unit.onStart = happen
                if !restarting { _ = try? await link.start() }
                await link.service()
                rig.session.onStep = {}
                unit.onStart = {}
                await link.service()
                let state = await link.report().state
                let session = rig.session
                #expect(unit.running == (state == .running), "step \(step): \(state)")
                if unit.running {
                    #expect(session.isActive, "step \(step)")
                    let granted = await link.report().session
                    #expect(
                        session.current.inputs[0].selectedDataSourceID
                            == granted?.inputs[0].selectedDataSourceID,
                        "step \(step)")
                    #expect(session.current.outputs == [FakeAudioSession.speaker], "step \(step)")
                }
                if restarting {
                    #expect(
                        state == (event == .interruption && reached ? .interrupted : .running), "step \(step)"
                    )
                }
                await link.close()
                #expect(!session.isActive, "step \(step)")
                step += 1
            }
            #expect(step > 10)
        }

        /// The route changes that a link's own configuration causes are not a reason to restart.
        @Test func ownConfigurationDoesNotRestartAgain() async throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let link = try rig.link(unit)
            try await link.start()
            rig.moveMicrophone(to: 3)
            rig.session.onCall = { call in
                if call == "input=Built-In Microphone" { rig.moveMicrophone(to: 2) }
            }
            await SessionInterruptionTests.expectRunning(link, unit, starts: 2)
            await link.close()
        }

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

        /// An interruption between planning and starting voids what planning acquired: the start
        /// goes on only if it ended with the hint to resume.
        @Test func interruptionBetweenPlanningAndStarting() throws {
            for (ended, resume) in [(false, false), (true, false), (true, true)] {
                let (rig, unit) = (SessionRig(), FakeAudioUnit())
                let device = rig.device(unit)
                let route = try StreamAudioRoute.plan(
                    input: device.defaultInput(), output: nil, preferences: .init())
                rig.interrupt()
                if ended { rig.endInterruption(resume: resume) }
                let calls = rig.session.calls
                let pump = try StreamAudioTimingTests.pump()
                try? device.start(bridge: pump.bridge, route: route, input: true, output: false)
                #expect(rig.session.isActive == resume && unit.running == resume)
                #expect(resume || rig.session.calls == calls, "nothing is asked of a lost session")
                device.relinquish()
                #expect(!rig.session.isActive)
            }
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

        /// The microphone changes after planning described it, by data source alone (same name and
        /// pattern) or by pattern alone, before or after planning described the speaker. The link
        /// runs on the microphone it planned: selected again when that works, refused otherwise.
        @Test(arguments: ["source", "pattern"], [true, false])
        func plannedMicrophoneIsTheOneStarted(change: String, whilePlanning: Bool) throws {
            for restorable in [true, false] {
                let (rig, unit) = (SessionRig(), FakeAudioUnit())
                let device = rig.device(unit)
                let input = try device.defaultInput()
                let planned = SessionRouteSignature(rig.session.state())
                func moveMicrophone() {
                    var port = rig.session.current.inputs[0]
                    if change == "source" {
                        port.dataSources[0].id = 9
                        port.selectedDataSourceID = 9
                    } else {
                        port.dataSources[0].selectedPolarPattern = .cardioid
                        port.dataSources[0].supportedPolarPatterns = [.cardioid]
                    }
                    rig.session.current.inputs = [port]
                    if !restorable { rig.session.current.availableInputs = [port] }
                }
                if whilePlanning { moveMicrophone() }
                let output = try device.defaultOutput()
                if !whilePlanning { moveMicrophone() }
                let route = try StreamAudioRoute.plan(input: input, output: output, preferences: .init())
                let pump = try StreamAudioTimingTests.pump()
                let start = { try device.start(bridge: pump.bridge, route: route, input: true, output: true) }
                if restorable {
                    try start()
                    #expect(unit.running && SessionRouteSignature(rig.session.state()) == planned)
                } else {
                    #expect(throws: StreamAudioError.self) { try start() }
                    #expect(!unit.running)
                }
                device.relinquish()
            }
        }

        /// Headphones arrive between planning and starting, while no notice reaches the link: the
        /// speaker is selected again, as it would be if they arrived while the link ran.
        @Test func headphonesBetweenPlanningAndStarting() throws {
            let (rig, unit) = (SessionRig(), FakeAudioUnit())
            let device = rig.device(unit)
            let route = try StreamAudioRoute.plan(
                input: device.defaultInput(), output: device.defaultOutput(), preferences: .init())
            rig.session.current.outputs = [FakeAudioSession.headphonePort]
            let pump = try StreamAudioTimingTests.pump()
            try device.start(bridge: pump.bridge, route: route, input: true, output: true)
            #expect(unit.running && rig.session.current.outputs == [FakeAudioSession.speaker])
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
