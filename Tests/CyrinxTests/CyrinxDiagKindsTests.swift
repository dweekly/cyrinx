import CCyrinx
import CRealtimeProbe
import Foundation
import Testing

/// The modem, transmitter, session, control and route record kinds (C3-26): names, the batch
/// mask bound, argument and text rules, and the no-allocation producer path. Every kind's round
/// trip is in CyrinxDiagRecordTests.everyKindRoundTrips through DiagFixture.
@Suite struct CyrinxDiagKindsTests {
    @Test func kindNamesAndVersions() {
        var names = ["profile", "batch", "tx_event", "tx_snapshot"]
        names += ["session_step", "session_commit", "control", "route"]
        for (offset, name) in names.enumerated() {
            let kind = CYRINX_DIAG_KIND_PROFILE + UInt32(offset)
            #expect(cyrinx_diag_kind_name(kind).map { String(cString: $0) } == name)
            #expect(cyrinx_diag_kind_schema_version(kind) == 1)
        }
        #expect(CYRINX_DIAG_KIND_ROUTE == 9)
    }

    @Test func batchMaskBeyondItsBoundIsMarkedTruncated() throws {
        let recorder = try Diag.Recorder()
        var result = DiagFixture.batchResult()
        let mask = (0..<600).map { UInt8($0 % 3 == 0 ? 1 : 0) }
        let status = cyrinx_diag_record_batch(
            recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, CYRINX_DIAG_BATCH_DECODE, CYRINX_STATUS_OK, &result,
            mask,
            mask.count, nil, 0)
        #expect(status == CYRINX_STATUS_OK)
        let bytes = try recorder.drainAll()
        let records = try Diag.records(bytes)
        var decoded = Diag.prefixed(
            cyrinx_diag_batch_record_t(), size: CYRINX_DIAG_BATCH_RECORD_V1_SIZE,
            version: CYRINX_DIAG_BATCH_RECORD_ABI_VERSION)
        try #require(Diag.decode(bytes, records[0], into: &decoded) == CYRINX_STATUS_OK)
        #expect(decoded.mask_bits == CYRINX_DIAG_MAX_MASK_BITS && decoded.mask_truncated == 1)
        #expect(decoded.mask_length == 64 && decoded.payload_hashed == 0 && decoded.payload_bytes == 0)
        let packed = Diag.bytes(decoded.block_mask)
        var index = 0
        while index < Int(CYRINX_DIAG_MAX_MASK_BITS) {
            #expect((packed[index / 8] >> UInt8(index % 8)) & 1 == mask[index], "bit \(index)")
            index += 1
        }
    }

