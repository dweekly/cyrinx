import CCyrinx
import CRealtimeProbe
import Foundation
import Testing

/// The diagnostic recorder (C3-26): configuration, overflow accounting, reset, the injected
/// allocator, the no-allocation producer path and a concurrent producer and consumer.
@Suite struct CyrinxDiagRecorderTests {
    @Test func createRejectsBadConfigurations() {
        var bad: [cyrinx_diag_recorder_config_t] = []
        func variant(_ change: (inout cyrinx_diag_recorder_config_t) -> Void) {
            var config = Diag.config()
            change(&config)
            bad.append(config)
        }
        variant { $0.abi_version = 2 }
        variant { $0.struct_size = CYRINX_DIAG_RECORDER_CONFIG_V1_SIZE - 1 }
        variant { $0.ring_bytes = CYRINX_DIAG_MIN_RING_BYTES - 1 }
        variant { $0.ring_bytes = CYRINX_DIAG_MAX_RING_BYTES + 1 }
        variant { $0.reserved0 = 1 }
        variant { $0.reserved1 = 1 }
        for (index, var config) in bad.enumerated() {
            var created: OpaquePointer? = OpaquePointer(bitPattern: 0x10)
            #expect(
                cyrinx_diag_recorder_create(&config, nil, &created) == CYRINX_STATUS_ERR_INVALID_ARGUMENT,
                "\(index)")
            #expect(created == OpaquePointer(bitPattern: 0x10), "variant \(index) wrote its output")
        }
        var config = Diag.config()
        var halfAllocator = cyrinx_diag_allocator_t(
            allocate: { _, size in malloc(size) }, deallocate: nil, user: nil)
        var created: OpaquePointer?
        #expect(
            cyrinx_diag_recorder_create(&config, &halfAllocator, &created)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_diag_recorder_create(&config, nil, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        cyrinx_diag_recorder_destroy(nil)
    }

    final class CountingAllocator {
        var allocations: [Int] = []
        var deallocations: [Int] = []
        var failNext = false
    }

    @Test func memoryComesFromTheInjectedAllocatorWithinItsBound() throws {
        let counter = CountingAllocator()
        let user = Unmanaged.passUnretained(counter).toOpaque()
        var allocator = cyrinx_diag_allocator_t(
            allocate: { user, size in
                let counter = Unmanaged<CountingAllocator>.fromOpaque(user!).takeUnretainedValue()
                if counter.failNext { return nil }
                counter.allocations.append(size)
                return malloc(size)
            },
            deallocate: { user, pointer, size in
                let counter = Unmanaged<CountingAllocator>.fromOpaque(user!).takeUnretainedValue()
                counter.deallocations.append(size)
                free(pointer)
            }, user: user)
        for ring: UInt32 in [CYRINX_DIAG_MIN_RING_BYTES, 100_003] {
            var config = Diag.config(ring: ring)
            var created: OpaquePointer?
            try #require(cyrinx_diag_recorder_create(&config, &allocator, &created) == CYRINX_STATUS_OK)
            let recorder = try #require(created)
            var snapshot = cyrinx_diag_recorder_snapshot_t()
            snapshot.struct_size = CYRINX_DIAG_RECORDER_SNAPSHOT_V1_SIZE
            snapshot.abi_version = CYRINX_DIAG_RECORDER_SNAPSHOT_ABI_VERSION
            #expect(cyrinx_diag_recorder_snapshot(recorder, &snapshot) == CYRINX_STATUS_OK)
            #expect(counter.allocations.last.map(UInt64.init) == snapshot.context_bytes)
            #expect(snapshot.context_bytes <= UInt64(CYRINX_DIAG_RECORDER_FIXED_BYTES) + UInt64(ring))
            #expect(snapshot.ring_bytes == ring && snapshot.source_id == 7 && snapshot.next_sequence == 1)
            cyrinx_diag_recorder_destroy(recorder)
            #expect(counter.deallocations.last == counter.allocations.last)
        }
        #expect(counter.allocations.count == 2 && counter.deallocations.count == 2)
        counter.failNext = true
        var config = Diag.config()
        var created: OpaquePointer?
        #expect(cyrinx_diag_recorder_create(&config, &allocator, &created) == CYRINX_STATUS_ERR_INTERNAL)
        #expect(created == nil)
    }

