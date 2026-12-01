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
