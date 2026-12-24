import CCyrinx
import Foundation
import Testing

/// One step of the C session engine as Swift values.
struct SessionStep {
    var status: Int32
    var reason: UInt32
    var disposition: UInt32
    var firstGeneration: UInt64
    var lastGeneration: UInt64
    var commitCount: UInt32
    var handle: UInt64
    var value: UInt64
    var effects: [cyrinx_session_effect_t]

    func effects(_ kind: cyrinx_session_effect_kind_t) -> [cyrinx_session_effect_t] {
        effects.filter { $0.kind == kind.rawValue }
    }

    var applied: Bool { disposition == CYRINX_SESSION_DISPOSITION_APPLIED.rawValue }
    var stale: Bool { disposition == CYRINX_SESSION_DISPOSITION_DISCARDED_STALE.rawValue }
}

/// Owns one engine context and drives it with a virtual tick counter. Records
/// every step's raw output bytes so two runs can be compared byte for byte.
final class SessionEngine {
    let context: OpaquePointer
    var now: UInt64 = 0
    private(set) var trace: [UInt8] = []
    /// The newest armed timer, as the host would hold it.
    private(set) var timerToken: UInt64 = 0
    private(set) var timerDeadline: UInt64 = 0

    init(configure: (inout cyrinx_session_config_t) -> Void = { _ in }) throws {
        var config = cyrinx_session_config_t()
        cyrinx_session_config_init_v3(&config)
        config.random_seed = 0x5EED_0001
        configure(&config)
        var context: OpaquePointer?
        let status = cyrinx_session_create(&config, &context)
        guard status == CYRINX_STATUS_OK, let context else {
            throw SessionEngineError.create(status)
        }
        self.context = context
    }

    deinit { cyrinx_session_destroy(context) }

    static func emptyInput(_ kind: cyrinx_session_input_kind_t) -> cyrinx_session_input_t {
        var input = cyrinx_session_input_t()
        input.struct_size = UInt32(MemoryLayout<cyrinx_session_input_t>.size)
        input.abi_version = CYRINX_SESSION_ABI_VERSION
        input.kind = kind.rawValue
        return input
    }

    @discardableResult
    func step(_ kind: cyrinx_session_input_kind_t, edit: (inout cyrinx_session_input_t) -> Void = { _ in })
        -> SessionStep
    {
        var input = Self.emptyInput(kind)
        input.now = now
        edit(&input)
        return step(input)
    }

    @discardableResult
    func step(_ input: cyrinx_session_input_t) -> SessionStep {
        var input = input
        var result = cyrinx_session_step_result_t()
        result.struct_size = UInt32(MemoryLayout<cyrinx_session_step_result_t>.size)
        result.abi_version = CYRINX_SESSION_ABI_VERSION
        let status = cyrinx_session_step(context, &input, &result)
        withUnsafeBytes(of: &result) { trace.append(contentsOf: $0) }
        let effects = withUnsafeBytes(of: result.effects) { raw in
            Array(raw.bindMemory(to: cyrinx_session_effect_t.self).prefix(Int(result.effect_count)))
        }
        for effect in effects {
            if effect.kind == CYRINX_SESSION_EFFECT_ARM_TIMER.rawValue {
                timerToken = effect.token
                timerDeadline = effect.deadline
            } else if effect.kind == CYRINX_SESSION_EFFECT_DISARM_TIMER.rawValue {
                timerToken = 0
                timerDeadline = 0
            }
        }
        return SessionStep(
            status: status, reason: result.reason, disposition: result.disposition,
            firstGeneration: result.first_generation, lastGeneration: result.last_generation,
            commitCount: result.commit_count, handle: result.handle, value: result.value, effects: effects)
    }

    /// Report the outcome of an effect the engine requested.
    @discardableResult
    func complete(_ effect: cyrinx_session_effect_t, status: Int32 = CYRINX_STATUS_OK) -> SessionStep {
        step(CYRINX_SESSION_INPUT_EFFECT_RESULT) {
            $0.epoch = effect.epoch
            $0.token = effect.token
            $0.status = status
        }
    }

    /// Advance virtual time to the armed deadline and fire the timer.
    @discardableResult
    func fireTimer() -> SessionStep {
        now = max(now, timerDeadline)
        let token = timerToken
        (timerToken, timerDeadline) = (0, 0)  // one-shot: consumed by this firing
        return step(CYRINX_SESSION_INPUT_TIMER_FIRED) { $0.token = token }
    }

    func snapshot() -> cyrinx_session_snapshot_t {
        var snapshot = Self.emptySnapshot()
        _ = cyrinx_session_snapshot(context, &snapshot)
        return snapshot
    }

    static func emptySnapshot() -> cyrinx_session_snapshot_t {
        var snapshot = cyrinx_session_snapshot_t()
        snapshot.struct_size = UInt32(MemoryLayout<cyrinx_session_snapshot_t>.size)
        snapshot.abi_version = CYRINX_SESSION_ABI_VERSION
        return snapshot
    }