    /// Fill a small ring past capacity: every attempt gets a sequence number, dropped records are
    /// counted exactly, and the sequence numbers missing from the drained records are exactly the
    /// dropped ones.
    @Test func overflowDropsTheNewestAndCountsExactly() throws {
        let recorder = try Diag.Recorder(Diag.config(ring: CYRINX_DIAG_MIN_RING_BYTES))
        let text = String(repeating: "x", count: 200)  // 32 + 4 + 2 + 200 = 238 bytes per record
        var dropped: [UInt64] = []
        var droppedBytes: UInt64 = 0
        var sequence: UInt64 = 1
        var attempts = 0
        // Interleave drains so drops fall in the middle of the sequence, not only at the end.
        var drained: [UInt8] = []
        while attempts < 60 {
            let status = cyrinx_diag_record_note(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, text, 200)
            if status == CYRINX_DIAG_STATUS_DROPPED {
                dropped.append(sequence)
                droppedBytes += 238
            } else {
                #expect(status == CYRINX_STATUS_OK)
            }
            sequence += 1
            attempts += 1
            if attempts == 25 { drained += try recorder.drainAll() }
        }
        drained += try recorder.drainAll()
        let snapshot = recorder.snapshot()
        let records = try Diag.records(drained)
        #expect(!dropped.isEmpty)
        #expect(snapshot.next_sequence == UInt64(attempts) + 1)
        #expect(snapshot.records_dropped == UInt64(dropped.count))
        #expect(snapshot.bytes_dropped == droppedBytes)
        #expect(snapshot.first_dropped_sequence == dropped.first)
        #expect(snapshot.last_dropped_sequence == dropped.last)
        #expect(snapshot.records_written + snapshot.records_dropped == UInt64(attempts))
        #expect(snapshot.records_drained == snapshot.records_written)
        #expect(snapshot.ring_used_bytes == 0)
        #expect(snapshot.ring_high_water_bytes <= UInt64(CYRINX_DIAG_MIN_RING_BYTES))
        #expect(snapshot.ring_high_water_bytes > UInt64(CYRINX_DIAG_MIN_RING_BYTES) - 238)
        let present = Set(records.map { $0.view.sequence })
        let missing = (1...UInt64(attempts)).filter { !present.contains($0) }
        #expect(missing == dropped)
        #expect(records.map { $0.view.sequence } == records.map { $0.view.sequence }.sorted())
        // There is a drop both before and after the mid-run drain.
        #expect(dropped.contains { $0 < 25 } && dropped.contains { $0 > 25 })
    }

    @Test func resetDiscardsBufferedRecordsAndKeepsNumbering() throws {
        let recorder = try Diag.Recorder()
        var index = 0
        while index < 5 {
            #expect(
                cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, UInt64(index), 1) == 0)
            index += 1
        }
        _ = try recorder.drainAll()
        index = 0
        while index < 3 {
            #expect(
                cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, UInt64(index), 1) == 0)
            index += 1
        }
        #expect(cyrinx_diag_recorder_reset(recorder.pointer) == CYRINX_STATUS_OK)
        #expect(cyrinx_diag_recorder_reset(nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var snapshot = recorder.snapshot()
        #expect(
            snapshot.records_written == 8 && snapshot.records_drained == 5 && snapshot.records_discarded == 3)
        #expect(snapshot.ring_used_bytes == 0)
        #expect(try recorder.drainAll().isEmpty)
        #expect(
            cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, 9, 1) == CYRINX_STATUS_OK)
        let records = try Diag.records(try recorder.drainAll())
        #expect(records.map { $0.view.sequence } == [9])
        snapshot = recorder.snapshot()
        #expect(snapshot.records_written == snapshot.records_drained + snapshot.records_discarded)
    }

    @Test func drainChecksItsArguments() throws {
        let recorder = try Diag.Recorder()
        var buffer = [UInt8](repeating: 0, count: Int(CYRINX_DIAG_MAX_RECORD_BYTES))
        var bytes = 99
        var records: UInt32 = 99
        #expect(
            cyrinx_diag_recorder_drain(recorder.pointer, &buffer, buffer.count - 1, &bytes, &records)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(bytes == 99 && records == 99)
        #expect(
            cyrinx_diag_recorder_drain(nil, &buffer, buffer.count, &bytes, &records)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            cyrinx_diag_recorder_drain(recorder.pointer, &buffer, buffer.count, &bytes, &records)
                == CYRINX_STATUS_OK)
        #expect(bytes == 0 && records == 0)
    }

}

/// The producer's real-time path and a concurrent producer and consumer.
@Suite struct CyrinxDiagRecorderThreadTests {
    /// Negative control: one allocation and one deallocation inside a window must be counted,
    /// which proves the probe sees allocator calls on this thread.
    @Test func allocatorProbeCountsAnAllocation() throws {
        let control = try #require(Diag.allocatorCalls { cyrinx_rt_probe_allocate_once() })
        #expect(control >= 2, "probe mechanism \(String(cString: cyrinx_rt_probe_mechanism())) missed it")
    }

