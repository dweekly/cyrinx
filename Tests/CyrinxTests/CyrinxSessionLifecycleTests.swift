import CCyrinx
import Testing

private let stopped = CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
private let starting = CYRINX_SESSION_LIFECYCLE_STARTING.rawValue
private let running = CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue
private let stopping = CYRINX_SESSION_LIFECYCLE_STOPPING.rawValue
private let failed = CYRINX_SESSION_LIFECYCLE_FAILED.rawValue

/// C3-17: the transport lifecycle of the C session engine against section 3 of
/// docs/CYRINX_3_SEMANTIC_CONTRACT.md.
@Suite struct CyrinxSessionLifecycleTests {
    @Test func layoutsMatchTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_session_config_t>.size == Int(CYRINX_SESSION_CONFIG_V1_SIZE))
        #expect(MemoryLayout<cyrinx_session_input_t>.size == Int(CYRINX_SESSION_INPUT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_session_step_result_t>.size == Int(CYRINX_SESSION_STEP_RESULT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_session_event_t>.size == Int(CYRINX_SESSION_EVENT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_session_snapshot_t>.size == Int(CYRINX_SESSION_SNAPSHOT_V1_SIZE))
    }

    @Test func neverStartedBaselineIsEpochZeroGenerationZeroAndUnsecured() throws {
        let engine = try SessionEngine()
        let snapshot = engine.snapshot()
        #expect(snapshot.epoch == 0 && snapshot.generation == 0)
        #expect(snapshot.lifecycle == stopped && snapshot.has_active_run == 0)
        #expect(snapshot.security_authentication == 0 && snapshot.security_confidentiality == 0)
        #expect(snapshot.security_peer_identity == 0 && snapshot.security_mechanism == 0)
    }

    @Test func startCreatesEpochOneAtGenerationOneAndRequestsTheBearer() throws {
        let engine = try SessionEngine()
        let start = engine.step(CYRINX_SESSION_INPUT_START)
        #expect(start.status == CYRINX_STATUS_OK && start.applied)
        #expect(start.firstGeneration == 1 && start.lastGeneration == 1 && start.commitCount == 1)
        let open = try #require(start.effects(CYRINX_SESSION_EFFECT_OPEN_BEARER).first)
        #expect(open.epoch == 1 && open.token != 0)
        #expect(start.effects(CYRINX_SESSION_EFFECT_ARM_TIMER).count == 1)
        #expect(engine.snapshot().lifecycle == starting && engine.snapshot().has_active_run == 1)

        let ready = engine.complete(open)
        #expect(ready.firstGeneration == 2 && engine.snapshot().lifecycle == running)
        #expect(ready.effects(CYRINX_SESSION_EFFECT_DISARM_TIMER).count == 1)
    }

    @Test func startJoinsWhileStartingAndIsIdempotentWhileRunning() throws {
        let engine = try SessionEngine()
        let start = engine.step(CYRINX_SESSION_INPUT_START)
        let join = engine.step(CYRINX_SESSION_INPUT_START)
        #expect(join.status == CYRINX_STATUS_OK)
        #expect(join.disposition == CYRINX_SESSION_DISPOSITION_JOINED.rawValue && join.commitCount == 0)
        #expect(join.effects.isEmpty && engine.snapshot().epoch == 1)
        engine.complete(start.effects[0])
        let again = engine.step(CYRINX_SESSION_INPUT_START)
        #expect(again.disposition == CYRINX_SESSION_DISPOSITION_NO_CHANGE.rawValue)
        #expect(engine.snapshot().generation == 2)
    }

    @Test func startWhileStoppingIsRetryableAndNotQueued() throws {
        let engine = try SessionEngine()
        engine.startRunning()
        let stop = engine.step(CYRINX_SESSION_INPUT_STOP)
        let close = try #require(stop.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER).first)
        let start = engine.step(CYRINX_SESSION_INPUT_START)
        #expect(start.status == CYRINX_STATUS_ERR_BUSY && start.effects.isEmpty)
        engine.complete(close)
        #expect(engine.snapshot().lifecycle == stopped && engine.snapshot().epoch == 1)
    }

    @Test func startupFailureIsRetainedUntilCleanupReachesStopped() throws {
        let engine = try SessionEngine()
        let start = engine.step(CYRINX_SESSION_INPUT_START)
        engine.complete(start.effects[0], status: CYRINX_STATUS_ERR_INTERNAL)
        #expect(engine.snapshot().lifecycle == failed)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_STARTUP_FAILED.rawValue)
        let retry = engine.step(CYRINX_SESSION_INPUT_START)
        #expect(retry.status == CYRINX_STATUS_ERR_STATE)
        #expect(retry.reason == CYRINX_SESSION_REASON_STARTUP_FAILED.rawValue)
        let stop = engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(engine.snapshot().lifecycle == stopping)
        engine.complete(stop.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        let snapshot = engine.snapshot()
        #expect(snapshot.lifecycle == stopped && snapshot.has_active_run == 0)
        #expect(snapshot.epoch == 1 && snapshot.generation == 4)
        let restart = engine.step(CYRINX_SESSION_INPUT_START)
        #expect(restart.firstGeneration == 1 && engine.snapshot().epoch == 2)
    }

    @Test func stopBeforeReadyInterruptsStartupAndMakesTheLateOpenResultStale() throws {
        let engine = try SessionEngine()
        let open = engine.step(CYRINX_SESSION_INPUT_START).effects[0]
        let stop = engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(engine.snapshot().lifecycle == stopping)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_STARTUP_INTERRUPTED.rawValue)
        let late = engine.complete(open)
        #expect(late.stale && late.commitCount == 0 && engine.snapshot().lifecycle == stopping)
        engine.complete(stop.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        #expect(engine.snapshot().lifecycle == stopped)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_STARTUP_INTERRUPTED.rawValue)
        #expect(engine.snapshot().stale_results == 1)
    }

    @Test func readyBeforeStopSucceedsAndStopProceedsFromRunning() throws {
        let engine = try SessionEngine()
        engine.startRunning()
        engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(engine.snapshot().lifecycle == stopping)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_STOP_REQUESTED.rawValue)
    }

    @Test func stopIsANoOpWhenStoppedAndJoinsWhileStopping() throws {
        let engine = try SessionEngine()
        let idle = engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(idle.status == CYRINX_STATUS_OK && idle.commitCount == 0 && engine.snapshot().generation == 0)
        engine.startRunning()
        engine.step(CYRINX_SESSION_INPUT_STOP)
        let join = engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(join.disposition == CYRINX_SESSION_DISPOSITION_JOINED.rawValue && join.effects.isEmpty)
    }

    @Test func teardownFailureIsRetainedInTheStoppedSnapshot() throws {
        let engine = try SessionEngine()
        engine.startRunning()
        let close = engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0]
        engine.complete(close, status: CYRINX_STATUS_ERR_INTERNAL)
        #expect(engine.snapshot().lifecycle == stopped)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_TEARDOWN_FAILED.rawValue)
        #expect(engine.complete(close).stale)
    }

    @Test func fatalRouteLossFailsTheTransportAndNonFatalDoesNot() throws {
        let engine = try SessionEngine()
        engine.startRunning()
        let mild = engine.routeLost(fatal: false)
        #expect(mild.commitCount == 0 && engine.snapshot().lifecycle == running)
        engine.routeLost(fatal: true)
        #expect(engine.snapshot().lifecycle == failed)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_TRANSPORT_FATAL.rawValue)
    }
}

