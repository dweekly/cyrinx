import CCyrinx
import Foundation
import Testing

/// C3-17: structure layouts, configuration, the injected allocator, early
/// timers, the commit stream across a restart, and a retained teardown failure.
@Suite struct CyrinxSessionBoundaryTests {
    @Test func theVersionOneInitializerWritesOnlyItsOwnLayoutAndIsRejected() {
        var buffer = [UInt8](repeating: 0xA5, count: Int(CYRINX_SESSION_CONFIG_V3_SIZE))
        buffer.withUnsafeMutableBytes { raw in
            let config = raw.baseAddress!.assumingMemoryBound(to: cyrinx_session_config_t.self)
            cyrinx_session_config_init(config)
            var context: OpaquePointer?
            #expect(cyrinx_session_create(config, &context) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        }
        #expect(buffer[Int(CYRINX_SESSION_CONFIG_V1_SIZE)...].allSatisfy { $0 == 0xA5 }, "no write past v1")
    }

    @Test func layoutsMatchTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_session_config_t>.size == Int(CYRINX_SESSION_CONFIG_V3_SIZE))
        #expect(MemoryLayout<cyrinx_session_input_t>.size == Int(CYRINX_SESSION_INPUT_V3_SIZE))
        #expect(MemoryLayout<cyrinx_session_step_result_t>.size == Int(CYRINX_SESSION_STEP_RESULT_V3_SIZE))
        #expect(MemoryLayout<cyrinx_session_event_t>.size == Int(CYRINX_SESSION_EVENT_V2_SIZE))
        #expect(MemoryLayout<cyrinx_session_snapshot_t>.size == Int(CYRINX_SESSION_SNAPSHOT_V3_SIZE))
    }

    @Test func versionTwoStructuresAreRejectedWithoutAnyWrite() throws {
        let engine = try SessionEngine()
        var input = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_START)
        var result = cyrinx_session_step_result_t()
        result.struct_size = CYRINX_SESSION_STEP_RESULT_V3_SIZE
        result.abi_version = 2
        result.reserved0 = 0xAB
        #expect(cyrinx_session_step(engine.context, &input, &result) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(result.reserved0 == 0xAB, "nothing written")
        result.abi_version = CYRINX_SESSION_ABI_VERSION
        input.abi_version = 2
        #expect(cyrinx_session_step(engine.context, &input, &result) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        input.abi_version = CYRINX_SESSION_ABI_VERSION
        input.struct_size = CYRINX_SESSION_INPUT_V2_SIZE
        #expect(cyrinx_session_step(engine.context, &input, &result) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        input.struct_size = CYRINX_SESSION_INPUT_V3_SIZE
        input.reserved1 = 1
        #expect(cyrinx_session_step(engine.context, &input, &result) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(engine.snapshot().epoch == 0)
    }

    @Test func configurationIsValidatedBeforeAnyAllocation() {
        let counter = AllocationCounter()
        var allocator = counter.allocator
        var config = cyrinx_session_config_t()
        cyrinx_session_config_init_v3(&config)
        config.random_seed = 1
        var context: OpaquePointer?
        var mutations: [(inout cyrinx_session_config_t) -> Void] = []
        mutations.append { $0.random_seed = 0 }
        mutations.append { $0.beacon_jitter_ticks = 0 }
        mutations.append { $0.beacon_jitter_ticks = $0.beacon_interval_ticks / 4 - 1 }
        mutations.append {
            $0.beacon_interval_ticks = 7
            $0.beacon_jitter_ticks = 1
        }
        mutations.append { $0.beacon_interval_ticks = UInt64.max }
        mutations.append { $0.beacon_jitter_ticks = CYRINX_SESSION_MAX_DURATION_TICKS + 1 }
        mutations.append { $0.event_queue_capacity = 0 }
        mutations.append { $0.event_queue_capacity = CYRINX_SESSION_MAX_EVENT_QUEUE + 1 }
        mutations.append { $0.generation_limit = 3 }
        mutations.append { $0.abi_version = 1 }
        mutations.append { $0.reserved1 = 1 }
        mutations.append { $0.service_id = 0x1_0000 }
        mutations.append { $0.beacon_interval_ticks = 0 }
        mutations.append { $0.startup_timeout_ticks = 0 }
        mutations += versionThreeMutations()
        for mutate in mutations {
            var copy = config
            mutate(&copy)
            withUnsafePointer(to: &allocator) { pointer in
                copy.allocator = pointer
                #expect(cyrinx_session_create(&copy, &context) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            }
            #expect(counter.calls == 0, "rejected before any allocation")
            #expect(context == nil)
        }
    }

    @Test func earlyTimerFiringRearmsWithoutCommitting() throws {
        let engine = try SessionEngine { $0.startup_timeout_ticks = 100 }
        engine.step(CYRINX_SESSION_INPUT_START)
        let token = engine.timerToken
        engine.now = 50
        let early = engine.step(CYRINX_SESSION_INPUT_TIMER_FIRED) { $0.token = token }
        #expect(early.commitCount == 0)
        let rearm = try #require(early.effects(CYRINX_SESSION_EFFECT_ARM_TIMER).first)
        #expect(rearm.deadline == 100 && rearm.token != token)
    }

    @Test func epochChangeIsVisibleInTheCommitStream() throws {
        let engine = try SessionEngine()
        let cursor = engine.subscribe().0.handle
        engine.startRunning()
        engine.complete(engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        engine.step(CYRINX_SESSION_INPUT_START)
        var seen: [(UInt64, UInt64)] = []
        while case (CYRINX_STATUS_OK, let commit?) = engine.peek(cursor) {
            seen.append((commit.epoch, commit.generation))
            let acknowledged = engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
            try #require(acknowledged.status == CYRINX_STATUS_OK)
        }
        #expect(seen.map(\.0) == [1, 1, 1, 1, 2] && seen.map(\.1) == [1, 2, 3, 4, 1])
    }

    @Test func teardownFailureIsRetainedInTheStoppedSnapshot() throws {
        let engine = try SessionEngine()
        engine.startRunning()
        let close = engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0]
        engine.complete(close, status: CYRINX_STATUS_ERR_INTERNAL)
        #expect(engine.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_TEARDOWN_FAILED.rawValue)
        #expect(engine.complete(close).stale)
    }

    @Test func injectedAllocatorIsUsedOnlyByCreateAndDestroy() throws {
        let counter = AllocationCounter()
        var allocator = counter.allocator
        try withUnsafePointer(to: &allocator) { pointer in
            let engine = try SessionEngine { $0.allocator = pointer }
            let callsAfterCreate = counter.calls
            #expect(counter.live > 0)
            engine.startRunning()
            _ = engine.subscribe()
            engine.step(CYRINX_SESSION_INPUT_STOP)
            #expect(counter.calls == callsAfterCreate, "no allocation after create")
        }
        #expect(counter.live == 0, "destroy with an effect outstanding releases everything")
    }
}

