import CCyrinx
import Foundation
import Testing

/// One record of every kind with distinctive values, the structures each should decode to, and
/// the payload bytes the batch and control records were given (which no default bundle may hold).
struct DiagFixture {
    /// Kinds 1 (versions) to 11 (note), in recording order.
    let kinds = Array(CYRINX_DIAG_KIND_VERSIONS...CYRINX_DIAG_KIND_NOTE)
    var batchPayload: [UInt8]
    var controlPayload: [UInt8]
    let mask: [UInt8]
    static let device = ("input.device", "Pixel 7a \u{2013} bottom mic")
    let routePairs: [(String, String)] = [device, ("input.channels", "2"), ("output.speaker", "left")]
    let note = "selected receiver: MRC"

    init(seed: UInt64 = 26) {
        var random = Diag.Random(seed)
        batchPayload = random.bytes(300)
        controlPayload = random.bytes(40)
        mask = (0..<169).map { UInt8(($0 * 7 + 3) % 5 == 0 ? 0 : 1) }
    }

    static func batchResult() -> cyrinx_batch_result_t {
        var result = cyrinx_batch_result_t()
        result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE
        result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION
        result.profile_id = 8
        result.selected_receiver = 1
        result.selection_reason = 2
        result.blocks_total = 169
        result.blocks_ok = 135
        result.block_validity_required = 169
        result.payload_bytes_required = 43_264
        result.logical_frame_samples = 216_256
        result.logical_samples_decoded = 216_000
        result.payload_bytes_produced = 43_264
        result.samples_produced = 0
        result.clipping_evidence = 17
        result.nonfinite_evidence = 2
        result.evm_rms = 0.125
        result.primary_holdout_pilot_rms = -0.0
        result.mrc_holdout_pilot_rms = .infinity
        Diag.setBytes(&result.profile_identity_sha256, (0..<32).map { UInt8($0 * 3) })
        return result
    }

    static func txEvent() -> cyrinx_stream_tx_event_t {
        var event = cyrinx_stream_tx_event_t()
        event.struct_size = CYRINX_STREAM_TX_EVENT_V1_SIZE
        event.abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION
        event.kind = CYRINX_STREAM_TX_EVENT_CANCELLED
        event.profile_id = 12
        event.message = 0x0102_0304_0506_0708
        event.sequence = 44
        event.sample_index = 99_000
        event.rendered_first = 98_000
        event.rendered_count = 1_000
        event.frame_samples = 216_256
        event.pre_kind = CYRINX_STREAM_TX_PRE_GAP
        event.pre_samples = 960
        event.preamble_samples = CYRINX_STREAM_TX_FRAME_PREAMBLE_SAMPLES
        event.tail_samples = 2_400
        return event
    }

    static func txSnapshot() -> cyrinx_stream_tx_snapshot_t {
        var snapshot = cyrinx_stream_tx_snapshot_t()
        snapshot.struct_size = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION
        snapshot.render_state = CYRINX_STREAM_TX_RENDER_UNDERRUN
        snapshot.queued_messages = 3
        snapshot.samples_rendered = 1 << 40
        snapshot.active_message = 9
        snapshot.queued_bytes = 600
        snapshot.messages_accepted = 11
        snapshot.messages_completed = 7
        snapshot.messages_cancelled = 1
        snapshot.underrun_samples = 4_800
        snapshot.underrun_episodes = 2
        snapshot.idle_samples = 48_000
        snapshot.context_bytes = 2_100_000
        snapshot.prepared_in_use = 1
        snapshot.events_pending = 5
        snapshot.event_capacity = 32
        snapshot.max_frame_samples = 216_256
        snapshot.max_payload_bytes = 43_264
        return snapshot
    }

    static func sessionInput() -> cyrinx_session_input_t {
        var input = cyrinx_session_input_t()
        input.struct_size = CYRINX_SESSION_INPUT_V2_SIZE
        input.abi_version = CYRINX_SESSION_ABI_VERSION
        input.kind = CYRINX_SESSION_INPUT_CONTROL_RECEIVED.rawValue
        input.status = CYRINX_STATUS_ERR_TIMEOUT
        input.now = 5_000
        input.epoch = 3
        input.token = 77
        input.handle = 4
        input.value = 12
        input.arg0 = 1
        input.arg1 = 2
        return input
    }

