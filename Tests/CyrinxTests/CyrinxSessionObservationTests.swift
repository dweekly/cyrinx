import CCyrinx
import Foundation
import Testing

/// C3-17: commits, the single observation cursor, sticky overflow and
/// snapshot rebase against section 7 of docs/CYRINX_3_SEMANTIC_CONTRACT.md.
@Suite struct CyrinxSessionObservationTests {
    @Test func subscribeReturnsTheBaselineAndCommitsFollowContiguously() throws {
        let engine = try SessionEngine()
        let (subscribed, baseline) = engine.subscribe()
        let cursor = subscribed.handle
        #expect(subscribed.status == CYRINX_STATUS_OK && cursor != 0)
        #expect(baseline.epoch == 0 && baseline.generation == 0 && baseline.cursor_id == cursor)
        #expect(engine.peek(cursor).0 == CYRINX_STATUS_ERR_NOT_FOUND)
        engine.startRunning()
        let (status, first) = engine.peek(cursor)
        #expect(status == CYRINX_STATUS_OK && first?.epoch == 1 && first?.generation == 1)
        #expect(first?.changes.first?.state == CYRINX_SESSION_LIFECYCLE_STARTING.rawValue)
        engine.acknowledge(cursor, epoch: 1, generation: 1)
        #expect(engine.peek(cursor).1?.generation == 2)
        engine.acknowledge(cursor, epoch: 1, generation: 2)
        #expect(engine.peek(cursor).0 == CYRINX_STATUS_ERR_NOT_FOUND)
    }

    @Test func onlyOneLiveCursorAndAnIdleCursorNeverExpires() throws {
        let engine = try SessionEngine { $0.cursor_lease_ticks = 100 }
        let first = engine.subscribe().0.handle
        #expect(engine.subscribe().0.status == CYRINX_STATUS_ERR_BUSY)
        engine.now = 10_000
        #expect(engine.subscribe().0.status == CYRINX_STATUS_ERR_BUSY, "nothing to acknowledge, no lease")
        #expect(engine.snapshot().cursor_id == first && engine.snapshot().observation_lost == 0)
    }

    @Test func aLaggingCursorExpiresAndCannotRenewItself() throws {
        let engine = try SessionEngine { $0.cursor_lease_ticks = 100 }
        let first = engine.subscribe().0.handle
        engine.startRunning()  // commits at tick 0 start the lease
        engine.now = 101
        let late = engine.acknowledge(first, epoch: 1, generation: 1)
        #expect(late.status == CYRINX_STATUS_ERR_STATE)
        let replacement = engine.subscribe().0
        #expect(replacement.status == CYRINX_STATUS_OK && replacement.handle != first)
        #expect(engine.peek(first).0 == CYRINX_STATUS_ERR_STATE)
        #expect(engine.snapshot().observation_lost == 1)
    }

