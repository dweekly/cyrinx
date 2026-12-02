import CCyrinx
import Foundation

/// Seeded fault settings for `VirtualAir`, in parts per thousand.
struct AirFaults {
    var lossPerMille: UInt64 = 0
    var duplicatePerMille: UInt64 = 0
    var corruptPerMille: UInt64 = 0
    /// Extra delivery delay, uniformly 0...maxDelay ticks after the frame ends.
    var maxDelay: UInt64 = 0
    /// Airtime of one control frame in ticks (milliseconds): the beacon class
    /// at the shortest control-bearer geometry, from the bearer itself.
    var airtime: UInt64 = beaconAirtimeTicks
}

/// A deterministic shared acoustic channel for several engines, driven by a
/// virtual tick counter. A control frame occupies the air for `airtime`
/// ticks. A receiver misses it when it was itself transmitting at any point
/// of that interval (half duplex), when any other frame overlapped it
/// (collision), or by seeded loss; a delivered frame may be duplicated,
/// delayed or have one bit flipped. The engines' timers, bearer opens and
/// transmissions are executed as the host would.
final class VirtualAir {
    enum Event {
        case input(cyrinx_session_input_t)
        case frameEnd(Int)
        case deliver([UInt8], epoch: UInt64)
    }

    struct Frame {
        let sender: Int
        let start: UInt64
        var end: UInt64
        /// The sender's bearer closed before the frame was finished.
        var cut = false
        let bytes: [UInt8]
        /// Nodes running when the frame began, with their epoch: only they
        /// can hear it, and only if still in that run when it ends.
        let listeners: [Int: UInt64]
    }

    let nodes: [SessionEngine]
    var faults: AirFaults
    private var random: TestRandom
    struct Scheduled {
        let at: UInt64
        let order: UInt64
        let node: Int
        let event: Event
    }

    private var queue: [Scheduled] = []
    private var order: UInt64 = 0
    private(set) var frames: [Frame] = []
    private(set) var now: UInt64 = 0

    init(
        count: Int, seed: UInt64, faults: AirFaults,
        configure: (Int, inout cyrinx_session_config_t) -> Void = { _, _ in }
    )
        throws
    {
        var nodes: [SessionEngine] = []
        for index in 0..<count {
            nodes.append(
                try SessionEngine {
                    $0.random_seed = seed &* 0x9E37_79B9 &+ UInt64(index) &* 0x5851_F42D
                    configure(index, &$0)
                })
        }
        self.nodes = nodes
        self.faults = faults
        random = TestRandom(state: seed ^ 0xA5A5_5A5A)
    }

    /// Schedule START (and an immediate successful bearer open) for a node.
    func start(_ node: Int, at tick: UInt64) {
        schedule(at: tick, node: node, event: .input(SessionEngine.emptyInput(CYRINX_SESSION_INPUT_START)))
    }

    func schedule(at tick: UInt64, node: Int, event: Event) {
        order += 1
        queue.append(Scheduled(at: tick, order: order, node: node, event: event))
    }

    /// Process every event up to and including `tick`.
    func run(until tick: UInt64) {
        while let index = nextIndex(), queue[index].at <= tick {
            let item = queue.remove(at: index)
            now = item.at
            nodes[item.node].now = max(nodes[item.node].now, item.at)
            handle(item.node, item.event)
        }
        now = tick
    }

    private func nextIndex() -> Int? {
        queue.indices.min { (queue[$0].at, queue[$0].order) < (queue[$1].at, queue[$1].order) }
    }

    private func handle(_ node: Int, _ event: Event) {
        let engine = nodes[node]
        switch event {
        case .input(var input):
            input.now = engine.now
            execute(node, engine.step(input))
        case .frameEnd(let index):
            endFrame(index)
        case .deliver(let bytes, let epoch):
            execute(node, engine.receive(bytes, airtime: faults.airtime, epoch: epoch))
        }
    }