    @Test func rejectedArgumentsRecordNothing() throws {
        let recorder = try Diag.Recorder()
        let r = recorder.pointer
        var result = DiagFixture.batchResult()
        var badResult = result
        badResult.abi_version = 2
        var profile = try #require(C3V2.registryProfile(id: 8))
        var input = DiagFixture.sessionInput()
        var step = DiagFixture.sessionResult()
        step.effect_count = CYRINX_SESSION_MAX_EFFECTS + 1
        var commit = DiagFixture.sessionEvent()
        commit.change_count = CYRINX_SESSION_MAX_CHANGES + 1
        let none = CYRINX_DIAG_TIME_NONE
        var rejected: [cyrinx_abi_status_t] = []
        rejected.append(cyrinx_diag_record_profile(r, none, 0, 4, &profile))
        rejected.append(cyrinx_diag_record_profile(r, none, 0, 1, nil))
        rejected.append(cyrinx_diag_record_batch(r, none, 0, 3, 0, &result, nil, 0, nil, 0))
        rejected.append(cyrinx_diag_record_batch(r, none, 0, 1, 0, &badResult, nil, 0, nil, 0))
        rejected.append(cyrinx_diag_record_batch(r, none, 0, 1, 0, &result, nil, 4, nil, 0))
        rejected.append(cyrinx_diag_record_batch(r, none, 0, 1, 0, &result, nil, 0, nil, 4))
        rejected.append(cyrinx_diag_record_tx_event(r, none, 0, nil))
        rejected.append(cyrinx_diag_record_tx_snapshot(r, none, 0, nil))
        rejected.append(cyrinx_diag_record_session_step(r, none, 0, nil, nil))
        rejected.append(cyrinx_diag_record_session_step(r, none, 0, &input, &step))
        rejected.append(cyrinx_diag_record_session_commit(r, none, 0, nil))
        rejected.append(cyrinx_diag_record_session_commit(r, none, 0, &commit))
        rejected.append(cyrinx_diag_record_control(r, none, 0, 0, 1, 1, 1, 0, 0, nil, 0))
        rejected.append(cyrinx_diag_record_control(r, none, 0, 1, 1, 1, 1, 0, 0, nil, 3))
        rejected.append(cyrinx_diag_record_route(r, none, 0, nil, 1))
        rejected.append(cyrinx_diag_record_route(r, none, 0, nil, CYRINX_DIAG_ROUTE_MAX_PAIRS + 1))
        rejected.append(cyrinx_diag_record_profile(r, none, 7, 1, &profile))
        var goodStep = DiagFixture.sessionResult()
        var noData = DiagFixture.sessionInput()
        noData.data_len = 5
        rejected.append(cyrinx_diag_record_session_step(r, none, 0, &noData, &goodStep))
        var longData = DiagFixture.sessionInput()
        longData.data_len = UInt64(CYRINX_SESSION_CONTROL_MAX) + 1
        let message = [UInt8](repeating: 1, count: Int(CYRINX_SESSION_CONTROL_MAX) + 1)
        rejected.append(
            message.withUnsafeBytes {
                longData.data = $0.baseAddress
                return cyrinx_diag_record_session_step(r, none, 0, &longData, &goodStep)
            })
        var longEffect = DiagFixture.sessionResult()
        longEffect.effects.0.length = CYRINX_SESSION_CONTROL_MAX + 1
        rejected.append(cyrinx_diag_record_session_step(r, none, 0, &input, &longEffect))
        for (index, status) in rejected.enumerated() {
            #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "case \(index)")
        }
        #expect(recorder.snapshot().next_sequence == 1)
    }

    /// A session step with one effect: what the input carries and what the effect says it sends.
    private struct Step {
        static let message = (0...Int(CYRINX_SESSION_MAX_MESSAGE)).map {
            UInt8(truncatingIfNeeded: $0 &* 41 &+ 7)
        }
        let input: cyrinx_session_input_kind_t
        let bytes: Int
        let effect: cyrinx_session_effect_kind_t
        let length: UInt32

        func record(_ recorder: OpaquePointer) -> cyrinx_abi_status_t {
            var input = DiagFixture.sessionInput()
            input.kind = self.input.rawValue
            input.data_len = UInt64(bytes)
            var result = DiagFixture.sessionResult()
            result.effect_count = 1
            result.effects.0.kind = effect.rawValue
            result.effects.0.length = length
            return Self.message.withUnsafeBytes {
                input.data = $0.baseAddress
                return cyrinx_diag_record_session_step(recorder, CYRINX_DIAG_TIME_NONE, 0, &input, &result)
            }
        }
    }

    private static let send = CYRINX_SESSION_INPUT_SEND
    private static let received = CYRINX_SESSION_INPUT_CONTROL_RECEIVED
    private static let txControl = CYRINX_SESSION_EFFECT_TX_CONTROL
    private static let txBulk = CYRINX_SESSION_EFFECT_TX_BULK

