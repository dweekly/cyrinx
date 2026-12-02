import CCyrinx
import Foundation
import Testing

/// The guard policy (C3-20a), a decision kept apart from the measurements: version 1 picks the
/// smallest candidate guard whose late energy share is at or below the caller's threshold.
@Suite struct CyrinxMeasureGuardPolicyTests {
    struct Candidate {
        var guardSamples: UInt32
        var lateFraction: Double
        var validity: UInt32 = CYRINX_MEASURE_VALID
        var reserved: UInt32 = 0
    }

    struct Outcome {
        var status: cyrinx_abi_status_t
        var result: cyrinx_measure_guard_policy_result_t
    }

    static func policy(
        _ entries: [Candidate], threshold: Double, support: UInt32 = CYRINX_MEASURE_SUPPORT_OK
    ) -> Outcome {
        var input = cyrinx_measure_guard_policy_input_t()
        input.struct_size = CYRINX_MEASURE_GUARD_POLICY_INPUT_V1_SIZE
        input.abi_version = CYRINX_MEASURE_GUARD_POLICY_INPUT_ABI_VERSION
        input.policy_version = CYRINX_MEASURE_GUARD_POLICY_V1
        input.guard_count = UInt32(entries.count)
        input.support = support
        input.max_late_fraction = threshold
        withUnsafeMutableBytes(of: &input.guards) { raw in
            let table = raw.bindMemory(to: cyrinx_measure_guard_energy_t.self)
            for (index, entry) in entries.enumerated() {
                var e = cyrinx_measure_guard_energy_t()
                e.guard_samples = entry.guardSamples
                e.late_fraction = entry.lateFraction
                e.validity = entry.validity
                e.reserved0 = entry.reserved
                table[index] = e
            }
        }
        var result = cyrinx_measure_guard_policy_result_t()
        result.struct_size = CYRINX_MEASURE_GUARD_POLICY_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_GUARD_POLICY_RESULT_ABI_VERSION
        let status = cyrinx_measure_guard_policy(&input, &result)
        return Outcome(status: status, result: result)
    }

    /// The smallest guard whose late energy is at or below the threshold, in whatever order the
    /// candidates arrive, skipping candidates without a valid figure.
    @Test func thePolicyPicksTheSmallestGuardUnderTheThreshold() {
        var set: [Candidate] = []
        set.append(Candidate(guardSamples: 8192, lateFraction: 0.001))
        set.append(Candidate(guardSamples: 240, lateFraction: 0.6))
        set.append(Candidate(guardSamples: 2048, lateFraction: 0.009))
        set.append(Candidate(guardSamples: 768, lateFraction: 0.3))
        let outcome = Self.policy(set, threshold: 0.01)
        let r = outcome.result
        #expect(outcome.status == CYRINX_STATUS_OK)
        #expect(r.decision == CYRINX_MEASURE_GUARD_RECOMMENDED && r.guard_samples == 2048)
        #expect(r.late_fraction == 0.009 && r.max_late_fraction == 0.01 && r.policy_version == 1)
        #expect(r.candidates_valid == 4 && r.candidates_skipped == 0)
        // Exactly at the threshold qualifies.
        #expect(Self.policy(set, threshold: 0.3).result.guard_samples == 768)
        // An invalid smaller candidate is skipped, never recommended.
        var gap: [Candidate] = []
        gap.append(Candidate(guardSamples: 240, lateFraction: 0, validity: CYRINX_MEASURE_NOISE_LIMITED))
        gap.append(Candidate(guardSamples: 768, lateFraction: 0.005))
        let skipped = Self.policy(gap, threshold: 0.01).result
        #expect(skipped.guard_samples == 768 && skipped.candidates_skipped == 1)
    }

    @Test func thePolicySaysWhenItCannotRecommend() {
        var high: [Candidate] = []
        high.append(Candidate(guardSamples: 240, lateFraction: 0.6))
        high.append(Candidate(guardSamples: 768, lateFraction: 0.3))
        let none = Self.policy(high, threshold: 0.01).result
        #expect(none.decision == CYRINX_MEASURE_GUARD_NONE_MEETS_THRESHOLD)
        #expect(none.guard_samples == 0 && none.late_fraction == 0.3)
        let early = Self.policy(high, threshold: 0.5, support: CYRINX_MEASURE_SUPPORT_RECORDING_ENDED_EARLY)
            .result
        #expect(early.decision == CYRINX_MEASURE_GUARD_INSUFFICIENT_EVIDENCE && early.guard_samples == 0)
        let invalid = [Candidate(guardSamples: 240, lateFraction: 0, validity: CYRINX_MEASURE_WINDOW_LIMITED)]
        #expect(
            Self.policy(invalid, threshold: 0.5).result.decision == CYRINX_MEASURE_GUARD_INSUFFICIENT_EVIDENCE
        )
    }

    /// Misuse writes nothing: duplicate or zero guards, an out-of-range late share, a threshold
    /// outside [0, 1), an unknown policy version.
    @Test func malformedPolicyInputsAreRejected() {
        let one = Candidate(guardSamples: 240, lateFraction: 0.1)
        #expect(Self.policy([one, one], threshold: 0.1).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            Self.policy([Candidate(guardSamples: 0, lateFraction: 0.1)], threshold: 0.1).status
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            Self.policy([Candidate(guardSamples: 240, lateFraction: 1.5)], threshold: 0.1).status
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(Self.policy([one], threshold: 1.0).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(Self.policy([one], threshold: .nan).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(Self.policy([one], threshold: 0.1, support: 9).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        // A candidate's reserved field must be zero, like the input's (review round 3).
        var reserved = one
        reserved.reserved = 1
        #expect(Self.policy([reserved], threshold: 0.1).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var input = cyrinx_measure_guard_policy_input_t()
        input.struct_size = CYRINX_MEASURE_GUARD_POLICY_INPUT_V1_SIZE
        input.abi_version = CYRINX_MEASURE_GUARD_POLICY_INPUT_ABI_VERSION
        input.policy_version = 2
        input.guard_count = 1
        input.guards.0.guard_samples = 240
        var result = cyrinx_measure_guard_policy_result_t()
        result.struct_size = CYRINX_MEASURE_GUARD_POLICY_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_GUARD_POLICY_RESULT_ABI_VERSION
        result.reserved0 = 7
        let before = result
        #expect(cyrinx_measure_guard_policy(&input, &result) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(Measure.sameBytes(before, result))
    }
}
