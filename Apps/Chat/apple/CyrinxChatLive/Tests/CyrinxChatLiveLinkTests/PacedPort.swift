import CyrinxChatLive
import CyrinxChatLiveLink
import Foundation

/// A real link's port that notes how much captured audio the adapter's pump has worked through, so
/// a simulated channel that runs faster than real time can wait for it. A channel that does not
/// wait overflows the receiver on a busy computer, and the test then measures the computer.
final class PacedPort: LinkPort, @unchecked Sendable {
    private let inner: CLinkPort
    private let lock = NSLock()
    private var done: UInt64 = 0

    init(_ inner: CLinkPort) { self.inner = inner }

    /// Captured samples a finished `service` has seen; everything after shutdown.
    var servicedSamples: UInt64 { lock.withLock { done } }

    func service() {
        let captured = inner.counters()["captured_samples"] ?? 0
        inner.service()
        lock.withLock { done = max(done, captured) }
    }

    func shutdown() {
        inner.shutdown()
        lock.withLock { done = .max }
    }

    var maxMessageBytes: Int { inner.maxMessageBytes }
    func start() -> Bool { inner.start() }
    func stop() -> Bool { inner.stop() }
    func disconnect() -> Bool { inner.disconnect() }
    func send(_ payload: [UInt8], on connection: UInt64) -> LinkSendResult {
        inner.send(payload, on: connection)
    }
    func cancel(transfer: UInt64) -> Bool { inner.cancel(transfer: transfer) }
    func pollEvent() -> LinkPortEvent? { inner.pollEvent() }
    func mailboxPeek() -> (transfer: UInt64, length: Int)? { inner.mailboxPeek() }
    func claim(transfer: UInt64) -> [UInt8]? { inner.claim(transfer: transfer) }
    func lifecycle() -> UInt32 { inner.lifecycle() }
    func counters() -> [String: UInt64] { inner.counters() }
}

extension JoinedLinkPair {
    /// Runs the channel at about ten times real time, and never more than half a second of audio
    /// ahead of the slower end.
    func startPaced(_ ports: [PacedPort]) {
        start { [weak self] in
            usleep(2000)
            while let self, let slowest = ports.map(\.servicedSamples).min(), slowest != .max,
                self.simulatedSeconds - Double(slowest) / 48_000 > 0.5
            { usleep(500) }
        }
    }
}