    /// Steps that carry a message or a bulk frame are recorded up to the session's own limit, as lengths
    /// and digests.
    @Test func stepsThatMoveMessagesAreRecorded() throws {
        let recorder = try Diag.Recorder()
        let limit = CYRINX_SESSION_MAX_MESSAGE
        // swiftlint:disable trailing_comma
        let steps = [
            Step(input: Self.send, bytes: Int(limit), effect: Self.txBulk, length: limit),
            Step(input: CYRINX_SESSION_INPUT_BULK_RECEIVED, bytes: 6732, effect: Self.txControl, length: 64),
            Step(input: Self.received, bytes: 64, effect: Self.txBulk, length: 0),
        ]
        // swiftlint:enable trailing_comma
        for step in steps { #expect(step.record(recorder.pointer) == CYRINX_STATUS_OK, "\(step)") }
        let bytes = try recorder.drainAll()
        let records = try Diag.records(bytes)
        try #require(records.count == steps.count)
        for (record, step) in zip(records, steps) {
            var decoded = Diag.prefixed(
                cyrinx_diag_session_step_record_t(), size: CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE,
                version: CYRINX_DIAG_SESSION_STEP_RECORD_ABI_VERSION)
            try #require(Diag.decode(bytes, record, into: &decoded) == CYRINX_STATUS_OK)
            #expect(decoded.input_data_bytes == UInt64(step.bytes) && decoded.input_data_hashed == 1)
            #expect(Diag.bytes(decoded.input_data_sha256) == Diag.sha256(Array(Step.message[0..<step.bytes])))
            #expect(decoded.effects.0.kind == step.effect.rawValue && decoded.effects.0.length == step.length)
            let hashed = Diag.bytes(decoded.effects.0.control_sha256).contains { $0 != 0 }
            #expect(hashed == (step.effect == Self.txControl), "a bulk frame's bytes are not in the effect")
        }
    }

    /// Every other input and effect keeps the control message limit.
    @Test func stepsOverTheirLimitRecordNothing() throws {
        let recorder = try Diag.Recorder()
        let limit = CYRINX_SESSION_MAX_MESSAGE
        // swiftlint:disable trailing_comma
        let steps = [
            Step(input: Self.send, bytes: Int(limit) + 1, effect: Self.txBulk, length: 1),
            Step(input: Self.received, bytes: 65, effect: Self.txBulk, length: 1),
            Step(input: Self.send, bytes: 1, effect: Self.txBulk, length: limit + 1),
            Step(input: Self.send, bytes: 1, effect: Self.txControl, length: 65),
        ]
        // swiftlint:enable trailing_comma
        for step in steps {
            #expect(step.record(recorder.pointer) == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "\(step)")
        }
        #expect(recorder.snapshot().next_sequence == 1)
    }

    /// The session's rejected version-2 prefixes are shorter than the layouts the effects are read with.
    @Test func shortSessionPrefixesRecordNothing() throws {
        let recorder = try Diag.Recorder()
        let r = recorder.pointer
        let none = CYRINX_DIAG_TIME_NONE
        var input = DiagFixture.sessionInput()
        var step = DiagFixture.sessionResult()
        var shortInput = DiagFixture.sessionInput()
        shortInput.struct_size = CYRINX_SESSION_INPUT_V2_SIZE
        var shortStep = DiagFixture.sessionResult()
        shortStep.struct_size = CYRINX_SESSION_STEP_RESULT_V2_SIZE
        #expect(
            cyrinx_diag_record_session_step(r, none, 0, &shortInput, &step)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            cyrinx_diag_record_session_step(r, none, 0, &input, &shortStep)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(recorder.snapshot().next_sequence == 1)
    }

    @Test func routeTextOutsideTheRulesIsRefused() throws {
        let recorder = try Diag.Recorder()
        let r = recorder.pointer
        let tooLong = String(repeating: "k", count: Int(CYRINX_DIAG_ROUTE_MAX_KEY_BYTES) + 1)
        let longValue = String(repeating: "v", count: Int(CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES) + 1)
        let badPairs = [("Upper", "v"), ("", "v"), ("a b", "v")] + [(tooLong, "v"), ("k", "tab\there")]
        for (index, pair) in (badPairs + [("k", longValue), ("k", "\u{85}")]).enumerated() {
            #expect(Self.recordRoute(r, [pair]) == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "case \(index)")
        }
        #expect(recorder.snapshot().next_sequence == 1)
        let key = String(repeating: "k", count: Int(CYRINX_DIAG_ROUTE_MAX_KEY_BYTES))
        let value = String(repeating: "\u{E9}", count: Int(CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES) / 2)
        #expect(Self.recordRoute(r, [(key, value), ("empty.value", "")]) == CYRINX_STATUS_OK)
        #expect(Self.recordRoute(r, []) == CYRINX_STATUS_OK)
        #expect(recorder.snapshot().next_sequence == 3)
    }

    static func recordRoute(_ recorder: OpaquePointer, _ pairs: [(String, String)]) -> cyrinx_abi_status_t {
        let keys = pairs.map { strdup($0.0) }
        let values = pairs.map { strdup($0.1) }
        defer {
            keys.forEach { free($0) }
            values.forEach { free($0) }
        }
        var entries = zip(keys, values).map { cyrinx_diag_route_pair_t(key: $0, value: $1) }
        return cyrinx_diag_record_route(recorder, CYRINX_DIAG_TIME_NONE, 0, &entries, UInt32(entries.count))
    }

    /// Every producer call of these kinds, including on the drop path, makes no allocator call
    /// (negative control: CyrinxDiagRecorderThreadTests.allocatorProbeCountsAnAllocation).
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
        defer {
            free(key)
            free(value)
        }
        var pairs = [cyrinx_diag_route_pair_t(key: key, value: value)]
        let mask = fixture.mask
        let payload = fixture.batchPayload
        var statuses: [cyrinx_abi_status_t] = []
        statuses.reserveCapacity(64)
        let r = recorder.pointer
        let none = CYRINX_DIAG_TIME_NONE
        let calls = Diag.allocatorCalls {
            var round = 0
            while round < 4 {
                statuses.append(cyrinx_diag_record_profile(r, none, 0, 1, &profile))
                statuses.append(
                    cyrinx_diag_record_batch(
                        r, none, 0, 1, 0, &result, mask, mask.count, payload, payload.count))
                statuses.append(cyrinx_diag_record_tx_event(r, none, 0, &event))
                statuses.append(cyrinx_diag_record_tx_snapshot(r, none, 0, &snapshot))
                statuses.append(cyrinx_diag_record_session_step(r, none, 0, &input, &step))
                statuses.append(cyrinx_diag_record_session_commit(r, none, 0, &commit))
                statuses.append(cyrinx_diag_record_control(r, none, 0, 1, 2, 3, 1, 0, 9, payload, 40))
                statuses.append(cyrinx_diag_record_route(r, none, 0, &pairs, 1))
                round += 1
            }
        }
        #expect(calls == 0)
        #expect(statuses.count == 32)
        #expect(statuses.allSatisfy { $0 == CYRINX_STATUS_OK || $0 == CYRINX_DIAG_STATUS_DROPPED })
        #expect(statuses.contains(CYRINX_DIAG_STATUS_DROPPED), "the drop path was not exercised")
    }
}