/// C3-17: timers, tokens, rejection and the generation reserve.
@Suite struct CyrinxSessionTimingTests {
    @Test func startupTimeoutFiresThroughTheInjectedTimer() throws {
        let engine = try SessionEngine { $0.startup_timeout_ticks = 250 }
        engine.now = 1000
        let open = engine.step(CYRINX_SESSION_INPUT_START).effects[0]
        #expect(engine.timerDeadline == 1250)
        engine.fireTimer()
        #expect(engine.snapshot().lifecycle == failed)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_STARTUP_TIMEOUT.rawValue)
        #expect(engine.complete(open).stale, "the open result lost the race to the timer")
    }

    @Test func openResultWinningTheRaceMakesTheTimerStale() throws {
        let engine = try SessionEngine()
        let open = engine.step(CYRINX_SESSION_INPUT_START).effects[0]
        let token = engine.timerToken
        engine.complete(open)
        engine.now = 10_000
        let late = engine.step(CYRINX_SESSION_INPUT_TIMER_FIRED) { $0.token = token }
        #expect(late.stale && engine.snapshot().lifecycle == running)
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

    @Test func resultsFromAnObsoleteEpochAreStale() throws {
        let engine = try SessionEngine()
        let firstOpen = engine.step(CYRINX_SESSION_INPUT_START).effects[0]
        engine.complete(firstOpen)
        engine.complete(engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        let secondOpen = engine.step(CYRINX_SESSION_INPUT_START).effects[0]
        #expect(secondOpen.epoch == 2)
        #expect(engine.complete(firstOpen).stale)
        var mismatched = secondOpen
        mismatched.epoch = 1
        #expect(engine.complete(mismatched).stale)
        #expect(engine.snapshot().lifecycle == starting)
    }

    @Test func rejectedInputsChangeNothing() throws {
        let engine = try SessionEngine()
        engine.now = 500
        engine.startRunning()
        let before = engine.snapshot()
        engine.now = 499
        let reversed = engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(reversed.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(reversed.reason == CYRINX_SESSION_REASON_TIME_REVERSED.rawValue && reversed.effects.isEmpty)
        engine.now = 500
        let unknown = engine.step(cyrinx_session_input_kind_t(rawValue: 999))
        #expect(unknown.status == CYRINX_STATUS_ERR_UNSUPPORTED)
        var bad = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_STOP)
        bad.struct_size = 8
        #expect(engine.step(bad).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(engine.step(CYRINX_SESSION_INPUT_RESET).status == CYRINX_STATUS_ERR_STATE)
        #expect(sameBytes(before, engine.snapshot()))
    }

    @Test func generationReserveUsesExactlyTheLastThreeGenerationsFromRunning() throws {
        let engine = try SessionEngine { $0.generation_limit = 5 }
        let open = engine.step(CYRINX_SESSION_INPUT_START).effects[0]
        engine.complete(open)  // 1, 2 = limit - 3
        #expect(engine.complete(open).stale, "an input that would not commit keeps its outcome")
        #expect(engine.routeLost(fatal: false).commitCount == 0)
        let cascade = engine.routeLost(fatal: true)
        #expect(cascade.disposition == CYRINX_SESSION_DISPOSITION_EXHAUSTED.rawValue)
        #expect(cascade.commitCount == 2 && cascade.firstGeneration == 3 && cascade.lastGeneration == 4)
        #expect(engine.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPING.rawValue)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_GENERATION_EXHAUSTED.rawValue)
        let close = try #require(cascade.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER).first)
        #expect(
            engine.step(CYRINX_SESSION_INPUT_START).status == CYRINX_STATUS_ERR_BUSY, "bearer still closing")
        let stoppedStep = engine.complete(close)
        #expect(stoppedStep.firstGeneration == 5 && engine.snapshot().lifecycle == stopped)
        #expect(engine.step(CYRINX_SESSION_INPUT_START).firstGeneration == 1)
    }

    @Test func generationReserveFromFailedCommitsStoppingThenStopped() throws {
        let engine = try SessionEngine { $0.generation_limit = 6 }
        engine.startRunning()  // 1, 2
        engine.routeLost(fatal: true)  // 3 = limit - 3, the last ordinary value
        let cascade = engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(cascade.disposition == CYRINX_SESSION_DISPOSITION_EXHAUSTED.rawValue)
        #expect(cascade.commitCount == 1 && cascade.firstGeneration == 4)
        engine.complete(cascade.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        #expect(engine.snapshot().lifecycle == stopped && engine.snapshot().generation == 5)
    }

    @Test func teardownFailureAtTheReserveIsStillRetained() throws {
        let engine = try SessionEngine { $0.generation_limit = 6 }
        engine.startRunning()  // 1, 2
        let stop = engine.step(CYRINX_SESSION_INPUT_STOP)  // 3
        let close = stop.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0]
        let stoppedStep = engine.complete(close, status: CYRINX_STATUS_ERR_INTERNAL)
        #expect(stoppedStep.applied && stoppedStep.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER).isEmpty)
        #expect(engine.snapshot().lifecycle_reason == CYRINX_SESSION_REASON_TEARDOWN_FAILED.rawValue)
    }

    @Test func routeLossForAnEarlierRunIsStale() throws {
        let engine = try SessionEngine()
        engine.startRunning()
        engine.complete(engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        engine.startRunning()
        #expect(engine.routeLost(fatal: true, epoch: 1).stale)
        #expect(engine.snapshot().lifecycle == running)
    }

    @Test func prefixRejectionWritesNoOutput() throws {
        let engine = try SessionEngine()
        var input = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_START)
        input.struct_size = 8
        var result = cyrinx_session_step_result_t()
        result.struct_size = UInt32(MemoryLayout<cyrinx_session_step_result_t>.size)
        result.abi_version = CYRINX_SESSION_ABI_VERSION
        result.handle = 987
        result.reason = 55
        let before = result
        #expect(cyrinx_session_step(engine.context, &input, &result) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(sameBytes(before, result))
        #expect(engine.snapshot().generation == 0)
    }

    @Test func configurationIsValidatedBeforeAnyAllocation() {
        var config = cyrinx_session_config_t()
        cyrinx_session_config_init(&config)
        var context: OpaquePointer?
        var mutations: [(inout cyrinx_session_config_t) -> Void] = []
        mutations.append { $0.event_queue_capacity = 0 }
        mutations.append { $0.event_queue_capacity = CYRINX_SESSION_MAX_EVENT_QUEUE + 1 }
        mutations.append { $0.generation_limit = 3 }
        mutations.append { $0.abi_version = 2 }
        mutations.append { $0.reserved0 = 1 }
        mutations.append { $0.startup_timeout_ticks = 0 }
        for mutate in mutations {
            var copy = config
            mutate(&copy)
            #expect(cyrinx_session_create(&copy, &context) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(context == nil)
        }
    }
}

func sameBytes<T>(_ first: T, _ second: T) -> Bool {
    withUnsafeBytes(of: first) { a in withUnsafeBytes(of: second) { b in a.elementsEqual(b) } }
}
