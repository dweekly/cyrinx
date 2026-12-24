import CCyrinx
import CStreamRxDiagnostics
import Foundation
import Testing

/// C3-09: the producer calls do no allocation, FFT, correlation or decode (guarded entry points
/// with negative controls that must be caught), call nothing outside a reviewed allowlist (a
/// static audit of the producer source region, with its own negative controls), and run
/// concurrently with the worker; plus argument validation.
@Suite struct CyrinxStreamRXRealtimeTests {
    typealias Equivalence = CyrinxStreamRXEquivalenceTests

    @Test func pushAndDeclareGapRecordNoViolationsOrAllocations() throws {
        let fixture = try Equivalence.makeCase(id: 8, channels: 2, silences: [3_000, 500], seed: 31)
        let allocator = SRX.CountingAllocator()
        let config = SRX.config(channels: 2, ingress: 40_000)
        let rx = try #require(
            SRX.Receiver(fixture.profile, channels: 2, config: config, allocator: allocator))
        let created = allocator.allocations
        fixture.capture.interleaved.withUnsafeBufferPointer { buffer in
            var position = 0
            for (index, chunk) in SRX.randomChunks(total: fixture.capture.sampleFrames, seed: 32).enumerated()
            {
                rx.push(buffer, from: position, to: position + chunk)
                position += chunk
                if index % 97 == 0 {
                    _ = cyrinx_stream_rx_declare_gap(rx.handle, 0)
                }
                if index % 5 == 0 {
                    rx.process()
                    _ = rx.drainAll()
                }
            }
        }
        let snapshot = rx.snapshot()
        #expect(snapshot.realtime_violations == 0)
        #expect(snapshot.overflow_events > 0, "the schedule must also exercise the overflow path")
        #expect(allocator.allocations == created && allocator.deallocations == 0)
    }

    /// Each injected operation inside push must be caught at its site.
    static let faults =
        [(CYRINX_TEST_STREAM_RX_FAULT_ALLOCATE, CYRINX_STREAM_RX_RT_SITE_ALLOCATE)]
        + [(CYRINX_TEST_STREAM_RX_FAULT_CORRELATE, CYRINX_STREAM_RX_RT_SITE_CORRELATION)]
        + [(CYRINX_TEST_STREAM_RX_FAULT_FFT, CYRINX_STREAM_RX_RT_SITE_FFT)]

    @Test(arguments: faults)
    func injectedForbiddenOperationIsCaught(fault: UInt32, site: UInt32) throws {
        let profile = try #require(SRX.profile(1))
        let allocator = SRX.CountingAllocator()
        let rx = try #require(SRX.Receiver(profile, channels: 1, allocator: allocator))
        let samples = [Float](repeating: 0.1, count: 8_192)
        samples.withUnsafeBufferPointer { buffer in
            _ = rx.push(buffer, from: 0, to: 4_096)
            #expect(rx.snapshot().realtime_violations == 0, "clean before injection")
            cyrinx_test_stream_rx_set_faults(rx.handle, fault)
            rx.push(buffer, from: 4_096, to: 8_192)
            cyrinx_test_stream_rx_set_faults(rx.handle, 0)
        }
        let snapshot = rx.snapshot()
        #expect(snapshot.realtime_violations >= 1)
        #expect(snapshot.realtime_violation_site == site)
        if fault == CYRINX_TEST_STREAM_RX_FAULT_ALLOCATE {
            #expect(allocator.allocations == 2 && allocator.deallocations == 1, "the hook saw the allocation")
        }
        rx.process()
        #expect(
            rx.snapshot().realtime_violations == snapshot.realtime_violations, "worker calls are not flagged")
    }

    // MARK: Static audit of the producer region

    /// The region's own functions, C11 atomics, the thread token (pthread_self, which reads a
    /// thread register and does not allocate), and the test fault-injection hook, whose
    /// operations the guarded entry points catch.
    static let allowedCalls = Set(
        ["cyrinx_stream_rx_push", "cyrinx_stream_rx_declare_gap", "srx_publish_pending", "srx_record_gap"]
            + ["srx_rt_enter", "srx_rt_leave", "srx_thread_token"]
            + ["atomic_load_explicit", "atomic_store_explicit", "atomic_fetch_add_explicit"]
            + ["srx_inject_faults"])
    static let keywords: Set<String> = ["if", "for", "while", "switch", "return", "sizeof"]

    /// Calls in `region` (comments removed) that are not on the allowlist.
    static func forbiddenCalls(in region: String) throws -> [String] {
        let withoutBlock = region.replacingOccurrences(
            of: #"/\*[\s\S]*?\*/"#, with: " ", options: .regularExpression)
        let code = withoutBlock.replacingOccurrences(of: #"//[^\n]*"#, with: " ", options: .regularExpression)
        let pattern = try NSRegularExpression(pattern: #"\b([A-Za-z_][A-Za-z0-9_]*)\s*\("#)
        let range = NSRange(code.startIndex..., in: code)
        var found = pattern.matches(in: code, range: range).compactMap { match -> String? in
            guard let name = Range(match.range(at: 1), in: code).map({ String(code[$0]) }) else { return nil }
            return keywords.contains(name) || allowedCalls.contains(name) ? nil : name
        }
        // A call through a parenthesized or indexed expression has no name before its parenthesis.
        if code.range(of: #"[\)\]]\s*\("#, options: .regularExpression) != nil {
            found.append("indirect call")
        }
        return found
    }

    static func producerRegion() throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CCyrinx/cyrinx_stream_rx.c")
        let source = try String(contentsOf: url, encoding: .utf8)
        let begin = try #require(source.range(of: "/* BEGIN REAL-TIME PRODUCER PATH"))
        let end = try #require(source.range(of: "/* END REAL-TIME PRODUCER PATH */"))
        return String(source[begin.lowerBound..<end.lowerBound])
    }

    @Test func producerRegionCallsOnlyAllowedFunctions() throws {
        let region = try Self.producerRegion()
        #expect(region.contains("cyrinx_stream_rx_push(cyrinx_stream_rx_t *rx"), "push is inside the region")
        #expect(region.contains("cyrinx_stream_rx_declare_gap(cyrinx_stream_rx_t *rx"), "declare_gap too")
        let forbidden = try Self.forbiddenCalls(in: region)
        #expect(forbidden.isEmpty, "\(forbidden)")
    }

    /// Negative controls: the audit must flag an allocation, a lock, a log, an FFT and a decode
    /// spliced into the region.
    static let injections =
        ["void *p = malloc(64);", "pthread_mutex_lock(&lock);", "fprintf(stderr, \"x\");"]
        + ["cyrinx_rfft(plan, a, b, c);", "srx_detect_block(rx, 1);", "free (p);"]
        + ["(*rx->allocator.allocate)(rx->allocator.user, 64);", "handlers[kind](rx);"]

    @Test(arguments: injections)
    func auditFlagsInjectedCalls(injected: String) throws {
        let region = try Self.producerRegion()
        let doctored = region.replacingOccurrences(
            of: "srx_rt_enter(rx);", with: "srx_rt_enter(rx); " + injected)
        #expect(doctored != region)
        let forbidden = try Self.forbiddenCalls(in: doctored)
        #expect(!forbidden.isEmpty, "audit missed: \(injected)")
    }

    // MARK: Concurrency

    /// Shares one receiver between a producer thread and the worker (the test thread).
    final class Run: @unchecked Sendable {
        let rx: SRX.Receiver
        let capture: SRX.Capture
        let lock = NSLock()
        var finished = false

        init(rx: SRX.Receiver, capture: SRX.Capture) {
            self.rx = rx
            self.capture = capture
        }

        func produce() {
            capture.interleaved.withUnsafeBufferPointer { buffer in
                var position = 0
                for chunk in SRX.randomChunks(total: capture.sampleFrames, seed: 55) {
                    rx.push(buffer, from: position, to: position + chunk)
                    position += chunk
                }
            }
            lock.lock()
            finished = true
            lock.unlock()
        }

        func consume() -> [SRX.Event] {
            var events: [SRX.Event] = []
            while true {
                lock.lock()
                let done = finished
                lock.unlock()
                while rx.process() == CYRINX_STATUS_ERR_BUSY {
                    events += rx.drainAll()
                }
                events += rx.drainAll()
                if done { return events }
            }
        }
    }

    @Test func producerThreadRunsConcurrentlyWithWorker() throws {
        let fixture = try Equivalence.makeCase(
            id: 8, channels: 2, silences: [2_000, 0, 1_000, 600], seed: 33)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        let run = Run(rx: rx, capture: fixture.capture)
        let producer = Thread { run.produce() }
        producer.start()
        let events = run.consume()
        Equivalence.expectEquivalent(events, fixture.capture, fixture.references, "concurrent")
        #expect(rx.snapshot().realtime_violations == 0)
    }

    // MARK: Validation

    @Test func createRejectsInvalidConfigurations() throws {
        var profile = try #require(SRX.profile(3))
        var out: OpaquePointer?
        typealias Mutation = (String, (inout cyrinx_stream_rx_config_t) -> Void)
        var mutations: [Mutation] = [("channels 0", { $0.channel_count = 0 })]
        mutations.append(("channels 3", { $0.channel_count = 3 }))
        mutations.append(("reserved", { $0.reserved1 = 1 }))
        mutations.append(("version", { $0.abi_version = 2 }))
        mutations.append(("size", { $0.struct_size = CYRINX_STREAM_RX_CONFIG_V1_SIZE - 1 }))
        mutations.append(("threshold", { $0.detection_threshold = 1.5 }))
        mutations.append(("nan threshold", { $0.detection_threshold = .nan }))
        mutations.append(("events", { $0.max_queued_events = CYRINX_STREAM_RX_MAX_QUEUED_EVENTS + 1 }))
        mutations.append(
            ("ingress", { $0.ingress_capacity_frames = UInt64(CYRINX_STREAM_RX_MAX_INGRESS_FRAMES) + 1 }))
        mutations.append(("history below minimum", { $0.history_capacity_frames = 1_000 }))
        for (label, mutate) in mutations {
            var config = SRX.config(channels: 1)
            mutate(&config)
            #expect(
                cyrinx_stream_rx_create(&profile, &config, nil, &out) == CYRINX_STATUS_ERR_INVALID_ARGUMENT,
                "\(label)")
            #expect(out == nil, "\(label): no output")
        }
        var config = SRX.config(channels: 1)
        profile.identity_sha256.0 ^= 1
        #expect(cyrinx_stream_rx_create(&profile, &config, nil, &out) != CYRINX_STATUS_OK, "stale identity")
        #expect(cyrinx_stream_rx_create(nil, &config, nil, &out) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    @Test func drainAndPushReportMisuseWithoutSideEffects() throws {
        let profile = try #require(SRX.profile(1))
        let rx = try #require(SRX.Receiver(profile, channels: 1))
        var event = cyrinx_stream_rx_event_t()
        event.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE
        event.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION
        #expect(cyrinx_stream_rx_drain(rx.handle, &event, nil, 0, nil, 0) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(
            cyrinx_stream_rx_drain(rx.handle, &event, nil, 4, nil, 0) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_stream_rx_push(rx.handle, nil, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_stream_rx_push(rx.handle, nil, 0) == CYRINX_STATUS_OK)
        #expect(cyrinx_stream_rx_process(nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(rx.snapshot().producer_position == 0)
    }

    /// A buffer too small for a queued frame reports the sizes and leaves the frame queued.
    @Test func undersizedDrainBufferKeepsTheFrame() throws {
        let fixture = try Equivalence.makeCase(id: 1, channels: 1, silences: [500, 500], seed: 34)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        fixture.capture.interleaved.withUnsafeBufferPointer { buffer in
            _ = rx.push(buffer, from: 0, to: fixture.capture.sampleFrames)
        }
        rx.process()
        var event = cyrinx_stream_rx_event_t()
        event.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE
        event.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION
        var payload = [UInt8](repeating: 0, count: 8)
        var mask = [UInt8](repeating: 0, count: 8)
        let status = cyrinx_stream_rx_drain(rx.handle, &event, &payload, payload.count, &mask, mask.count)
        #expect(status == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        #expect(event.payload_bytes == UInt64(rx.payloadBytes) && event.blocks_total == UInt32(rx.blocks))
        #expect(rx.drainAll().compactMap(\.frame).map(\.decision) == fixture.references)
    }
}