extension CyrinxDiagKindsTests {
    /// Earlier versions put the digest of the effect's empty control bytes in a short bulk effect.
    @Test func shortBulkStepsOfEarlierVersionsAreStillRead() throws {
        func drained(_ effect: cyrinx_session_effect_kind_t) throws -> [UInt8] {
            let recorder = try Diag.Recorder()
            let step = Step(input: Self.send, bytes: 1, effect: effect, length: 32)
            #expect(step.record(recorder.pointer) == CYRINX_STATUS_OK)
            return try recorder.drainAll()
        }
        // Where a control step has its digest, a bulk step has zeros.
        let (control, bulk) = (try drained(Self.txControl), try drained(Self.txBulk))
        let at = try #require(
            (0...(control.count - 32)).last {
                control[$0] != 0 && control[$0 + 31] != 0 && bulk[$0..<($0 + 32)].allSatisfy { $0 == 0 }
            })
        let empty = Diag.sha256([UInt8](repeating: 0, count: 32))
        for (digest, status) in [(empty, CYRINX_STATUS_OK), (Diag.sha256([1]), CYRINX_STATUS_ERR_DECODE)] {
            var bytes = bulk
            bytes.replaceSubrange(at..<(at + 32), with: digest)
            let record = try #require(try Diag.records(bytes).first)
            var decoded = Diag.prefixed(
                cyrinx_diag_session_step_record_t(), size: CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE,
                version: CYRINX_DIAG_SESSION_STEP_RECORD_ABI_VERSION)
            #expect(Diag.decode(bytes, record, into: &decoded) == status)
        }
    }
}

