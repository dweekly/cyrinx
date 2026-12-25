import CyrinxChatApp
import CyrinxChatLive
import CyrinxChatLiveLink
import Foundation
import Testing

/// The bench code path as the bench runs it, without sound: two C links joined in process, each
/// adapter pumping itself on its own timer (as on the devices), each driven by
/// `LiveChatBenchDriver` through a `ChatModel`. The results must show the link started and
/// running, audio counted both ways, a local identity, and both messages delivered.
@Suite("Bench path over joined links (no audio)")
@MainActor
struct BenchPathTests {
    @Test("both bench drivers report a started link, a local identity and delivery", .timeLimit(.minutes(3)))
    func benchPath() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "bench-path-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let pair = try JoinedLinkPair(seed: 5)
        let ports = [PacedPort(pair.a), PacedPort(pair.b)]
        let clientA = LiveChatTransportClient(port: ports[0])
        let clientB = LiveChatTransportClient(port: ports[1])
        let modelA = ChatModel(transport: clientA)
        let modelB = ChatModel(transport: clientB)
        modelA.start()
        modelB.start()
        try await clientA.start()
        try await clientB.start()
        pair.startPaced(ports)  // the adapters pump on their own
        let pathA = dir.appendingPathComponent("a.json").path
        let pathB = dir.appendingPathComponent("b.json").path
        // Each end lingers past one turn (about 27 s simulated, so about 3 s here) so it can
        // acknowledge the peer's message before it stops (issue #205).
        let driverA = LiveChatBenchDriver(
            model: modelA, client: clientA,
            options: .init(sendText: "from A", resultPath: pathA, seconds: 120, lingerSeconds: 10), label: "a")
        let driverB = LiveChatBenchDriver(
            model: modelB, client: clientB,
            options: .init(sendText: "from B", resultPath: pathB, seconds: 120, lingerSeconds: 10), label: "b")
        async let okA = driverA.run()
        async let okB = driverB.run()
        let (passA, passB) = await (okA, okB)
        pair.stop()
        for path in [pathA, pathB] {
            let result = try #require(
                try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
                    as? [String: Any])
            #expect(result["link_start_requested"] as? Bool == true)
            #expect(result["failure"] is NSNull)
            #expect(result["local_wire_id"] is String)
            let counters = try #require(result["link_counters"] as? [String: Any])
            #expect((counters["captured_samples"] as? NSNumber)?.intValue ?? 0 > 0)
            #expect(counters["receiver_overflows"] as? NSNumber == 0)
            #expect((counters["transmissions"] as? NSNumber)?.intValue ?? 0 > 0)
        }
        #expect(passA && passB)
    }

    @Test("a link that never starts fails fast with the reason")
    func neverStarted() {
        var d = LiveChatDiagnostics()
        #expect(LiveChatBenchDriver.startFailure(d, elapsed: 5, grace: 15) == nil)
        #expect(LiveChatBenchDriver.startFailure(d, elapsed: 16, grace: 15) == "start never requested")
        d.startRequested = true
        d.linkLifecycle = 1
        #expect(
            LiveChatBenchDriver.startFailure(d, elapsed: 16, grace: 15)?.hasPrefix("link not running") == true
        )
        d.linkLifecycle = 2
        #expect(
            LiveChatBenchDriver.startFailure(d, elapsed: 16, grace: 15) == "no capture audio reached the link"
        )
        d.linkCounters = ["captured_samples": 48_000, "rendered_samples": 48_000, "transmissions": 1]
        #expect(LiveChatBenchDriver.startFailure(d, elapsed: 16, grace: 15) == nil)
        d.linkRejections = ["command 1: lifecycle status -8"]
        #expect(LiveChatBenchDriver.startFailure(d, elapsed: 1, grace: 15)?.hasPrefix("link failed") == true)
    }
}
