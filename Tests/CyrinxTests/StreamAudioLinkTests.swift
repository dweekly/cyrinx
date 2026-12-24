#if os(macOS) || os(iOS)
    import CCyrinx
    import CCyrinxAudioBridge
    import Foundation
    import Testing

    @testable import Cyrinx

    /// C3-14: the device-backed link with a fake device. Capture and render run on their own
    /// threads, as an operating system's audio threads would, while the link's worker decodes
    /// and prepares concurrently. No test plays or records sound.
    @Suite struct StreamAudioLinkTests {
        typealias Fixture = AudioFixture

        static func link(
            wire: FakeWire, transmit: Bool = false, receive: Bool = true, capture: CaptureLayout = .automatic,
            speakers: SpeakerRouting = .default, eventLimit: Int = 256, ingress: UInt64 = 1 << 20
        ) throws -> StreamAudioLink {
            let (_, profile) = try Fixture.shortReceiveProfile()
            let configuration = StreamAudioLink.Configuration(
                receiveProfileID: receive ? 8 : nil, transmit: transmit, speakers: speakers, capture: capture,
                receiver: .init(ingressCapacityFrames: ingress),
                transmitter: .init(
                    leadInSamples: 480, gapSamples: 960, transitionGapSamples: 1_440, tailSamples: 2_400),
                eventBufferLimit: eventLimit, serviceInterval: .milliseconds(2))
            return StreamAudioLink(
                configuration: configuration, device: FakeAudioDevice(wire), receiveProfile: profile)
        }

        /// Closes the link after `seconds` so a test that stops seeing events fails instead of
        /// hanging.
        static func watchdog(_ link: StreamAudioLink, seconds: Double = 300) -> Task<Void, Never> {
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                await link.close()
            }
        }

        /// Capture and render on two threads while the worker runs: the delivered frames equal
        /// batch decodes, and the routed output equals the batch frames at the reported sample
        /// positions.
        @Test func concurrentCaptureAndRenderMatchBatch() async throws {
            let (raw, _) = try Fixture.shortReceiveProfile()
            let capture = try #require(
                SRX.capture(raw, channels: 2, silences: [2_000, 700, 3_000], seed: 31, noise: 0.001))
            let references = try #require(SRX.references(raw, capture))
            #expect(references.count == 2 && references.allSatisfy { $0.blocksOk > 0 })
            let wire = FakeWire(
                input: Fixture.description(channels: 2), output: Fixture.description(channels: 2))
            let link = try Self.link(wire: wire, transmit: true, speakers: .right)
            let watchdog = Self.watchdog(link)
            var reader = EventReader(link)
            let route = try await link.start()
            #expect(route.captureChannels == [0, 1])
            #expect(route.speakerChannels == [1])

            let profile = try BatchPHY.Profile(id: 8)
            let payloads = [C3V2.varied(profile.payloadByteCount, seed: 1), C3V2.varied(500, seed: 2)]
            for payload in payloads { _ = try await link.send(payload, profileID: 8) }
            // Let the worker prepare both frames before render starts, as a real output would
            // after its first callbacks; an underrun here would only shift the frames.
            while (await link.report().transmitter?.preparedInUse ?? 0) < 2 {
                try await Task.sleep(for: .milliseconds(5))
            }

            let bridge = Int(bitPattern: try #require(wire.bridge))
            let planar = Fixture.planar(capture)
            let renderTotal = 480 + 2 * (profile.frameSampleCount + 2_400) + 960 + 4_800
            let output = OutputBox()
            async let captured: Void = Fixture.onAudioThread {
                Fixture.capture(
                    bridge: OpaquePointer(bitPattern: bridge)!, planar,
                    chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 77), startTime: 1_000)
            }
            async let rendered: Void = Fixture.onAudioThread {
                output.set(
                    Fixture.render(
                        bridge: OpaquePointer(bitPattern: bridge)!, outputs: 2,
                        chunks: SRX.randomChunks(total: renderTotal, seed: 78).filter { $0 > 0 }))
            }
            _ = await (captured, rendered)

            let events = await reader.read { batch in
                batch.frames.count >= references.count
                    && batch.transmits.filter { $0.kind == .completed }.count >= 2
            }
            #expect(events.frames.map(Fixture.decision) == references)
            #expect(events.gaps.isEmpty)
            try Self.expectFrames(
                payloads, at: events.transmits, in: output.get(), routed: 1, profile: profile)
            await link.close()
            watchdog.cancel()
            let report = await link.report()
            #expect(report.lifecycle == [.idle, .running, .stopped, .closed])
            #expect(report.counters?.captureFrames == UInt64(capture.sampleFrames))
            #expect(report.receiver?.realtimeViolations == 0)
            #expect(wire.state.withLock { ($0.starts, $0.stops) } == (1, 1))
        }

        /// Each payload's batch frame appears on the routed channel at its FIRST_SAMPLE position;
        /// every other channel is silent.
        static func expectFrames(
            _ payloads: [[UInt8]], at events: [StreamTransmitter.Event], in channels: [[Float]], routed: Int,
            profile: BatchPHY.Profile
        ) throws {
            let firsts = events.filter { $0.kind == .firstSample }.map { Int($0.sampleIndex) }
            #expect(firsts.count == payloads.count)
            for (payload, first) in zip(payloads, firsts) {
                let full = payload + [UInt8](repeating: 0, count: profile.payloadByteCount - payload.count)
                let frame = try BatchPHY.encode(full, profile: profile).samples
                #expect(
                    StreamTX.firstDifference(Array(channels[routed][first..<(first + frame.count)]), frame)
                        == nil)
            }
            for channel in channels.indices where channel != routed {
                #expect(channels[channel].allSatisfy { $0 == 0 })
            }
        }

        /// Stop and start again: the time the device was stopped is declared as a gap of its
        /// exact length, and frames after the restart decode.
        @Test func restartDeclaresTheStoppedInterval() async throws {
            let (raw, _) = try Fixture.shortReceiveProfile()
            let capture = try #require(SRX.capture(raw, channels: 1, silences: [1_000, 1_000], seed: 41))
            let reference = try #require(SRX.references(raw, capture))
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire)
            let watchdog = Self.watchdog(link)
            var reader = EventReader(link)
            try await link.start()
            let planar = Fixture.planar(capture)
            let first = Int(bitPattern: try #require(wire.bridge))
            await Fixture.onAudioThread {
                Fixture.capture(
                    bridge: OpaquePointer(bitPattern: first)!, planar, chunks: [capture.sampleFrames],
                    startTime: 0)
            }
            _ = await reader.read { $0.frames.count >= 1 }
            await link.stop()
            #expect(wire.bridge == nil)
            try await link.start()
            let second = Int(bitPattern: try #require(wire.bridge))
            let resumeAt = Double(capture.sampleFrames + 48_000)
            await Fixture.onAudioThread {
                Fixture.capture(
                    bridge: OpaquePointer(bitPattern: second)!, planar, chunks: [capture.sampleFrames],
                    startTime: resumeAt)
            }
            let after = await reader.read { $0.frames.count >= 1 }
            #expect(after.gaps.count == 1)
            #expect(after.gaps.first?.startSample == UInt64(capture.sampleFrames))
            #expect(after.gaps.first.map { $0.endSample - $0.startSample } == 48_000)
            #expect(after.frames.map(Fixture.decision) == reference)
            #expect(
                after.frames.first?.frameStartSample
                    == UInt64(capture.sampleFrames + 48_000 + capture.frameStarts[0]))
            await link.close()
            watchdog.cancel()
            #expect(
                await link.report().lifecycle == [.idle, .running, .stopped, .running, .stopped, .closed])
        }

        /// A route change to a compatible device restarts IO and reports the new route; one the
        /// contexts cannot use stops the link with a stated reason.
        @Test func routeChangesAreReportedNotHidden() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 2, name: "a"), output: nil)
            let link = try Self.link(wire: wire)
            let watchdog = Self.watchdog(link)
            var reader = EventReader(link)
            try await link.start()
            let before = Int(bitPattern: try #require(wire.bridge))
            await Fixture.onAudioThread {
                Fixture.capture(
                    bridge: OpaquePointer(bitPattern: before)!, [[0.1, 0.1], [0.1, 0.1]], chunks: [2])
            }
            wire.state.withLock { $0.input = Fixture.description(channels: 2, name: "b") }
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            let changed = await reader.read { batch in
                batch.contains { if case .routeChanged = $0 { return true } else { return false } }
            }
            let route = changed.compactMap { event -> StreamAudioRoute? in
                if case .routeChanged(let route) = event { return route } else { return nil }
            }.first
            #expect(route?.input?.name == "b")
            #expect(wire.state.withLock { ($0.starts, $0.stops) } == (2, 1))
            // The first capture on the new route declares a break at the current index.
            let after = Int(bitPattern: try #require(wire.bridge))
            await Fixture.onAudioThread {
                Fixture.capture(
                    bridge: OpaquePointer(bitPattern: after)!, [[0.1, 0.1], [0.1, 0.1]], chunks: [2])
            }
            let breaks = await reader.read { !$0.gaps.isEmpty }
            #expect(breaks.gaps.map(\.startSample) == [2])
            #expect(breaks.gaps.map(\.endSample) == [2])
            #expect(await link.report().counters?.captureBreaks == 1)

            // Now the system moves the input to a 44.1 kHz mono device.
            wire.state.withLock { $0.input = Fixture.description(rate: 44_100, channels: 1, name: "c") }
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_RATE | CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            let failed = await reader.read { batch in
                batch.states.contains { if case .failed = $0 { return true } else { return false } }
            }
            guard case .failed(let reason)? = failed.states.last else {
                Issue.record("link did not fail")
                return
            }
            #expect(reason.contains("sampleRateMismatch"))
            #expect(wire.bridge == nil)
            let report = await link.report()
            #expect(report.routeChanges == 2)
            #expect(report.rateChanges == 1)
            await link.close()
            watchdog.cancel()
        }

        /// An interruption stops IO and resumes it when it ends, with a declared break.
        @Test func interruptionStopsAndResumes() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire)
            let watchdog = Self.watchdog(link)
            var reader = EventReader(link)
            try await link.start()
            wire.state.withLock { $0.interruption = .active }
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION)
            _ = await reader.read { $0.states.contains(.interrupted) }
            #expect(wire.state.withLock { $0.stops } == 1)
            wire.state.withLock { $0.interruption = .ended(resume: true) }
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION)
            _ = await reader.read { $0.states.contains(.running) }
            #expect(wire.state.withLock { $0.starts } == 2)
            let report = await link.report()
            #expect(report.interruptions == 1)
            #expect(report.lifecycle == [.idle, .running, .interrupted, .running])
            await link.close()
            watchdog.cancel()
        }
    }

    extension StreamAudioLinkTests {
        /// An interruption that ends without the system's should-resume hint (iOS) leaves the
        /// link interrupted; the caller's `start()` resumes it.
        @Test func interruptionWithoutResumeWaitsForTheCaller() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire)
            let watchdog = Self.watchdog(link)
            var reader = EventReader(link)
            try await link.start()
            wire.state.withLock { $0.interruption = .active }
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION)
            _ = await reader.read { $0.states.contains(.interrupted) }
            wire.state.withLock { $0.interruption = .ended(resume: false) }
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION)
            await link.service()
            #expect(await link.report().state == .interrupted)
            #expect(wire.state.withLock { $0.starts } == 1)
            try await link.start()
            #expect(await link.report().state == .running)
            #expect(wire.state.withLock { $0.starts } == 2)
            await link.close()
            watchdog.cancel()
            #expect(
                await link.report().lifecycle == [.idle, .running, .interrupted, .running, .stopped, .closed])
        }

        /// A route notice pending when the caller stops does not restart IO during shutdown
        /// (issue #219, item 1); the session is relinquished on stop, not on internal restarts.
        @Test func stopDoesNotRestartAndRelinquishesOnce() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire)
            try await link.start()
            // The notice is posted from inside the device's stop, so it is pending during the
            // final drain whatever the worker's schedule.
            wire.state.withLock { $0.postOnStop = CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE }
            await link.close()
            #expect(wire.state.withLock { ($0.starts, $0.stops, $0.relinquishes) } == (1, 1, 1))
            #expect(await link.report().lifecycle == [.idle, .running, .stopped, .closed])

            let restarted = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let other = try Self.link(wire: restarted)
            var reader = EventReader(other)
            try await other.start()
            restarted.post(CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            _ = await reader.read { batch in
                batch.contains { if case .routeChanged = $0 { return true } else { return false } }
            }
            #expect(restarted.state.withLock { ($0.starts, $0.relinquishes) } == (2, 0))
            await other.stop()
            #expect(restarted.state.withLock { $0.relinquishes } == 1)
            await other.close()
        }

        #if os(iOS)
            /// The iOS device does not resample, so planning refuses output resampling there
            /// rather than advertising a route RemoteIO would not open.
            @Test func iosPlanningRefusesOutputResampling() throws {
                let wire = FakeWire(input: nil, output: Fixture.description(rate: 44_100, channels: 2))
                let configuration = StreamAudioLink.Configuration(transmit: true, allowOutputResampling: true)
                #expect(throws: StreamAudioError.resamplingUnsupported("output on iOS")) {
                    try StreamAudioLink.plan(configuration, device: FakeAudioDevice(wire))
                }
            }
        #endif

        /// An interruption that began and ended between two service passes (one notice, the
        /// device no longer interrupted) restarts IO when the system says to resume, and leaves
        /// the link interrupted when it says not to.
        @Test func interruptionBetweenPassesIsNotLost() async throws {
            for resumes in [true, false] {
                let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
                let link = try Self.link(wire: wire)
                let watchdog = Self.watchdog(link)
                defer { watchdog.cancel() }
                var reader = EventReader(link)
                try await link.start()
                wire.state.withLock { $0.interruption = .ended(resume: resumes) }
                wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION)
                if resumes {
                    _ = await reader.read { batch in
                        batch.contains { if case .routeChanged = $0 { return true } else { return false } }
                    }
                    #expect(wire.state.withLock { $0.starts } == 2)
                    #expect(await link.report().state == .running)
                } else {
                    _ = await reader.read { $0.states.contains(.interrupted) }
                    #expect(wire.state.withLock { $0.starts } == 1)
                }
                #expect(await link.report().interruptions == 1)
                await link.close()
            }
        }

        /// An interruption that ends together with a lost device or a changed route (a media
        /// services reset posts both) restarts IO once, not once per notice.
        @Test func noticesInOnePassRestartOnce() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire)
            try await link.start()
            wire.state.withLock { $0.interruption = .ended(resume: true) }
            wire.post(
                CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION | CYRINX_AUDIO_BRIDGE_NOTICE_DEVICE_DEAD
                    | CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            await link.service()
            #expect(wire.state.withLock { ($0.starts, $0.stops) } == (2, 1))
            let report = await link.report()
            #expect(report.state == .running)
            #expect((report.interruptions, report.deviceLosses, report.routeChanges) == (1, 1, 1))
            await link.close()
        }

        /// A device that does not ask for a second try (every device on macOS) gets one: the first
        /// failure is the one reported.
        @Test func failedRestartIsTriedOnce() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire)
            try await link.start()
            wire.state.withLock { $0.failStart = true }
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            await link.service()
            guard case .failed = await link.report().state else {
                Issue.record("the restart should have failed")
                return
            }
            #expect(wire.state.withLock { ($0.attempts, $0.relinquishes) } == (2, 1))
            await link.close()
        }

        /// A failed service pass stops IO and gives the session back without waiting for the
        /// caller; the link can be started again.
        @Test func serviceFailureReleasesTheSession() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire)
            try await link.start()
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_OVERLOAD)
            await link.serviceFailed(.bridgeUnavailable)
            #expect(await link.report().overloads == 1)
            #expect(wire.bridge == nil)
            #expect(wire.state.withLock { ($0.starts, $0.stops, $0.relinquishes) } == (1, 1, 1))
            guard case .failed(let reason) = await link.report().state else {
                Issue.record("link did not fail")
                return
            }
            #expect(reason.contains("service"))
            try await link.start()
            #expect(await link.report().state == .running)
            // The new run has its own service loop: it handles a notice nobody asks it to.
            let watchdog = Self.watchdog(link)
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            while await link.report().routeChanges == 0, await link.report().state != .closed {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await link.report().routeChanges == 1)
            await link.close()
            watchdog.cancel()
        }

        /// Profiles are defined at 48 kHz: another rate is refused even when the device runs at
        /// it, for sending and for receiving, before any IO starts.
        @Test func otherSampleRatesAreRefused() throws {
            for id in UInt32(1)...UInt32(cyrinx_profile_v2_get_count_all()) {
                #expect(Double(try BatchPHY.Profile(id: id).sampleRate) == StreamAudioLink.modemSampleRate)
            }
            let device = Fixture.description(rate: 44_100, channels: 1)
            let sending = StreamAudioLink.Configuration(transmit: true, sampleRate: 44_100)
            let receiving = StreamAudioLink.Configuration(receiveProfileID: 8, sampleRate: 44_100)
            for configuration in [sending, receiving] {
                let refusal = StreamAudioError.sampleRateMismatch(
                    direction: "configuration", device: 44_100, required: 48_000)
                #expect(throws: refusal) {
                    try StreamAudioLink.plan(
                        configuration, device: FakeAudioDevice(FakeWire(input: device, output: device)))
                }
            }
        }

        /// After a restart, timing never pairs an anchor of the new run with one of the last; the
        /// sample positions carry on.
        @Test func timingForgetsTheLastRun() async throws {
            let wire = FakeWire(
                input: Fixture.description(channels: 1), output: Fixture.description(channels: 1))
            wire.state.withLock {
                $0.latency = StreamAudioLatency(
                    inputSeconds: 0.002, outputSeconds: 0.004, ioBufferSeconds: 0.005, source: "fake")
            }
            let link = try Self.link(wire: wire, transmit: true)
            func call(capture: Bool, host: UInt64) async throws {
                let bridge = Int(bitPattern: try #require(wire.bridge))
                await Fixture.onAudioThread {
                    let pointer = OpaquePointer(bitPattern: bridge)!
                    let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 480)
                    buffer.initialize(repeating: 0, count: 480)
                    defer { buffer.deallocate() }
                    var input: UnsafePointer<Float>? = UnsafePointer(buffer)
                    var output: UnsafeMutablePointer<Float>? = buffer
                    if capture {
                        _ = cyrinx_audio_bridge_capture_timed(pointer, &input, 1, 480, 0, 0, host)
                    } else {
                        _ = cyrinx_audio_bridge_render_timed(pointer, &output, 1, 480, 0, 0, host)
                    }
                }
            }
            try await link.start()
            try await call(capture: true, host: 1_000)
            try await call(capture: false, host: 2_000)
            #expect(await link.report().timing?.predictedEchoOffsetSamples != nil)
            await link.stop()
            try await link.start()
            try await call(capture: false, host: 900_000_000)
            var timing = try #require(await link.report().timing)
            #expect(timing.capture == nil)
            #expect(timing.render?.position == 480)
            #expect(timing.predictedEchoOffsetSamples == nil)
            try await call(capture: true, host: 900_001_000)
            timing = try #require(await link.report().timing)
            #expect(timing.capture?.position == 480)
            #expect(timing.predictedEchoOffsetSamples != nil)
            await link.close()
        }

        /// The report carries the latest callback anchors and the device's reported latencies.
        @Test func reportCarriesTiming() async throws {
            let wire = FakeWire(
                input: Fixture.description(channels: 1), output: Fixture.description(channels: 2))
            wire.state.withLock {
                $0.latency = StreamAudioLatency(
                    inputSeconds: 0.002, outputSeconds: 0.004, ioBufferSeconds: 0.005, source: "fake")
            }
            let link = try Self.link(wire: wire, transmit: true)
            try await link.start()
            let bridge = Int(bitPattern: try #require(wire.bridge))
            await Fixture.onAudioThread {
                let pointer = OpaquePointer(bitPattern: bridge)!
                let samples = [Float](repeating: 0, count: 480)
                let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 480)
                defer { buffer.deallocate() }
                samples.withUnsafeBufferPointer { input in
                    var channel: UnsafePointer<Float>? = input.baseAddress
                    _ = cyrinx_audio_bridge_capture_timed(pointer, &channel, 1, 480, 0, 1, 1_000)
                }
                var outputs: [UnsafeMutablePointer<Float>?] = [buffer, nil]
                _ = cyrinx_audio_bridge_render_timed(pointer, &outputs, 2, 480, 0, 1, 2_000)
            }
            let timing = try #require(await link.report().timing)
            #expect(timing.capture?.frames == 480 && timing.render?.frames == 480)
            #expect(timing.latency?.source == "fake")
            #expect(timing.predictedEchoOffsetSamples != nil)
            #expect(await link.report().session == nil)
            await link.close()
        }

        /// Layout refusals: a stereo request on a mono microphone, and a restart onto a device
        /// with fewer channels than the receiver was built for.
        @Test func layoutRefusals() async throws {
            let mono = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let strict = try Self.link(wire: mono, capture: .stereo)
            await #expect(throws: StreamAudioError.self) { try await strict.start() }
            #expect(mono.state.withLock { $0.starts } == 0)
            // A refused start gives the session back (iOS) though the link never ran.
            #expect(mono.state.withLock { $0.relinquishes } == 1)

            let wire = FakeWire(
                input: Fixture.description(channels: 2), output: Fixture.description(channels: 1))
            let speakers = try Self.link(wire: wire, transmit: true, receive: false, speakers: .left)
            await #expect(throws: StreamAudioError.self) { try await speakers.start() }

            let stereo = FakeWire(input: Fixture.description(channels: 2), output: nil)
            let link = try Self.link(wire: stereo)
            var reader = EventReader(link)
            let watchdog = Self.watchdog(link)
            try await link.start()
            stereo.state.withLock { $0.input = Fixture.description(channels: 1) }
            stereo.post(CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            let events = await reader.read {
                $0.states.contains { if case .failed = $0 { true } else { false } }
            }
            #expect(
                events.states.contains {
                    if case .failed(let why) = $0 { why.contains("layoutUnavailable") } else { false }
                })
            // The failed restart gave the session back itself, before anyone closed the link. (The
            // report waits for the pass that posted the event to finish.)
            _ = await link.report()
            #expect(stereo.state.withLock { $0.relinquishes } == 1)
            await link.close()
            watchdog.cancel()
        }

        /// A consumer that stops listening is recorded and the link keeps running; events
        /// beyond the buffer limit are dropped and counted, never blocking the worker.
        @Test func consumerCancellationAndBoundedEvents() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire, eventLimit: 4)
            try await link.start()
            let bridge = Int(bitPattern: try #require(wire.bridge))
            // Ten breaks: ten gap events plus the state event, with nobody reading.
            await Fixture.onAudioThread {
                let pointer = OpaquePointer(bitPattern: bridge)!
                var time = 0.0
                var index = 0
                while index < 10 {
                    time = Fixture.capture(bridge: pointer, [[0, 0, 0]], chunks: [3], startTime: time + 100)
                    index += 1
                }
            }
            await link.service()
            #expect(await link.report().eventsDropped >= 6)
            let consumer = Task {
                var seen = 0
                for await _ in link.events { seen += 1 }
                return seen
            }
            try await Task.sleep(for: .milliseconds(50))
            consumer.cancel()
            #expect(await consumer.value == 4)
            while !(await link.report().consumerGone) { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await link.report().state == .running)
            await link.close()
        }
    }

    extension StreamAudioLinkTests {
        /// A frame that ends just before the stop is delivered by it, with no gap reported.
        @Test func stopDecodesAFrameThatJustEnded() async throws {
            let (raw, _) = try Fixture.shortReceiveProfile()
            let capture = try #require(SRX.capture(raw, channels: 1, silences: [1_000, 0], seed: 41))
            let wire = FakeWire(input: Fixture.description(channels: 1), output: nil)
            let link = try Self.link(wire: wire)
            let watchdog = Self.watchdog(link)
            var reader = EventReader(link)
            try await link.start()
            // The capture without the silence after its frame.
            let end = capture.frameStarts[0] + capture.frameSamples
            let planar = Fixture.planar(capture).map { Array($0[..<end]) }
            let bridge = Int(bitPattern: try #require(wire.bridge))
            await Fixture.onAudioThread {
                Fixture.capture(
                    bridge: OpaquePointer(bitPattern: bridge)!, planar, chunks: [end], startTime: 0)
            }
            await link.stop()
            let events = await reader.read { $0.contains(.state(.stopped)) }
            #expect(events.frames.map(\.frameStartSample) == [UInt64(capture.frameStarts[0])])
            #expect(events.gaps.isEmpty)
            await link.close()
            watchdog.cancel()
        }

        /// Another microphone's clock says nothing about the time since the last one's samples: the
        /// change is a break of no stated length, not the difference of the two clocks.
        @Test func anotherInputDeviceIsABreakWithoutALength() async throws {
            let wire = FakeWire(input: Fixture.description(channels: 1, name: "one"), output: nil)
            let link = try Self.link(wire: wire)
            let block = [[Float](repeating: 0, count: 1_000)]
            for (name, time) in [("one", 0.0), ("two", 100_000), ("two", 101_500)] {
                wire.state.withLock { $0.input = Fixture.description(channels: 1, name: name) }
                try await link.start()
                let bridge = Int(bitPattern: try #require(wire.bridge))
                await Fixture.onAudioThread {
                    Fixture.capture(
                        bridge: OpaquePointer(bitPattern: bridge)!, block, chunks: [1_000], startTime: time)
                }
                await link.stop()
            }
            await link.close()
            var reader = EventReader(link)
            let gaps = await reader.read { _ in false }.gaps
            #expect(gaps.map(\.startSample) == [1_000, 2_000])
            #expect(gaps.map { $0.endSample - $0.startSample } == [0, 500])
        }

        /// The speakers chosen while running stay chosen when the link plans its route again.
        @Test func chosenSpeakersSurviveARestart() async throws {
            let wire = FakeWire(input: nil, output: Fixture.description(channels: 2))
            let link = try Self.link(wire: wire, transmit: true, receive: false, speakers: .both)
            #expect(try await link.start().speakerChannels == [0, 1])
            try await link.setSpeakers(.right)
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            await link.service()
            #expect(wire.state.withLock { $0.starts } == 2)
            #expect(await link.report().route?.speakerChannels == [1])
            await link.stop()
            #expect(try await link.start().speakerChannels == [1])
            await link.close()
        }

        /// Overloads posted between two service passes are all counted, with one event.
        @Test func everyOverloadIsCounted() async throws {
            let wire = FakeWire(input: nil, output: Fixture.description(channels: 2))
            let link = try Self.link(wire: wire, transmit: true, receive: false)
            try await link.start()
            for _ in 0..<3 { wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_OVERLOAD) }
            await link.service()
            await link.service()
            #expect(await link.report().overloads == 3)
            wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_OVERLOAD)
            await link.service()
            #expect(await link.report().overloads == 4)
            // Those of the last moments before a stop count too.
            for _ in 0..<2 { wire.post(CYRINX_AUDIO_BRIDGE_NOTICE_OVERLOAD) }
            await link.stop()
            #expect(await link.report().overloads == 6)
            await link.close()
        }

        /// Closing ends every message with an event and refuses new ones; stopping keeps them.
        @Test func closeCancelsWhatWasNotSent() async throws {
            let wire = FakeWire(input: nil, output: Fixture.description(channels: 2))
            let link = try Self.link(wire: wire, transmit: true, receive: false)
            var reader = EventReader(link)
            try await link.start()
            let message = try await link.send([1, 2, 3], profileID: 8)
            await link.stop()
            #expect(await link.report().transmitter?.messagesCancelled == 0)
            await link.close()
            let events = await reader.read { _ in false }
            #expect(events.transmits.map(\.kind) == [.accepted, .cancelled])
            #expect(events.transmits.allSatisfy { $0.message == message })
            #expect(events.states.last == .closed)
            await #expect(throws: StreamAudioError.notRunning) { try await link.send([4], profileID: 8) }
            // Ending the stream is not a reader leaving.
            #expect(await !link.report().consumerGone)
        }
    }
#endif