extension CyrinxDiagKindsTests {
    /// The batch, control and session records were given payload and message bytes. No 8-byte
    /// run of any of them appears in the drained records; their SHA-256 digests do (the positive
    /// control that the search finds what is there).
    @Test func recordsHoldNoPayloadOrMessageBytes() throws {
        let fixture = DiagFixture()
        let recorder = try Diag.Recorder()
        try fixture.recordAll(recorder.pointer)
        let drained = try recorder.drainAll()
        var secrets = [fixture.batchPayload, fixture.controlPayload, DiagFixture.receivedMessage]
        secrets += (0..<3).map { DiagFixture.effectMessage($0) }
        for (index, secret) in secrets.enumerated() {
            #expect(!Diag.containsAnyWindow(drained, of: secret), "secret \(index)")
            #expect(Diag.containsAnyWindow(drained, of: Diag.sha256(secret)), "digest \(index)")
        }
    }
}

extension CyrinxDiagKindsTests {
    /// Decoding a session record checks the bounds the producer enforces: a message length over
    /// CYRINX_SESSION_CONTROL_MAX and a change count over CYRINX_SESSION_MAX_CHANGES are refused.
    @Test func sessionBoundsAreCheckedOnDecode() throws {
        let recorder = try Diag.Recorder()
        #expect(DiagFixture.recordSession(recorder.pointer, CYRINX_DIAG_TIME_SAMPLE_CLOCK) == [0, 0])
        let bytes = try recorder.drainAll()
        let records = try Diag.records(bytes)
        let step = Int(records[0].view.payload_offset)
        let commit = Int(records[1].view.payload_offset)
        // Payload offsets: input_data_bytes at 56, the first effect's length at 184, and the
        // commit's change_count at 24.
        for (at, kind) in [(step + 56, 0), (step + 184, 0), (commit + 24, 1)] {
            var changed = bytes
            let bound = kind == 0 ? CYRINX_SESSION_CONTROL_MAX : CYRINX_SESSION_MAX_CHANGES
            changed[at] = UInt8(bound + 1)
            var stepRecord = Diag.prefixed(
                cyrinx_diag_session_step_record_t(), size: CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE,
                version: CYRINX_DIAG_SESSION_STEP_RECORD_ABI_VERSION)
            var commitRecord = Diag.prefixed(
                cyrinx_diag_session_commit_record_t(), size: CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE,
                version: CYRINX_DIAG_SESSION_COMMIT_RECORD_ABI_VERSION)
            let status =
                kind == 0
                ? Diag.decode(changed, records[0], into: &stepRecord)
                : Diag.decode(changed, records[1], into: &commitRecord)
            #expect(status == CYRINX_STATUS_ERR_DECODE, "offset \(at)")
        }
    }