    @Test func aLaggingCursorGetsATimerWakeAndResetLeavesACleanBaseline() throws {
        let engine = try SessionEngine { $0.cursor_lease_ticks = 100 }
        _ = engine.subscribe()
        engine.startRunning()
        #expect(engine.timerDeadline == 100, "the lease deadline is the earliest wake")
        engine.complete(engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        engine.now = 100
        #expect(engine.step(CYRINX_SESSION_INPUT_RESET).status == CYRINX_STATUS_OK)
        #expect(engine.snapshot().cursor_id == 0 && engine.snapshot().observation_lost == 0)
    }

    @Test func acknowledgementIsMonotonicAndCannotRunAhead() throws {
        let engine = try SessionEngine()
        let cursor = engine.subscribe().0.handle
        engine.startRunning()
        let ahead = engine.acknowledge(cursor, epoch: 1, generation: 3)
        #expect(ahead.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(ahead.reason == CYRINX_SESSION_REASON_ACK_UNKNOWN.rawValue)
        engine.acknowledge(cursor, epoch: 1, generation: 2)
        let backward = engine.acknowledge(cursor, epoch: 1, generation: 1)
        #expect(backward.status == CYRINX_STATUS_OK && engine.snapshot().cursor_ack_generation == 2)
        #expect(engine.acknowledge(cursor + 1, epoch: 1, generation: 2).status == CYRINX_STATUS_ERR_STATE)
    }

    @Test func overflowIsStickyUntilASuccessfulRebase() throws {
        let engine = try SessionEngine { $0.event_queue_capacity = 2 }
        let cursor = engine.subscribe().0.handle
        engine.startRunning()  // 1, 2
        engine.routeLost(fatal: true)  // 3 is dropped
        #expect(engine.snapshot().cursor_overflow == 1 && engine.snapshot().events_dropped == 1)
        engine.acknowledge(cursor, epoch: 1, generation: 2)
        #expect(engine.peek(cursor).0 == CYRINX_STATUS_ERR_STATE, "the gap is reported, not skipped")
        engine.step(CYRINX_SESSION_INPUT_STOP)  // 4 is dropped too
        #expect(engine.snapshot().events_dropped == 2)

        let failedRebase = engine.rebase(cursor + 7).0
        #expect(failedRebase.status == CYRINX_STATUS_ERR_STATE)
        #expect(engine.snapshot().cursor_overflow == 1 && engine.snapshot().cursor_ack_generation == 2)

        let (rebased, snapshot) = engine.rebase(cursor)
        #expect(rebased.status == CYRINX_STATUS_OK && snapshot.generation == 4)
        #expect(snapshot.lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPING.rawValue)
        #expect(snapshot.cursor_overflow == 0 && snapshot.cursor_ack_generation == 4)
        #expect(engine.peek(cursor).0 == CYRINX_STATUS_ERR_NOT_FOUND)
        engine.now += 1
        engine.step(CYRINX_SESSION_INPUT_EFFECT_RESULT)  // stale, no commit
        #expect(engine.peek(cursor).0 == CYRINX_STATUS_ERR_NOT_FOUND)
    }

    @Test func releasedCursorStopsRetainingAndResetNeedsNoCursor() throws {
        let engine = try SessionEngine()
        let cursor = engine.subscribe().0.handle
        #expect(engine.step(CYRINX_SESSION_INPUT_RESET).status == CYRINX_STATUS_ERR_BUSY)
        engine.step(CYRINX_SESSION_INPUT_RELEASE_CURSOR) { $0.handle = cursor }
        engine.startRunning()
        #expect(engine.peek(cursor).0 == CYRINX_STATUS_ERR_STATE)
        #expect(engine.snapshot().cursor_id == 0 && engine.snapshot().events_dropped == 0)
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
            engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        }
        #expect(seen.map(\.0) == [1, 1, 1, 1, 2] && seen.map(\.1) == [1, 2, 3, 4, 1])
    }

    @Test func acknowledgementMustNameARetainedCommitAcrossEpochs() throws {
        let engine = try SessionEngine()
        let cursor = engine.subscribe().0.handle
        engine.startRunning()
        engine.complete(engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        engine.step(CYRINX_SESSION_INPUT_START)  // epoch 2 generation 1
        let phantom = engine.acknowledge(cursor, epoch: 1, generation: 99)
        #expect(phantom.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(engine.peek(cursor).1?.generation == 1 && engine.snapshot().cursor_ack_generation == 0)
        #expect(engine.acknowledge(cursor, epoch: 1, generation: 4).status == CYRINX_STATUS_OK)
        #expect(engine.peek(cursor).1?.epoch == 2)
    }

    @Test func aRebaseAfterTwoUnseenRunsReportsHowEachEnded() throws {
        let engine = try SessionEngine()
        let cursor = engine.subscribe().0.handle
        for closeStatus in [CYRINX_STATUS_ERR_INTERNAL, CYRINX_STATUS_OK] {
            engine.startRunning()
            engine.complete(
                engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0],
                status: closeStatus)
        }
        let (rebased, snapshot) = engine.rebase(cursor)
        let runs = runRecords(snapshot)
        #expect(rebased.status == CYRINX_STATUS_OK && runs.map(\.epoch) == [1, 2])
        #expect(runs[0].end_reason == CYRINX_SESSION_REASON_TEARDOWN_FAILED.rawValue)
        #expect(runs[0].end_status == CYRINX_STATUS_ERR_INTERNAL && runs[1].end_status == CYRINX_STATUS_OK)
        #expect(runRecords(engine.snapshot()).map(\.epoch) == [2], "delivered records are released")
    }

