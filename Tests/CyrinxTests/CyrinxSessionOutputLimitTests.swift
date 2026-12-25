import CCyrinx
import Foundation
import Testing

/// The per-step ceilings (CYRINX_SESSION_MAX_EFFECTS, _CHANGES) are designed
/// never to be reached; where the engine used to call abort() there, a step
/// that reaches one now fails the run with INTERNAL_LIMIT, withdraws its
/// incomplete effects and leaves a clean teardown (#220). The test hook
/// lowers a ceiling so each path can be reached.
@Suite struct CyrinxSessionOutputLimitTests {
    private let limit = CYRINX_SESSION_REASON_INTERNAL_LIMIT.rawValue

    private func expectFailedThenStops(_ engine: SessionEngine) throws {
        let failed = engine.snapshot()
        #expect(failed.lifecycle == CYRINX_SESSION_LIFECYCLE_FAILED.rawValue)
        #expect(failed.lifecycle_reason == limit)
        #expect(failed.lifecycle_status == CYRINX_STATUS_ERR_INTERNAL)
        let stop = engine.step(CYRINX_SESSION_INPUT_STOP)
        let close = try #require(stop.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER).first)
        engine.complete(close)
        #expect(engine.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue)
        #expect(runRecords(engine.snapshot()).last?.end_reason == limit)
    }

    /// Entering running commits two changes (the lifecycle and the local
    /// identity); with one allowed per commit the step fails the run.
    @Test func aCommitOverTheChangeCeilingFailsTheRunInsteadOfAborting() throws {
        let engine = try SessionEngine()
        #expect(cyrinx_session_set_output_limits(engine.context, 0, 1) == CYRINX_STATUS_OK)
        let (cursor, _) = engine.subscribe()
        let open = engine.step(CYRINX_SESSION_INPUT_START).effects(CYRINX_SESSION_EFFECT_OPEN_BEARER)[0]
        let opened = engine.complete(open)
        #expect(opened.status == CYRINX_STATUS_OK && opened.reason == limit)
        #expect(opened.effects(CYRINX_SESSION_EFFECT_TX_CONTROL).isEmpty)
        // The observer sees starting, never a half-written running commit,
        // and is told to rebase; the rebase shows the failure.
        var states: [UInt32] = []
        while case (CYRINX_STATUS_OK, let commit?) = engine.peek(cursor.handle) {
            states += commit.changes.filter { $0.kind == CYRINX_SESSION_CHANGE_LIFECYCLE.rawValue }.map(
                \.state)
            engine.acknowledge(cursor.handle, epoch: commit.epoch, generation: commit.generation)
        }
        #expect(states == [CYRINX_SESSION_LIFECYCLE_STARTING.rawValue])
        #expect(engine.peek(cursor.handle).0 == CYRINX_STATUS_ERR_STATE)
        let (rebased, view) = engine.rebase(cursor.handle)
        #expect(rebased.status == CYRINX_STATUS_OK && view.lifecycle_reason == limit)
        try expectFailedThenStops(engine)
    }

    /// A step that had already failed the run (a fatal route loss with a
    /// live connection: two changes) and then lost its commit retains the
    /// limit as the run's reason, matching the step.
    @Test func aLostFailureCommitRetainsTheLimitAsTheReason() throws {
        let pair = try HandPair()
        pair.activeInitiator()
        #expect(cyrinx_session_set_output_limits(pair.engine.context, 0, 1) == CYRINX_STATUS_OK)
        let lost = pair.engine.routeLost(fatal: true)
        #expect(lost.status == CYRINX_STATUS_OK && lost.reason == limit)
        try expectFailedThenStops(pair.engine)
    }

    /// START asks for the bearer and arms the startup timer: two effects.
    /// With one allowed, the step fails the run and withdraws both.
    @Test func aStepOverTheEffectCeilingFailsTheRunInsteadOfAborting() throws {
        let engine = try SessionEngine()
        #expect(cyrinx_session_set_output_limits(engine.context, 1, 0) == CYRINX_STATUS_OK)
        let start = engine.step(CYRINX_SESSION_INPUT_START)
        #expect(start.status == CYRINX_STATUS_OK && start.reason == limit)
        #expect(start.effects(CYRINX_SESSION_EFFECT_OPEN_BEARER).isEmpty)
        try expectFailedThenStops(engine)
    }

    /// Stopping a live connection commits two changes. Losing them must not lose the bearer's close.
    @Test func aStopOverTheChangeCeilingStillClosesTheBearerOnce() throws {
        let pair = try HandPair()
        pair.activeInitiator()
        #expect(cyrinx_session_set_output_limits(pair.engine.context, 0, 1) == CYRINX_STATUS_OK)
        let stop = pair.engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(stop.status == CYRINX_STATUS_OK && stop.reason == limit)
        #expect(pair.engine.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPING.rawValue)
        let closes = stop.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)
        try #require(closes.count == 1)
        pair.engine.complete(closes[0])
        #expect(pair.engine.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue)
    }

    @Test func theLimitsHookAcceptsOnlyTheDesignedRange() throws {
        let engine = try SessionEngine()
        #expect(cyrinx_session_set_output_limits(engine.context, 17, 0) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_session_set_output_limits(engine.context, 0, 65) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_session_set_output_limits(nil, 1, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_session_set_output_limits(engine.context, 16, 64) == CYRINX_STATUS_OK)
        engine.startRunning()
        #expect(engine.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue)
    }
}