    /// A real session engine: start it, record every commit its cursor holds, and check that no
    /// identity it generated (the local wire id and nonce, from its snapshot) survives in the
    /// records, while the lifecycle changes do.
    @Test func sessionIdentitiesAreNotRecorded() throws {
        let engine = try SessionEngine()
        let (_, subscribed) = engine.subscribe()
        engine.startRunning()
        let recorder = try Diag.Recorder()
        var commits = 0
        var kinds: Set<UInt32> = []
        while true {
            var event = cyrinx_session_event_t()
            event.struct_size = UInt32(MemoryLayout<cyrinx_session_event_t>.size)
            event.abi_version = CYRINX_SESSION_ABI_VERSION
            guard cyrinx_session_peek_event(engine.context, subscribed.cursor_id, &event) == CYRINX_STATUS_OK
            else {
                break
            }
            withUnsafeBytes(of: event.changes) { raw in
                for change in raw.bindMemory(to: cyrinx_session_change_t.self).prefix(Int(event.change_count))
                {
                    kinds.insert(change.kind)
                }
            }
            #expect(
                cyrinx_diag_record_session_commit(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, &event) == 0)
            engine.acknowledge(subscribed.cursor_id, epoch: event.epoch, generation: event.generation)
            commits += 1
        }
        try #require(
            kinds.contains(CYRINX_SESSION_CHANGE_LOCAL_IDENTITY.rawValue), "no identity was generated")
        let bytes = try recorder.drainAll()
        var lifecycle = 0
        for record in try Diag.records(bytes) {
            var decoded = Diag.prefixed(
                cyrinx_diag_session_commit_record_t(), size: CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE,
                version: CYRINX_DIAG_SESSION_COMMIT_RECORD_ABI_VERSION)
            try #require(Diag.decode(bytes, record, into: &decoded) == CYRINX_STATUS_OK)
            withUnsafeBytes(of: decoded.changes) { raw in
                for change in raw.bindMemory(to: cyrinx_session_change_t.self).prefix(
                    Int(decoded.changes_recorded))
                {
                    if change.kind == CYRINX_SESSION_CHANGE_LIFECYCLE.rawValue {
                        lifecycle += 1
                    } else {
                        #expect(change.value == 0 && change.detail == 0, "change kind \(change.kind)")
                    }
                }
            }
        }
        #expect(commits >= 2 && lifecycle >= 2)
    }

    /// Each change kind keeps exactly the fields documented in cyrinx_diag_kinds.h.
    @Test func changeRedactionFollowsTheHeader() throws {
        var event = DiagFixture.sessionEvent()
        event.change_count = 6
        let all = UInt64.max
        let kinds: [UInt32] = [1, 2, 3, 4, 5, 99]
        withUnsafeMutableBytes(of: &event.changes) { raw in
            let changes = raw.bindMemory(to: cyrinx_session_change_t.self)
            for (index, kind) in kinds.enumerated() {
                changes[index] = cyrinx_session_change_t(
                    kind: kind, state: 7, reason: 8, detail: 0xFFFF_FFFF, handle: 9, value: all)
            }
        }
        let recorder = try Diag.Recorder()
        #expect(cyrinx_diag_record_session_commit(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, &event) == 0)
        let bytes = try recorder.drainAll()
        var decoded = Diag.prefixed(
            cyrinx_diag_session_commit_record_t(), size: CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE,
            version: CYRINX_DIAG_SESSION_COMMIT_RECORD_ABI_VERSION)
        try #require(Diag.decode(bytes, try Diag.records(bytes)[0], into: &decoded) == CYRINX_STATUS_OK)
        let changes = withUnsafeBytes(of: decoded.changes) {
            Array($0.bindMemory(to: cyrinx_session_change_t.self).prefix(6))
        }
        let peer: (UInt32, UInt64) = (0xFFFF_FFFF, 0xFFFF_0000_0000_0000)
        let expected: [(UInt32, UInt64)] = [(0xFFFF_FFFF, all), (0, 0), peer, peer, (0, 0), (0, 0)]
        for (index, change) in changes.enumerated() {
            #expect(
                change.kind == kinds[index] && change.state == 7 && change.reason == 8 && change.handle == 9)
            #expect(
                change.detail == expected[index].0 && change.value == expected[index].1,
                "kind \(kinds[index])")
        }
    }
}