    /// The message a received-control input carries: bytes a peer sent, never to be recorded.
    static let receivedMessage: [UInt8] = (0..<24).map { UInt8(truncatingIfNeeded: 0xC5 &+ $0 &* 37) }

    /// The control bytes of effect `index`: a message this side sends, never to be recorded.
    static func effectMessage(_ index: Int) -> [UInt8] {
        (0..<(16 + index)).map { UInt8(truncatingIfNeeded: 0x3B &+ $0 &* 11 &+ index &* 101) }
    }

    static func sessionResult() -> cyrinx_session_step_result_t {
        var result = cyrinx_session_step_result_t()
        result.struct_size = CYRINX_SESSION_STEP_RESULT_V2_SIZE
        result.abi_version = CYRINX_SESSION_ABI_VERSION
        result.status = CYRINX_STATUS_OK
        result.reason = CYRINX_SESSION_REASON_STARTUP_FAILED.rawValue
        result.disposition = CYRINX_SESSION_DISPOSITION_APPLIED.rawValue
        result.effect_count = 3
        result.first_generation = 10
        result.last_generation = 11
        result.handle = 0
        result.value = 0xFFFF_FFF6
        result.commit_count = 2
        withUnsafeMutableBytes(of: &result.effects) { raw in
            let effects = raw.bindMemory(to: cyrinx_session_effect_t.self)
            var index = 0
            while index < effects.count {
                var effect = cyrinx_session_effect_t()
                effect.kind = UInt32(index % 5 + 1)
                effect.epoch = 3
                effect.token = UInt64(100 + index)
                effect.deadline = UInt64(9_000 + index)
                effect.length = UInt32(effectMessage(index).count)
                effect.control_class = CYRINX_CONTROL_CLASS_BEACON
                Diag.setBytes(&effect.control, effectMessage(index))
                effects[index] = effect
                index += 1
            }
        }
        return result
    }

    static func sessionEvent() -> cyrinx_session_event_t {
        var event = cyrinx_session_event_t()
        event.struct_size = CYRINX_SESSION_EVENT_V2_SIZE
        event.abi_version = CYRINX_SESSION_ABI_VERSION
        event.epoch = 3
        event.generation = 11
        event.tick = 4_999
        event.change_count = 20
        withUnsafeMutableBytes(of: &event.changes) { raw in
            let changes = raw.bindMemory(to: cyrinx_session_change_t.self)
            var index = 0
            while index < changes.count {
                changes[index] = cyrinx_session_change_t(
                    kind: 1, state: UInt32(index % 5), reason: UInt32(index % 15), detail: UInt32(index),
                    handle: 3, value: UInt64(index * 10))
                index += 1
            }
        }
        return event
    }

    /// A session step (at 1005, with a received message) and a commit (at 1006).
    static func recordSession(_ recorder: OpaquePointer, _ domain: UInt32) -> [cyrinx_abi_status_t] {
        var input = sessionInput()
        input.data_len = UInt64(receivedMessage.count)
        var step = sessionResult()
        var commit = sessionEvent()
        let stepStatus = receivedMessage.withUnsafeBytes { message in
            input.data = message.baseAddress
            return cyrinx_diag_record_session_step(recorder, domain, 1_005, &input, &step)
        }
        return [stepStatus, cyrinx_diag_record_session_commit(recorder, domain, 1_006, &commit)]
    }