/// Producer-position ordering and decoder resource failure.
extension CyrinxStreamRXRealtimeTests {
    /// A producer thread declaring one-sample gaps and pushing small chunks while the worker
    /// processes, drains and takes snapshots: no snapshot shows the worker past the producer
    /// (the producer position is published before the samples or gap it covers).
    @Test func snapshotNeverShowsTheWorkerPastTheProducer() throws {
        let profile = try #require(SRX.profile(1))
        var config = SRX.config(channels: 1)
        config.max_queued_events = CYRINX_STREAM_RX_MAX_QUEUED_EVENTS
        let rx = try #require(SRX.Receiver(profile, channels: 1, config: config))
        final class Flag: @unchecked Sendable {
            let lock = NSLock()
            var done = false
        }
        let flag = Flag()
        nonisolated(unsafe) let handle = rx.handle
        let producer = Thread {
            let chunk = [Float](repeating: 0, count: 3)
            let deadline = Date().addingTimeInterval(1.0)
            var round = 0
            while Date() < deadline {
                round += 1
                if round % 2 == 0 {
                    _ = cyrinx_stream_rx_declare_gap(handle, 1)
                } else {
                    _ = chunk.withUnsafeBufferPointer { cyrinx_stream_rx_push(handle, $0.baseAddress, 3) }
                }
            }
            flag.lock.lock()
            flag.done = true
            flag.lock.unlock()
        }
        producer.start()
        var ahead = 0
        var checks = 0
        while true {
            flag.lock.lock()
            let done = flag.done
            flag.lock.unlock()
            if cyrinx_stream_rx_process(handle) == CYRINX_STATUS_ERR_BUSY {
                _ = rx.drainAll()
            }
            let snapshot = rx.snapshot()
            checks += 1
            if snapshot.consumer_position > snapshot.producer_position { ahead += 1 }
            if done { break }
        }
        #expect(ahead == 0, "\(ahead) of \(checks) snapshots had the consumer past the producer")
        #expect(checks > 1)
    }

    /// A decode the decoder could not get memory for is not reported as a bad frame: process
    /// returns ERR_INTERNAL with nothing queued, and the next call decodes the same candidate,
    /// delivering exactly the batch decision once.
    @Test func decoderResourceFailureLeavesTheFramePending() throws {
        let fixture = try Equivalence.makeCase(id: 8, channels: 1, silences: [1_500, 1_000], seed: 35)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        cyrinx_test_stream_rx_set_faults(rx.handle, CYRINX_TEST_STREAM_RX_FAULT_DECODE_RESOURCE_ONCE)
        fixture.capture.interleaved.withUnsafeBufferPointer { buffer in
            _ = rx.push(buffer, from: 0, to: fixture.capture.sampleFrames)
        }
        #expect(rx.process() == CYRINX_STATUS_ERR_INTERNAL)
        #expect(rx.drainAll().isEmpty)
        #expect(rx.process() == CYRINX_STATUS_OK)
        let frames = rx.drainAll().compactMap(\.frame)
        #expect(frames.map(\.frameStart) == fixture.capture.frameStarts.map { UInt64($0) })
        #expect(frames.map(\.decision) == fixture.references)
    }
}