    /// Run the effects one step requested, as a host would.
    private func execute(_ node: Int, _ outcome: SessionStep) {
        for effect in outcome.effects {
            switch effect.kind {
            case CYRINX_SESSION_EFFECT_OPEN_BEARER.rawValue:
                schedule(at: now, node: node, event: .input(result(effect)))
            case CYRINX_SESSION_EFFECT_CLOSE_BEARER.rawValue:
                // Closing the bearer stops a frame mid-air: it ends now and is not heard.
                for index in frames.indices where frames[index].sender == node && frames[index].end > now {
                    frames[index].end = now
                    frames[index].cut = true
                }
                schedule(at: now, node: node, event: .input(result(effect)))
            case CYRINX_SESSION_EFFECT_ARM_TIMER.rawValue:
                cancelTimer(node)  // one session timer per node: a new arming replaces it
                var input = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TIMER_FIRED)
                input.token = effect.token
                schedule(at: effect.deadline, node: node, event: .input(input))
            case CYRINX_SESSION_EFFECT_DISARM_TIMER.rawValue:
                cancelTimer(node)
            case CYRINX_SESSION_EFFECT_TX_CONTROL.rawValue:
                transmit(node, effect)
            default:
                break
            }
        }
    }

    /// Whether two frames shared any tick of air; a frame cut to zero length shares none.
    static func overlap(_ first: Frame, _ second: Frame) -> Bool {
        max(first.start, second.start) < min(first.end, second.end)
    }

    private func cancelTimer(_ node: Int) {
        queue.removeAll { item in
            if item.node == node, case .input(let input) = item.event {
                return input.kind == CYRINX_SESSION_INPUT_TIMER_FIRED.rawValue
            }
            return false
        }
    }

    private func result(_ effect: cyrinx_session_effect_t) -> cyrinx_session_input_t {
        var input = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_EFFECT_RESULT)
        input.epoch = effect.epoch
        input.token = effect.token
        return input
    }

    private func transmit(_ node: Int, _ effect: cyrinx_session_effect_t) {
        let bytes = withUnsafeBytes(of: effect.control) { Array($0.prefix(Int(effect.length))) }
        var listeners: [Int: UInt64] = [:]
        for (index, engine) in nodes.enumerated() where index != node {
            let snapshot = engine.snapshot()
            if snapshot.lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue {
                listeners[index] = snapshot.epoch
            }
        }
        frames.append(
            Frame(sender: node, start: now, end: now + faults.airtime, bytes: bytes, listeners: listeners))
        schedule(at: now + faults.airtime, node: node, event: .frameEnd(frames.count - 1))
        var done = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TX_DONE)
        done.epoch = effect.epoch
        done.token = effect.token
        schedule(at: now + faults.airtime, node: node, event: .input(done))
    }

    private func endFrame(_ index: Int) {
        let frame = frames[index]
        if frame.cut { return }
        let collided = frames.indices.contains { other in
            other != index && Self.overlap(frames[other], frame)
        }
        for (receiver, epoch) in frame.listeners.sorted(by: { $0.key < $1.key }) {
            let current = nodes[receiver].snapshot()
            guard current.epoch == epoch && current.lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue
            else {
                continue  // it was not in the same run for the whole frame
            }
            let deafened = frames.contains {
                $0.sender == receiver && Self.overlap($0, frame)
            }
            if collided || deafened || random.below(1000) < faults.lossPerMille { continue }
            let copies = random.below(1000) < faults.duplicatePerMille ? 2 : 1
            for _ in 0..<copies {
                var bytes = frame.bytes
                if random.below(1000) < faults.corruptPerMille {
                    let bit = Int(random.below(UInt64(bytes.count * 8)))
                    bytes[bit / 8] ^= UInt8(1 << (bit % 8))
                }
                let at = frame.end + random.below(faults.maxDelay + 1)
                schedule(at: at, node: receiver, event: .deliver(bytes, epoch: epoch))
            }
        }
    }
}

/// Milliseconds one beacon-class control frame occupies at the shortest
/// geometry (CYRINX_CONTROL_GEOMETRY_S120_K45), rounded up.
let beaconAirtimeTicks: UInt64 = {
    var samples: UInt64 = 0
    _ = cyrinx_control_frame_samples(CYRINX_CONTROL_GEOMETRY_S120_K45, CYRINX_CONTROL_CLASS_BEACON, &samples)
    return (samples + 47) / 48
}()

/// CRC-16/CCITT-FALSE, an independent implementation of the session wire CRC.
func sessionCRC16(_ bytes: [UInt8]) -> UInt16 {
    var crc: UInt16 = 0xFFFF
    for byte in bytes {
        crc ^= UInt16(byte) << 8
        for _ in 0..<8 {
            crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1
        }
    }
    return crc
}

/// A version-1 beacon built independently of the engine's encoder.
func makeBeacon(sender: UInt32, nonce: UInt16, service: UInt16 = 0, flags: UInt8 = 0) -> [UInt8] {
    var bytes: [UInt8] = [0x11, 0x11, UInt8(service >> 8), UInt8(service & 0xFF)]
    bytes += [UInt8(sender >> 24), UInt8((sender >> 16) & 0xFF)]
    bytes += [UInt8((sender >> 8) & 0xFF), UInt8(sender & 0xFF)]
    bytes += [UInt8(nonce >> 8), UInt8(nonce & 0xFF), 0, 0, flags, 0]
    let crc = sessionCRC16(bytes)
    return bytes + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
}

extension SessionEngine {
    /// Deliver raw control bytes as CONTROL_RECEIVED on the current run's bearer.
    @discardableResult
    func receive(_ bytes: [UInt8], airtime: UInt64 = 0, epoch: UInt64? = nil) -> SessionStep {
        let target = epoch ?? snapshot().epoch
        return bytes.withUnsafeBytes { raw in
            step(CYRINX_SESSION_INPUT_CONTROL_RECEIVED) {
                $0.epoch = target
                $0.data = raw.baseAddress
                $0.data_len = UInt64(raw.count)
                $0.arg0 = UInt32(truncatingIfNeeded: airtime)
            }
        }
    }

    func peers() -> [cyrinx_session_peer_view_t] {
        let snapshot = snapshot()
        return withUnsafeBytes(of: snapshot.peers) { raw in
            Array(raw.bindMemory(to: cyrinx_session_peer_view_t.self).prefix(Int(snapshot.peer_count)))
        }
    }
}
