import CCyrinx
import Testing

/// The lifecycle edges of section 3 of the semantic contract. Every other
/// change of lifecycle state is invalid.
private let allowedLifecycleEdges: Set<[UInt32]> = {
    let stopped = CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
    let starting = CYRINX_SESSION_LIFECYCLE_STARTING.rawValue
    let running = CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue
    let stopping = CYRINX_SESSION_LIFECYCLE_STOPPING.rawValue
    let failed = CYRINX_SESSION_LIFECYCLE_FAILED.rawValue
    var edges = Set<[UInt32]>()
    edges.insert([stopped, starting])
    edges.insert([starting, running])
    edges.insert([starting, stopping])
    edges.insert([starting, failed])
    edges.insert([running, stopping])
    edges.insert([running, failed])
    edges.insert([stopping, stopped])
    edges.insert([failed, stopping])
    return edges
}()

/// A facade's projection of the engine, rebuilt only from commits and
/// rebase snapshots, as section 7.4 prescribes.
private struct FacadeModel {
    var epoch: UInt64 = 0
    var generation: UInt64 = 0
    var lifecycle = CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
    var reason: UInt32 = 0
    var status: Int32 = 0
    var violations: [String] = []

    mutating func install(_ snapshot: cyrinx_session_snapshot_t) {
        epoch = snapshot.epoch
        generation = snapshot.generation
        lifecycle = snapshot.lifecycle
        reason = snapshot.lifecycle_reason
        status = snapshot.lifecycle_status
    }

    mutating func apply(_ commit: SessionCommit) {
        if commit.epoch != epoch || commit.generation != generation + 1 {
            violations.append(
                "non-contiguous commit \(commit.epoch).\(commit.generation) after \(epoch).\(generation)")
        }
        epoch = commit.epoch
        generation = commit.generation
        for change in commit.changes where change.kind == CYRINX_SESSION_CHANGE_LIFECYCLE.rawValue {
            if !allowedLifecycleEdges.contains([lifecycle, change.state]) {
                violations.append("invalid lifecycle edge \(lifecycle) -> \(change.state)")
            }
            lifecycle = change.state
            reason = change.reason
            status = Int32(bitPattern: UInt32(truncatingIfNeeded: change.value))
        }
    }
}

/// Drives one engine with a seeded random schedule of every lifecycle input,
/// valid or not, with a slow facade that sometimes overflows and rebases.
private struct LifecycleWalk {
    let engine: SessionEngine
    var random: TestRandom
    var model = FacadeModel()
    var cursor: UInt64 = 0
    var issued: [cyrinx_session_effect_t] = []
    var staleTimerToken: UInt64 = 0
    var epochRebases = 0
    var resubscriptions = 0

    init(seed: UInt64, queueCapacity: UInt32) throws {
        engine = try SessionEngine {
            $0.event_queue_capacity = queueCapacity
            $0.startup_timeout_ticks = 40
        }
        random = TestRandom(state: seed)
        let (step, baseline) = engine.subscribe()
        cursor = step.handle
        model.install(baseline)
    }

    mutating func run(steps: Int) {
        for _ in 0..<steps {
            let before = engine.snapshot()
            let outcome = act()
            let after = engine.snapshot()
            // Every one-commit step's lifecycle change is a contract edge, even
            // when the facade later misses that commit to overflow.
            if outcome.commitCount == 1 && before.lifecycle != after.lifecycle
                && !allowedLifecycleEdges.contains([before.lifecycle, after.lifecycle])
            {
                model.violations.append("step took edge \(before.lifecycle) -> \(after.lifecycle)")
            }
            if outcome.status != CYRINX_STATUS_OK {
                if !outcome.effects.isEmpty || !sameBytes(before, engine.snapshot()) {
                    model.violations.append("rejected input changed state")
                }
            }
            issued.append(contentsOf: outcome.effects)
            if random.below(3) != 0 { drain() }
        }
        drain()
        let snapshot = engine.snapshot()
        if model.epoch != snapshot.epoch || model.generation != snapshot.generation
            || model.lifecycle != snapshot.lifecycle || model.reason != snapshot.lifecycle_reason
            || model.status != snapshot.lifecycle_status
        {
            model.violations.append("facade projection differs from the snapshot")
        }
    }

    private func newest(_ kind: cyrinx_session_effect_kind_t) -> cyrinx_session_effect_t? {
        issued.last { $0.kind == kind.rawValue }
    }