final class AllocationCounter {
    var live = 0
    var calls = 0

    /// An allocator that counts through this object; it must outlive every use.
    var allocator: cyrinx_session_allocator_t {
        cyrinx_session_allocator_t(
            allocate: { context, size in
                let counter = Unmanaged<AllocationCounter>.fromOpaque(context!).takeUnretainedValue()
                counter.live += 1
                counter.calls += 1
                return malloc(size)
            },
            release: { context, pointer in
                let counter = Unmanaged<AllocationCounter>.fromOpaque(context!).takeUnretainedValue()
                counter.live -= 1
                free(pointer)
            },
            context: Unmanaged.passUnretained(self).toOpaque())
    }
}

/// Version 3: the version-2 layout, and each new field just past its bound.
private func versionThreeMutations() -> [(inout cyrinx_session_config_t) -> Void] {
    var mutations: [(inout cyrinx_session_config_t) -> Void] = []
    mutations.append {
        $0.abi_version = 2
        $0.struct_size = CYRINX_SESSION_CONFIG_V2_SIZE
    }
    mutations.append { $0.turn_lease_ticks = 1000 }  // not a whole number of lease units
    mutations.append { $0.turn_lease_ticks = 256 * 256 }  // more than 255 units
    mutations.append { $0.turn_lease_ticks = 3072 }  // no room for a return after a 3200-tick message
    mutations.append { $0.turn_latency_ticks = 0 }
    mutations.append { $0.idle_poll_ticks = 0 }
    mutations.append { $0.link_timeout_ticks = CYRINX_SESSION_MAX_DURATION_TICKS + 1 }
    mutations.append { $0.establish_retry_ticks = 0 }
    mutations.append { $0.control_airtime_ticks = 0 }
    mutations.append { $0.bulk_airtime_ticks = 0 }
    mutations.append { $0.reassembly_timeout_ticks = 0 }
    mutations.append { $0.establish_attempts = 0 }
    mutations.append { $0.establish_attempts = 65 }
    mutations.append { $0.association_flags = 2 }  // speaking up needs short texts
    mutations.append { $0.association_flags = 4 }  // so do bundles
    mutations.append { $0.association_flags = 8 }
    mutations.append { $0.max_message_bytes = 0 }
    mutations.append { $0.max_message_bytes = CYRINX_SESSION_MAX_MESSAGE + 1 }
    mutations.append { $0.outbound_capacity = CYRINX_SESSION_MAX_OUTBOUND + 1 }
    mutations.append { $0.mailbox_capacity = 0 }
    mutations.append { $0.frames_per_turn = 17 }
    mutations.append { $0.max_rounds = 0 }
    // Short texts: both fields or neither, room for a byte, the bearer's longest class, no longer than a frame.
    mutations.append { $0.text_max_bytes = 248 }
    mutations.append { $0.text_airtime_ticks = 1500 }
    for (bytes, airtime) in [(10, 1500), (249, 1500), (248, 0), (248, 20_000)] as [(UInt32, UInt64)] {
        mutations.append {
            $0.text_max_bytes = bytes
            $0.text_airtime_ticks = airtime
        }
    }
    return mutations
}
