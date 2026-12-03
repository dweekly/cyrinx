import CCyrinx
import Foundation
import Testing

/// The live link's self-echo gate against playout delay (docs/research/decoder-defect-tests-2026-12-02.md,
/// claim 4). The link records its own transmissions on its render clock (samples handed to the
/// audio device) and treats what it captures inside them, widened by `self_gate_margin_samples`
/// (default 9600, 200 ms), as its own. A device that plays audio later than it is handed over hears
/// itself later on the capture clock. These tests run one link alone, capturing only its own output
/// after a playout delay plus a 100 ms room tail, and record when it transmits.
@Suite("Live link: self-echo gate against playout delay")
struct CyrinxSelfEchoGateTests {
    struct Run {
        var starts: [Int]  // transmission starts, ms of render clock
        var gated: UInt64
        var byID: UInt64
    }

    /// One link alone for `seconds`, hearing its own rendering `delayMs` late at gain 0.4, plus a
    /// tail of five taps 20 ms apart, each half the one before.
    static func runAlone(delayMs: Int, seconds: Double) throws -> Run {
        let end = try LinkEndpoint(name: "A") {
            liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 12)
        }
        let delay = delayMs * 48
        let taps: [(Int, Float)] = [(0, 0.4)] + (1...5).map { ($0 * 960, 0.4 * pow(0.5, Float($0))) }
        end.start()
        let steps = Int(seconds * 48000) / 960
        var starts: [Int] = []
        var lastActive = -48000
        for _ in 0..<steps {
            let start = end.rendered.count
            end.render(960)
            for k in 0..<960 where end.rendered[start + k] != 0 {
                if start + k - lastActive > 4800 { starts.append((start + k) / 48) }
                lastActive = start + k
            }
            var chunk = [Float](repeating: 0, count: 960)
            for k in 0..<960 {
                for (lag, gain) in taps {
                    let index = start + k - delay - lag
                    if index >= 0 { chunk[k] += gain * end.rendered[index] }
                }
            }
            end.capture(chunk)
            end.service()
        }
        let s = end.snapshot()
        #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_PEER_FOUND }, "delay \(delayMs) ms")
        return Run(starts: starts, gated: s.self_frames_gated, byID: s.self_frames_by_id)
    }

    /// The sweep the research note reports. 321 and 342 ms are AudioTrack buffer capacities on the
    /// two phones (gate-evidence note), not measured playout delays; 350 ms is used here only as a
    /// hypothetical delay.
    @Test func sweepPlayoutDelay() throws {
        var lines: [String] = []
        for delayMs in [0, 150, 200, 350] {
            let run = try Self.runAlone(delayMs: delayMs, seconds: 30)
            // Every own frame overlaps its own transmission, so the position gate drops it at
            // any of these delays and none reaches the sender-id check.
            #expect(!run.starts.isEmpty, "delay \(delayMs) ms: it transmitted")
            #expect(run.gated == UInt64(run.starts.count) && run.byID == 0, "delay \(delayMs) ms")
            lines.append(
                "delay \(delayMs) ms: transmissions at \(run.starts) ms, gated \(run.gated), "
                    + "by id \(run.byID)"
            )
        }
        print("self-echo gate sweep, 30 s alone:\n" + lines.joined(separator: "\n"))
    }

    /// Two links exchanging one short message each way, where each device's own output reaches
    /// its own microphone, and the peer's, `delayMs` after it is handed to the device (the playout
    /// delay applies to both paths). Both messages are delivered byte for byte.
    @Test func exchangeAgainstPlayoutDelay() throws {
        var lines: [String] = []
        for delayMs in [2, 350] {
            var options = LinkVirtualChannel.Options()
            options.selfDelay = delayMs * 48
            options.delay = delayMs * 48 + 96
            let pair = try makeLinkPair(seed: 41, options: options)
            let fromA = linkTestPayload(100, seed: 1)
            let fromB = linkTestPayload(100, seed: 2)
            let done = exchange(pair, fromA: fromA, fromB: fromB, seconds: 200)
            #expect(done, "delay \(delayMs) ms")
            try expectDelivered(fromA, from: pair.a, to: pair.b)
            try expectDelivered(fromB, from: pair.b, to: pair.a)
            let a = pair.a.snapshot()
            let b = pair.b.snapshot()
            lines.append(
                "delay \(delayMs) ms: completed \(done) at \(pair.position / 48) ms; "
                    + "transmissions A \(a.transmissions) "
                    + "B \(b.transmissions); deferrals A \(a.carrier_deferrals) B \(b.carrier_deferrals)")
        }
        print("exchange against playout delay:\n" + lines.joined(separator: "\n"))
    }
}