    /// SUBSCRIBE: returns the step (handle = cursor) and the baseline snapshot.
    func subscribe() -> (SessionStep, cyrinx_session_snapshot_t) {
        observe(CYRINX_SESSION_INPUT_SUBSCRIBE, cursor: 0)
    }

    func rebase(_ cursor: UInt64) -> (SessionStep, cyrinx_session_snapshot_t) {
        observe(CYRINX_SESSION_INPUT_REBASE, cursor: cursor)
    }

    private func observe(_ kind: cyrinx_session_input_kind_t, cursor: UInt64)
        -> (SessionStep, cyrinx_session_snapshot_t)
    {
        var snapshot = Self.emptySnapshot()
        let outcome = withUnsafeMutablePointer(to: &snapshot) { pointer in
            step(kind) {
                $0.handle = cursor
                $0.output = UnsafeMutableRawPointer(pointer)
            }
        }
        if outcome.status == CYRINX_STATUS_OK {
            withUnsafeBytes(of: &snapshot) { trace.append(contentsOf: $0) }
        }
        return (outcome, snapshot)
    }

    @discardableResult
    func acknowledge(_ cursor: UInt64, epoch: UInt64, generation: UInt64) -> SessionStep {
        step(CYRINX_SESSION_INPUT_ACKNOWLEDGE) {
            $0.handle = cursor
            $0.epoch = epoch
            $0.value = generation
        }
    }

    /// The oldest unacknowledged commit for the cursor, or the status.
    func peek(_ cursor: UInt64) -> (Int32, SessionCommit?) {
        var event = cyrinx_session_event_t()
        event.struct_size = UInt32(MemoryLayout<cyrinx_session_event_t>.size)
        event.abi_version = CYRINX_SESSION_ABI_VERSION
        let status = cyrinx_session_peek_event(context, cursor, &event)
        guard status == CYRINX_STATUS_OK else { return (status, nil) }
        return (status, SessionCommit(event))
    }

    /// Report a route loss for the current run's bearer (or another epoch's).
    @discardableResult
    func routeLost(fatal: Bool, epoch: UInt64? = nil) -> SessionStep {
        let target = epoch ?? snapshot().epoch
        return step(CYRINX_SESSION_INPUT_ROUTE_LOST) {
            $0.epoch = target
            $0.arg0 = fatal ? 1 : 0
        }
    }

    /// Start and open the bearer, leaving the engine running.
    func startRunning() {
        let start = step(CYRINX_SESSION_INPUT_START)
        if let open = start.effects(CYRINX_SESSION_EFFECT_OPEN_BEARER).first {
            complete(open)
        }
    }
}

func runRecords(_ snapshot: cyrinx_session_snapshot_t) -> [cyrinx_session_run_record_t] {
    withUnsafeBytes(of: snapshot.run_records) { raw in
        Array(raw.bindMemory(to: cyrinx_session_run_record_t.self).prefix(Int(snapshot.run_record_count)))
    }
}

enum SessionEngineError: Error {
    case create(Int32)
}

/// One commit (event envelope) as Swift values.
struct SessionCommit {
    var epoch: UInt64
    var generation: UInt64
    var tick: UInt64
    var changes: [cyrinx_session_change_t]

    init(_ event: cyrinx_session_event_t) {
        epoch = event.epoch
        generation = event.generation
        tick = event.tick
        changes = withUnsafeBytes(of: event.changes) { raw in
            Array(raw.bindMemory(to: cyrinx_session_change_t.self).prefix(Int(event.change_count)))
        }
    }
}

/// Deterministic generator for test schedules (SplitMix64), independent of
/// the engine's own generator.
struct TestRandom {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ bound: UInt64) -> UInt64 { bound == 0 ? 0 : next() % bound }
}

extension Tag {
    /// Runs over hundreds or thousands of seeds. `CYRINX_TEST_SEED_LIMIT`
    /// caps their seed count (scripts/test-sanitizers.sh sets it).
    @Tag static var manySeeds: Self
}

private let testSeedLimit: UInt64? =
    ProcessInfo.processInfo.environment["CYRINX_TEST_SEED_LIMIT"].flatMap(UInt64.init)

/// The seeds a many-seed test runs: 1...full, or fewer when the environment
/// caps them (the sanitizer script does, and says so).
func testSeeds(_ full: UInt64) -> ClosedRange<UInt64> {
    1...max(1, min(full, testSeedLimit ?? full))
}

/// The cases of a test that repeats one long computation, such as a whole simulated exchange, for
/// inputs that take the same path through the code. A sanitizer looks at that path, not at the
/// results, so while seeds are capped such a test runs only the `reduced` cases. `swift test`
/// runs them all, and so does a cap of 1,000 or more.
func testCases<Case>(_ all: [Case], reduced: (Case) -> Bool) -> [Case] {
    guard let testSeedLimit, testSeedLimit < 1_000 else { return all }
    return all.filter(reduced)
}