    @Test func startupOutcomeAndHostStatusSurviveInTheRunRecord() throws {
        let engine = try SessionEngine()
        let cursor = engine.subscribe().0.handle
        let open = engine.step(CYRINX_SESSION_INPUT_START).effects[0]
        engine.complete(open, status: CYRINX_STATUS_ERR_TIMEOUT)
        #expect(engine.snapshot().lifecycle_status == CYRINX_STATUS_ERR_TIMEOUT)
        #expect(
            engine.step(CYRINX_SESSION_INPUT_START).value
                == UInt64(UInt32(bitPattern: CYRINX_STATUS_ERR_TIMEOUT)))
        engine.complete(engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        engine.startRunning()
        engine.complete(engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        let runs = runRecords(engine.rebase(cursor).1)
        #expect(runs[0].start_reason == CYRINX_SESSION_REASON_STARTUP_FAILED.rawValue)
        #expect(runs[0].start_status == CYRINX_STATUS_ERR_TIMEOUT)
        #expect(runs[1].start_reason == CYRINX_SESSION_REASON_NONE.rawValue && runs[1].start_status == 0)
    }

    @Test func restartRearmsTheTimerKeepsTheFailureStatusAndPrunesSeenRuns() throws {
        let engine = try SessionEngine { $0.cursor_lease_ticks = 100 }
        _ = engine.subscribe()
        engine.complete(
            engine.step(CYRINX_SESSION_INPUT_START).effects[0], status: CYRINX_STATUS_ERR_INTERNAL)
        engine.complete(engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        #expect(engine.snapshot().lifecycle_status == CYRINX_STATUS_ERR_INTERNAL)
        #expect(
            engine.step(CYRINX_SESSION_INPUT_START).effects(CYRINX_SESSION_EFFECT_ARM_TIMER).first?.epoch == 2
        )
        let unobserved = try SessionEngine()
        for _ in 0..<2 {
            unobserved.startRunning()
            unobserved.complete(
                unobserved.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        }
        #expect(runRecords(unobserved.snapshot()).map(\.epoch) == [2])
        let lagging = try SessionEngine { $0.cursor_lease_ticks = 10 }
        _ = lagging.subscribe()
        for _ in 0..<2 {
            lagging.startRunning()
            lagging.complete(
                lagging.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        }
        lagging.now = 10
        #expect(runRecords(lagging.subscribe().1).map(\.epoch) == [2], "records go with the expired cursor")
    }

    @Test func startWaitsWhileUnseenRunRecordsAreFull() throws {
        let engine = try SessionEngine { $0.cursor_lease_ticks = 100 }
        _ = engine.subscribe()
        for _ in 0..<Int(CYRINX_SESSION_MAX_RUN_RECORDS) {
            engine.startRunning()
            engine.complete(
                engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0])
        }
        let refused = engine.step(CYRINX_SESSION_INPUT_START)
        #expect(refused.status == CYRINX_STATUS_ERR_BUSY)
        #expect(refused.reason == CYRINX_SESSION_REASON_HISTORY_FULL.rawValue)
        engine.now = 100  // the lagging cursor's lease runs out
        #expect(engine.step(CYRINX_SESSION_INPUT_START).status == CYRINX_STATUS_OK)
        #expect(engine.snapshot().observation_lost == 1 && engine.snapshot().cursor_id == 0)
    }
}