    /// Record one of each kind at times 1000, 1001, ... on the sample clock.
    func recordAll(_ recorder: OpaquePointer) throws {
        let domain = CYRINX_DIAG_TIME_SAMPLE_CLOCK
        var statuses: [cyrinx_abi_status_t] = []
        statuses.append(cyrinx_diag_record_versions(recorder, domain, 1_000))
        var profile = try #require(C3V2.registryProfile(id: 8))
        statuses.append(
            cyrinx_diag_record_profile(recorder, domain, 1_001, CYRINX_DIAG_PROFILE_USAGE_RECEIVE, &profile))
        var result = Self.batchResult()
        statuses.append(
            cyrinx_diag_record_batch(
                recorder, domain, 1_002, CYRINX_DIAG_BATCH_DECODE, CYRINX_STATUS_OK, &result, mask,
                mask.count,
                batchPayload, batchPayload.count))
        var event = Self.txEvent()
        statuses.append(cyrinx_diag_record_tx_event(recorder, domain, 1_003, &event))
        var snapshot = Self.txSnapshot()
        statuses.append(cyrinx_diag_record_tx_snapshot(recorder, domain, 1_004, &snapshot))
        statuses += Self.recordSession(recorder, domain)
        statuses.append(
            cyrinx_diag_record_control(
                recorder, domain, 1_007, CYRINX_DIAG_DIRECTION_TRANSMIT, CYRINX_CONTROL_GEOMETRY_S240_K165,
                CYRINX_CONTROL_CLASS_CAPABILITY, CYRINX_CONTROL_WIRE_VERSION, CYRINX_STATUS_OK, 123_456,
                controlPayload, controlPayload.count))
        let keys = routePairs.map { strdup($0.0) }
        let values = routePairs.map { strdup($0.1) }
        var pairs = zip(keys, values).map { cyrinx_diag_route_pair_t(key: $0, value: $1) }
        statuses.append(cyrinx_diag_record_route(recorder, domain, 1_008, &pairs, UInt32(pairs.count)))
        keys.forEach { free($0) }
        values.forEach { free($0) }
        statuses.append(
            cyrinx_diag_record_gap(
                recorder, domain, 1_009, CYRINX_DIAG_GAP_CAPTURE_OVERFLOW | CYRINX_DIAG_GAP_ROUTE_CHANGE,
                77_000,
                480))
        let noteBytes = Array(note.utf8)
        statuses.append(
            noteBytes.withUnsafeBufferPointer { buffer in
                buffer.withMemoryRebound(to: CChar.self) {
                    cyrinx_diag_record_note(recorder, domain, 1_010, 42, $0.baseAddress, $0.count)
                }
            })
        for (index, status) in statuses.enumerated() where status != CYRINX_STATUS_OK {
            throw Diag.Failure(description: "record \(index) returned \(status)")
        }
    }
}

/// The structures each fixture record should decode to.
extension DiagFixture {

    static func expectedVersions() -> cyrinx_diag_versions_t {
        var v = Diag.prefixed(
            cyrinx_diag_versions_t(), size: CYRINX_DIAG_VERSIONS_V1_SIZE,
            version: CYRINX_DIAG_VERSIONS_ABI_VERSION)
        v.record_format_version = CYRINX_DIAG_RECORD_FORMAT_VERSION
        v.profile_abi_version = CYRINX_PROFILE_V2_ABI_VERSION
        v.batch_result_abi_version = CYRINX_BATCH_RESULT_ABI_VERSION
        v.stream_tx_abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION
        v.session_abi_version = CYRINX_SESSION_ABI_VERSION
        v.control_wire_version = CYRINX_CONTROL_WIRE_VERSION
        v.control_geometry_abi_version = CYRINX_CONTROL_GEOMETRY_ABI_VERSION
        v.bulk_policy_version = UInt32(CYRINX_BULK_AUTO_V1_POLICY_VERSION)
        v.registered_profiles = UInt32(cyrinx_profile_v2_get_count_all())
        let library = Array(String(cString: cyrinx_version()).utf8)
        v.library_version_length = UInt32(library.count)
        Diag.setBytes(&v.library_version, library.map { UInt8($0) } + [0])
        Diag.setBytes(&v.registry_sha256, Diag.registryChain())
        return v
    }