    /// Every producer call, including on the drop path, makes no allocator call.
    @Test func producerCallsDoNotAllocate() throws {
        let recorder = try Diag.Recorder(Diag.config(ring: CYRINX_DIAG_MIN_RING_BYTES))
        let fixture = DiagFixture()
        var profile = try #require(C3V2.registryProfile(id: 8))
        var result = DiagFixture.batchResult()
        var event = DiagFixture.txEvent()
        var snapshot = DiagFixture.txSnapshot()
        var input = DiagFixture.sessionInput()
        var step = DiagFixture.sessionResult()
        var commit = DiagFixture.sessionEvent()
        let key = strdup("input.device")
        let value = strdup("built-in mic")
        let note = strdup("rt")
        defer {
            free(key)
            free(value)
            free(note)
        }
        var pairs = [cyrinx_diag_route_pair_t(key: key, value: value)]
        let mask = fixture.mask
        let payload = fixture.batchPayload
        var statuses: [cyrinx_abi_status_t] = []
        statuses.reserveCapacity(64)
        let r = recorder.pointer
        // Enough rounds to overflow the 4 KiB ring, so the drop path is measured too.
        let calls = Diag.allocatorCalls {
            var round = 0
            while round < 4 {
                statuses.append(cyrinx_diag_record_versions(r, CYRINX_DIAG_TIME_NONE, 0))
                statuses.append(cyrinx_diag_record_profile(r, CYRINX_DIAG_TIME_NONE, 0, 1, &profile))
                statuses.append(
                    cyrinx_diag_record_batch(
                        r, CYRINX_DIAG_TIME_NONE, 0, 1, 0, &result, mask, mask.count, payload, payload.count))
                statuses.append(cyrinx_diag_record_tx_event(r, CYRINX_DIAG_TIME_NONE, 0, &event))
                statuses.append(cyrinx_diag_record_tx_snapshot(r, CYRINX_DIAG_TIME_NONE, 0, &snapshot))
                statuses.append(cyrinx_diag_record_session_step(r, CYRINX_DIAG_TIME_NONE, 0, &input, &step))
                statuses.append(cyrinx_diag_record_session_commit(r, CYRINX_DIAG_TIME_NONE, 0, &commit))
                statuses.append(
                    cyrinx_diag_record_control(r, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3, 1, 0, 9, payload, 40))
                statuses.append(cyrinx_diag_record_route(r, CYRINX_DIAG_TIME_NONE, 0, &pairs, 1))
                statuses.append(cyrinx_diag_record_gap(r, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3))
                statuses.append(cyrinx_diag_record_note(r, CYRINX_DIAG_TIME_NONE, 0, 1, note, 2))
                round += 1
            }
        }
        #expect(calls == 0)
        #expect(statuses.count == 44)
        #expect(statuses.allSatisfy { $0 == CYRINX_STATUS_OK || $0 == CYRINX_DIAG_STATUS_DROPPED })
        #expect(statuses.contains(CYRINX_DIAG_STATUS_DROPPED), "the drop path was not exercised")
        #expect(recorder.snapshot().records_written + recorder.snapshot().records_dropped == 44)
    }

    /// One producer thread records while one consumer thread drains. Every attempt is either
    /// drained, in order, or counted as dropped. Run under ThreadSanitizer by test-sanitizers.sh.
    @Test func concurrentProducerAndConsumerAccountForEveryRecord() throws {
        let recorder = try Diag.Recorder(Diag.config(ring: 8_192))
        let total = 20_000
        let pointer = recorder.pointer
        let finished = ManagedAtomicFlag()
        let producer = Thread {
            let pointer = recorder.pointer
            var index = 0
            while index < total {
                _ = cyrinx_diag_record_gap(
                    pointer, CYRINX_DIAG_TIME_SAMPLE_CLOCK, UInt64(index), 1, UInt64(index), 1)
                index += 1
            }
            finished.set()
        }
        producer.start()
        var drained: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let done = finished.isSet
            var bytes = 0
            var records: UInt32 = 0
            #expect(
                cyrinx_diag_recorder_drain(pointer, &buffer, buffer.count, &bytes, &records)
                    == CYRINX_STATUS_OK)
            drained += buffer[0..<bytes]
            if done && records == 0 { break }
        }
        let records = try Diag.records(drained)
        let snapshot = recorder.snapshot()
        #expect(snapshot.next_sequence == UInt64(total) + 1)
        #expect(UInt64(records.count) + snapshot.records_dropped == UInt64(total))
        #expect(snapshot.records_drained == UInt64(records.count))
        var previous: UInt64 = 0
        var ordered = true
        for record in records {
            if record.view.sequence <= previous || record.view.time != record.view.sequence - 1 {
                ordered = false
            }
            previous = record.view.sequence
        }
        #expect(ordered)
    }
}

/// A flag set by one thread and read by another, through a lock (test code only).
final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
