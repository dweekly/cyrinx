import CCyrinx
import CyrinxChatLive
import Foundation

/// Two C links joined in this process through a simulated acoustic channel, the same one
/// `cyrinx-air-link --dry-run` uses: each end hears the other 10 ms late at half amplitude, a
/// 25 ms echo, itself, and a little noise. Plays and records nothing.
///
/// A background thread advances the channel 20 ms at a time as fast as it can and calls
/// `afterStep` after each step (use it to pump the adapters, so the run does not depend on how
/// fast this machine is). Each end's `CLinkPort.shutdown()` detaches it from the channel first.
public final class JoinedLinkPair: @unchecked Sendable {
    public let a: CLinkPort
    public let b: CLinkPort
    private let lock = NSLock()
    private var attached = [true, true]
    private var running = false
    /// Each start gets its own generation, so a thread from an earlier run never steps a later one.
    private var generation = 0
    private var thread: Thread?
    private let chunk = 960
    private var renderedA: [Float] = []
    private var renderedB: [Float] = []
    private var base = 0
    private var position = 0
    private var noise: UInt64

    /// Simulated seconds so far.
    public var simulatedSeconds: Double { lock.withLock { Double(position) / 48_000 } }

    public init(seed: UInt64 = 1, a profilesA: ChatLinkProfiles = .mac, b profilesB: ChatLinkProfiles = .phone)
        throws(CLinkPortError)
    {
        let seedA = seed &* 2 &+ 1
        let seedB = seedA &+ 1 == 0 ? 2 : seedA &+ 1
        a = try CLinkPort(
            config: CLinkPort.chatConfig(profiles: profilesA, channels: 1, seed: seedA))
        b = try CLinkPort(
            config: CLinkPort.chatConfig(profiles: profilesB, channels: 1, seed: seedB))
        noise = seed
        a.onShutdown { [weak self] in self?.detach(0) }
        b.onShutdown { [weak self] in self?.detach(1) }
    }

    deinit { stop() }

    /// Starts the channel thread; it calls `afterStep` after every step (pump the adapters there).
    public func start(afterStep: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard !running else { return }
            running = true
            generation += 1
            let mine = generation
            let thread = Thread { [weak self] in
                while let self, self.step(generation: mine) {
                    afterStep()
                }
            }
            thread.name = "joined-link-channel"
            self.thread = thread
            thread.start()
        }
    }

    /// Stops the channel thread after its current step.
    public func stop() {
        lock.withLock { running = false }
    }

    private func detach(_ side: Int) {
        lock.withLock { attached[side] = false }
    }

    private func nextNoise() -> Float {
        noise = noise &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(Int64(bitPattern: noise) >> 40) / Float(1 << 23) * 0.002
    }

    private func hear(_ far: [Float], _ own: [Float], _ n: Int) -> Float {
        func tap(_ source: [Float], _ delay: Int, _ gain: Float) -> Float {
            let i = n - delay - base
            return n >= delay && i >= 0 && i < source.count ? gain * source[i] : 0
        }
        return nextNoise() + tap(far, 480, 0.5) + tap(far, 1680, 0.15) + tap(own, 96, 0.4)
    }

    /// One 20 ms step of both ends; false when the channel should stop.
    private func step(generation mine: Int) -> Bool {
        lock.withLock {
            guard running, generation == mine, attached[0] || attached[1] else { return false }
            var outA = [Float](repeating: 0, count: chunk)
            var outB = [Float](repeating: 0, count: chunk)
            if attached[0] {
                _ = outA.withUnsafeMutableBufferPointer { cyrinx_link_render(a.link, $0.baseAddress, chunk) }
            }
            if attached[1] {
                _ = outB.withUnsafeMutableBufferPointer { cyrinx_link_render(b.link, $0.baseAddress, chunk) }
            }
            renderedA += outA
            renderedB += outB
            let capA = (0..<chunk).map { hear(renderedB, renderedA, position + $0) }
            let capB = (0..<chunk).map { hear(renderedA, renderedB, position + $0) }
            if attached[0] {
                _ = capA.withUnsafeBufferPointer { cyrinx_link_push_capture(a.link, $0.baseAddress, chunk) }
            }
            if attached[1] {
                _ = capB.withUnsafeBufferPointer { cyrinx_link_push_capture(b.link, $0.baseAddress, chunk) }
            }
            position += chunk
            let history = 4096
            if renderedA.count > history + chunk {
                let drop = renderedA.count - history
                renderedA.removeFirst(drop)
                renderedB.removeFirst(drop)
                base += drop
            }
            return true
        }
    }
}