    func expectedBatch() -> cyrinx_diag_batch_record_t {
        var b = Diag.prefixed(
            cyrinx_diag_batch_record_t(), size: CYRINX_DIAG_BATCH_RECORD_V1_SIZE,
            version: CYRINX_DIAG_BATCH_RECORD_ABI_VERSION)
        b.operation = CYRINX_DIAG_BATCH_DECODE
        b.status = CYRINX_STATUS_OK
        b.result = Self.batchResult()
        b.payload_bytes = UInt64(batchPayload.count)
        Diag.setBytes(&b.payload_sha256, Diag.sha256(batchPayload))
        b.payload_hashed = 1
        b.mask_bits = UInt32(mask.count)
        b.mask_length = UInt32((mask.count + 7) / 8)
        var packed = [UInt8](repeating: 0, count: 64)
        for (index, valid) in mask.enumerated() where valid != 0 {
            packed[index / 8] |= UInt8(1 << (index % 8))
        }
        Diag.setBytes(&b.block_mask, packed)
        return b
    }

    func expectedRoute() -> cyrinx_diag_route_record_t {
        var r = Diag.prefixed(
            cyrinx_diag_route_record_t(), size: CYRINX_DIAG_ROUTE_RECORD_V1_SIZE,
            version: CYRINX_DIAG_ROUTE_RECORD_ABI_VERSION)
        r.pair_count = UInt32(routePairs.count)
        withUnsafeMutableBytes(of: &r.pairs) { raw in
            let entries = raw.bindMemory(to: cyrinx_diag_route_entry_t.self)
            for (index, pair) in routePairs.enumerated() {
                var entry = cyrinx_diag_route_entry_t()
                entry.key_length = UInt32(pair.0.utf8.count)
                entry.value_length = UInt32(pair.1.utf8.count)
                Diag.setBytes(&entry.key, Array(pair.0.utf8))
                Diag.setBytes(&entry.value, Array(pair.1.utf8))
                entries[index] = entry
            }
        }
        return r
    }

    static func expectedProfile() throws -> cyrinx_diag_profile_record_t {
        var profile = Diag.prefixed(
            cyrinx_diag_profile_record_t(), size: CYRINX_DIAG_PROFILE_RECORD_V1_SIZE,
            version: CYRINX_DIAG_PROFILE_RECORD_ABI_VERSION)
        profile.usage = CYRINX_DIAG_PROFILE_USAGE_RECEIVE
        profile.profile = try #require(C3V2.registryProfile(id: 8))
        return profile
    }

    static func expectedStep() -> cyrinx_diag_session_step_record_t {
        var step = Diag.prefixed(
            cyrinx_diag_session_step_record_t(), size: CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE,
            version: CYRINX_DIAG_SESSION_STEP_RECORD_ABI_VERSION)
        let input = sessionInput()
        let result = sessionResult()
        step.input_kind = input.kind
        step.input_status = input.status
        step.input_now = input.now
        step.input_epoch = input.epoch
        step.input_token = input.token
        step.input_handle = input.handle
        step.input_value = input.value
        step.input_arg0 = input.arg0
        step.input_arg1 = input.arg1
        step.input_data_bytes = UInt64(receivedMessage.count)
        Diag.setBytes(&step.input_data_sha256, Diag.sha256(receivedMessage))
        step.input_data_hashed = 1
        step.status = result.status
        step.reason = result.reason
        step.disposition = result.disposition
        step.effect_count = result.effect_count
        step.first_generation = result.first_generation
        step.last_generation = result.last_generation
        step.result_handle = result.handle
        step.result_value = result.value
        step.commit_count = result.commit_count
        withUnsafeMutableBytes(of: &step.effects) { raw in
            let effects = raw.bindMemory(to: cyrinx_diag_session_effect_t.self)
            var index = 0
            while index < Int(result.effect_count) {
                var effect = cyrinx_diag_session_effect_t()
                effect.kind = UInt32(index % 5 + 1)
                effect.epoch = 3
                effect.token = UInt64(100 + index)
                effect.deadline = UInt64(9_000 + index)
                effect.length = UInt32(effectMessage(index).count)
                effect.control_class = CYRINX_CONTROL_CLASS_BEACON
                Diag.setBytes(&effect.control_sha256, Diag.sha256(effectMessage(index)))
                effects[index] = effect
                index += 1
            }
        }
        return step
    }

