import Testing

@testable import Cyrinx

/// BatchPHY's values cross concurrency domains as `Sendable`. These tests share one profile and
/// one capture between concurrent tasks, each decoding through the C core at the same time.
/// `./scripts/test-sanitizers.sh` runs them under ThreadSanitizer, which fails the run on any data
/// race in the binding or in the C code below it.
@Suite struct BatchPHYConcurrencyTests {
    private static let tasks = 8

    /// A frame of the scrambled profile 6 with a seeded payload, and that payload.
    private static func frame(profile: BatchPHY.Profile) throws -> (payload: [UInt8], samples: [Float]) {
        var state: UInt32 = 0x5eed
        let payload = (0..<profile.payloadByteCount).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        }
        return (payload, try BatchPHY.encode(payload, profile: profile).samples)
    }

    @Test func concurrentDecodesOfOneCaptureAgree() async throws {
        let profile = try BatchPHY.Profile(id: 6)
        let (payload, samples) = try Self.frame(profile: profile)
        // Interleaved stereo: two channel values that share one array, as a caller would pass it.
        let stereo = samples.flatMap { [$0, $0 * 0.5] }
        let primary = BatchPHY.Channel(stereo, stride: 2)
        let secondary = BatchPHY.Channel(stereo, firstSample: 1, stride: 2)
        let results = try await withThrowingTaskGroup(of: BatchPHY.Decoded.self) { group in
            for _ in 0..<Self.tasks {
                group.addTask {
                    try BatchPHY.decode(primary: primary, secondary: secondary, profile: profile)
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results.count == Self.tasks)
        for decoded in results {
            #expect(decoded.payload == payload)
            #expect(decoded.blockValidity == results[0].blockValidity)
            #expect(decoded.metrics.evmRMS == results[0].metrics.evmRMS)
            #expect(decoded.metrics.selectedReceiver == results[0].metrics.selectedReceiver)
        }
    }

    @Test func concurrentEncodesAndLookupsAgree() async throws {
        let ids = try BatchPHY.Profile.allRegistered().map(\.id)
        let frames = try await withThrowingTaskGroup(of: (UInt32, [Float]).self) { group in
            for id in ids {
                group.addTask {
                    let profile = try BatchPHY.Profile(id: id)
                    let payload = [UInt8](repeating: UInt8(id), count: profile.payloadByteCount)
                    return (id, try BatchPHY.encode(payload, profile: profile).samples)
                }
            }
            return try await group.reduce(into: [UInt32: [Float]]()) { $0[$1.0] = $1.1 }
        }
        for id in ids {
            let profile = try BatchPHY.Profile(id: id)
            let payload = [UInt8](repeating: UInt8(id), count: profile.payloadByteCount)
            #expect(frames[id] == (try BatchPHY.encode(payload, profile: profile).samples))
        }
    }
}