    private mutating func act() -> SessionStep {
        engine.now += random.below(15)
        let choice = random.below(12)
        let commands = [CYRINX_SESSION_INPUT_START, CYRINX_SESSION_INPUT_STOP, CYRINX_SESSION_INPUT_RESET]
        if choice < 3 { return engine.step(commands[Int(choice)]) }
        if choice < 8, let effect = pickEffect(choice) {
            let status = choice < 7 && random.below(4) == 0 ? CYRINX_STATUS_ERR_INTERNAL : CYRINX_STATUS_OK
            return engine.complete(effect, status: status)
        }
        switch choice {
        case 8:
            staleTimerToken = engine.timerToken
            return engine.fireTimer()
        case 9:
            let token = staleTimerToken
            return engine.step(CYRINX_SESSION_INPUT_TIMER_FIRED) { $0.token = token }
        case 10: return engine.routeLost(fatal: true, epoch: random.below(4) == 0 ? 1 : nil)
        default: return engine.routeLost(fatal: false)
        }
    }

    /// 3-4: the newest open, 5-6: the newest close, 7: any effect ever issued.
    private mutating func pickEffect(_ choice: UInt64) -> cyrinx_session_effect_t? {
        switch choice {
        case 3, 4: return newest(CYRINX_SESSION_EFFECT_OPEN_BEARER)
        case 5, 6: return newest(CYRINX_SESSION_EFFECT_CLOSE_BEARER)
        default: return issued.isEmpty ? nil : issued[Int(random.below(UInt64(issued.count)))]
        }
    }

    /// Rebase, or, when the cursor was invalidated, subscribe afresh.
    /// Returns false (and records a violation) when neither works.
    private mutating func recover() -> Bool {
        var (step, snapshot) = engine.rebase(cursor)
        if step.status != CYRINX_STATUS_OK {
            (step, snapshot) = engine.subscribe()
            cursor = step.handle
            resubscriptions += 1
        }
        guard step.status == CYRINX_STATUS_OK else {
            model.violations.append("recovery failed")
            return false
        }
        model.install(snapshot)
        return true
    }

    private mutating func drain() {
        while true {
            let (status, commit) = engine.peek(cursor)
            switch status {
            case CYRINX_STATUS_ERR_NOT_FOUND:
                return
            case CYRINX_STATUS_ERR_STATE:
                let snapshot = engine.snapshot()
                if snapshot.cursor_id == cursor && snapshot.cursor_overflow == 0 {
                    model.violations.append("gap reported for a live cursor without overflow")
                    return
                }
                guard recover() else { return }
            case CYRINX_STATUS_OK:
                guard let commit, consume(commit) else { return }
            default:
                model.violations.append("unexpected peek status \(status)")
                return
            }
        }
    }

    /// Apply one commit and acknowledge it, or rebase on an epoch change.
    /// Returns false when draining must stop.
    private mutating func consume(_ commit: SessionCommit) -> Bool {
        if commit.epoch != model.epoch {
            // Deltas never cross an epoch boundary (contract section 7.4).
            if model.epoch != 0 { epochRebases += 1 }
            // The facade does not apply this delta, but it is still checked: a
            // new epoch opens at generation 1 with stopped -> starting.
            let opens = commit.changes.first { $0.kind == CYRINX_SESSION_CHANGE_LIFECYCLE.rawValue }
            if commit.generation != 1 || opens?.state != CYRINX_SESSION_LIFECYCLE_STARTING.rawValue {
                model.violations.append("epoch \(commit.epoch) opened without starting at generation 1")
            }
            return recover()
        }
        model.apply(commit)
        let acknowledged = engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        guard acknowledged.status == CYRINX_STATUS_OK else {
            model.violations.append("acknowledgement refused")
            return false
        }
        return true
    }
}

/// C3-17: seeded random walks over every lifecycle input check the contract's
/// invariants at every step, and that a given seed yields identical bytes.
@Suite struct CyrinxSessionWalkTests {
    @Test(.tags(.manySeeds), arguments: [UInt32(1), 3, 32])
    func randomWalksOnlyTakeContractEdgesAndTheFacadeMatchesTheSnapshot(queueCapacity: UInt32) throws {
        var epochRebases = 0
        let seeds = testSeeds(300)
        for seed in seeds {
            var walk = try LifecycleWalk(seed: seed &* 7919, queueCapacity: queueCapacity)
            walk.run(steps: 80)
            #expect(walk.model.violations.isEmpty, "seed \(seed): \(walk.model.violations.prefix(3))")
            epochRebases += walk.epochRebases
        }
        #expect(epochRebases > seeds.count / 3, "restarts are recovered through rebase, not deltas")
    }

    @Test func aSeedProducesByteIdenticalTracesAndADifferentSeedDoesNot() throws {
        var first = try LifecycleWalk(seed: 42, queueCapacity: 4)
        var second = try LifecycleWalk(seed: 42, queueCapacity: 4)
        var other = try LifecycleWalk(seed: 43, queueCapacity: 4)
        first.run(steps: 200)
        second.run(steps: 200)
        other.run(steps: 200)
        #expect(first.engine.trace == second.engine.trace)
        #expect(first.engine.trace != other.engine.trace)
        #expect(C3Support.sha256Hex(first.engine.trace) == C3Support.sha256Hex(second.engine.trace))
    }
}