    static func expectedCommit() -> cyrinx_diag_session_commit_record_t {
        var commit = Diag.prefixed(
            cyrinx_diag_session_commit_record_t(), size: CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE,
            version: CYRINX_DIAG_SESSION_COMMIT_RECORD_ABI_VERSION)
        let event = sessionEvent()
        commit.epoch = event.epoch
        commit.generation = event.generation
        commit.tick = event.tick
        commit.change_count = event.change_count
        commit.changes_recorded = CYRINX_DIAG_MAX_SESSION_CHANGES
        Diag.setBytes(&commit.changes, Array(Diag.bytes(event.changes)[0..<(32 * 16)]))
        return commit
    }

    func expectedControl() -> cyrinx_diag_control_record_t {
        var control = Diag.prefixed(
            cyrinx_diag_control_record_t(), size: CYRINX_DIAG_CONTROL_RECORD_V1_SIZE,
            version: CYRINX_DIAG_CONTROL_RECORD_ABI_VERSION)
        control.direction = CYRINX_DIAG_DIRECTION_TRANSMIT
        control.geometry_id = CYRINX_CONTROL_GEOMETRY_S240_K165
        control.message_class = CYRINX_CONTROL_CLASS_CAPABILITY
        control.wire_version = CYRINX_CONTROL_WIRE_VERSION
        control.status = CYRINX_STATUS_OK
        control.payload_hashed = 1
        control.payload_bytes = UInt64(controlPayload.count)
        control.frame_samples = 123_456
        Diag.setBytes(&control.payload_sha256, Diag.sha256(controlPayload))
        return control
    }

    static func expectedGap() -> cyrinx_diag_gap_record_t {
        var gap = Diag.prefixed(
            cyrinx_diag_gap_record_t(), size: CYRINX_DIAG_GAP_RECORD_V1_SIZE,
            version: CYRINX_DIAG_GAP_RECORD_ABI_VERSION)
        gap.causes = CYRINX_DIAG_GAP_CAPTURE_OVERFLOW | CYRINX_DIAG_GAP_ROUTE_CHANGE
        gap.start = 77_000
        gap.length = 480
        return gap
    }

    func expectedNote() -> cyrinx_diag_note_record_t {
        var record = Diag.prefixed(
            cyrinx_diag_note_record_t(), size: CYRINX_DIAG_NOTE_RECORD_V1_SIZE,
            version: CYRINX_DIAG_NOTE_RECORD_ABI_VERSION)
        record.code = 42
        record.text_length = UInt32(note.utf8.count)
        Diag.setBytes(&record.text, Array(note.utf8))
        return record
    }

    /// Decode one record into a structure first filled with 0xEE (prefix kept) and compare it, byte
    /// for byte, with the structure it should decode to.
    static func same<T>(_ bytes: [UInt8], _ record: Diag.Record, _ expected: T, _ label: String) {
        var decoded = expected
        withUnsafeMutableBytes(of: &decoded) { raw in
            let prefix = Array(raw[0..<8])
            raw.copyBytes(from: prefix + [UInt8](repeating: 0xEE, count: raw.count - 8))
        }
        #expect(Diag.decode(bytes, record, into: &decoded) == CYRINX_STATUS_OK, "\(label)")
        #expect(Diag.bytes(decoded) == Diag.bytes(expected), "\(label)")
    }

    /// Decode every record and compare it with the structure it should decode to.
    func checkDecoded(_ bytes: [UInt8], _ records: [Diag.Record]) throws {
        Self.same(bytes, records[0], Self.expectedVersions(), "versions")
        Self.same(bytes, records[1], try Self.expectedProfile(), "profile")
        Self.same(bytes, records[2], expectedBatch(), "batch")
        Self.same(bytes, records[3], Self.txEvent(), "tx_event")
        Self.same(bytes, records[4], Self.txSnapshot(), "tx_snapshot")
        Self.same(bytes, records[5], Self.expectedStep(), "session_step")
        Self.same(bytes, records[6], Self.expectedCommit(), "session_commit")
        Self.same(bytes, records[7], expectedControl(), "control")
        Self.same(bytes, records[8], expectedRoute(), "route")
        Self.same(bytes, records[9], Self.expectedGap(), "gap")
        Self.same(bytes, records[10], expectedNote(), "note")
    }
}
