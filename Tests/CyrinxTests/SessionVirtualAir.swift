import CCyrinx
import Foundation
import Testing

/// Seeded fault settings for `VirtualAir`, in parts per thousand.
struct AirFaults {
    var lossPerMille: UInt64 = 0
    var duplicatePerMille: UInt64 = 0
    var corruptPerMille: UInt64 = 0
    /// Extra delivery delay (decode and service time), uniformly
    /// minDelay...maxDelay ticks after the frame's last sample has played.
    var maxDelay: UInt64 = 0
    var minDelay: UInt64 = 0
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
        /// A buffered frame's first sample plays: who can hear it is decided now.
        case frameStart(Int)
        case sound(Int)
        case deliver([UInt8], epoch: UInt64, airtime: UInt64)
        case deliverBulk(BulkDelivery)
    }

    /// One received bulk frame: its bytes and one validity byte per block.
    struct BulkDelivery {
        var bytes: [UInt8]
        var valid: [UInt8]
        var blockBytes: UInt32
        var profile: UInt32
        var epoch: UInt64
        var airtime: UInt64
    }

    /// A node's connection as of one tick, logged whenever it changed.
    struct ConnectionRecord: Equatable {
        let tick: UInt64
        let node: Int
        let id: UInt64
        let state: UInt32
        let role: UInt32
    }

    struct Frame {
        let sender: Int
        let start: UInt64
        var end: UInt64
        /// The sender's bearer closed before the frame was finished.
        var cut = false
        let bytes: [UInt8]
        /// Bulk frames: block size and profile; nil for a control frame.
        var bulk: (blockBytes: UInt32, profile: UInt32)?
        /// Nodes running when the frame began, with their epoch: only they
        /// can hear it, and only if still in that run when it ends.
        var listeners: [Int: UInt64]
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
    private(set) var connectionLog: [ConnectionRecord] = []
    /// Airtime of one bulk frame in ticks: a desk-profile frame is about 4 s.
    var bulkAirtime: UInt64 = 4000
    /// Airtime of one short text (the compact control frame's text classes).
    var textAirtime: UInt64 = 1152
    /// Which blocks of a delivered bulk frame pass their CRC (true) at one
    /// receiver, drawn from the air's seeded generator. Default: all.
    var blockFaults: (inout TestRandom, Int) -> [Bool] = { _, count in Array(repeating: true, count: count) }
    /// Edits a delivered frame's bytes and validity before the receiver sees
    /// them (a hostile or faulty bearer); default: none.
    var tamper: (inout TestRandom, inout BulkDelivery) -> Void = { _, _ in }
    /// Frames removed before delivery, by content (a lost announcement, a lost
    /// turn handover); applied after the seeded loss.
    var dropFrame: (_ sender: Int, _ bytes: [UInt8], _ bulk: Bool) -> Bool = { _, _, _ in false }
    /// The sink refuses a frame (bulk, or a control message when `bulk` is
    /// false): TX_DONE reports a failure and nothing is sent.
    var sinkRefuses: (_ sender: Int, _ bulk: Bool) -> Bool = { _, _ in false }
    /// With a value, a host reports a frame of another this long after it began, before it can be read,
    /// as the live link does; unless it is itself transmitting.
    var soundSensedAfter: UInt64?
    /// Every bulk frame delivered, with its receiver, in delivery order.
    private(set) var bulkLog: [(node: Int, delivery: BulkDelivery)] = []
    /// Sink buffering: a frame's first sample plays this long after the
    /// engine asked for it, while TX_DONE (the sink accepted the last
    /// sample) still comes one airtime after the request. So TX_DONE
    /// precedes the end of playout by this much. Default 0: TX_DONE at the
    /// frame's end, as before.
    var outputLatency: UInt64 = 0
    /// Channel wait: how long a frame the engine asked for is held back
    /// before it plays, as the live link does while it senses a carrier.
    /// TX_DONE is as much later. Default: none.
    var holdBack: (_ sender: Int, _ bytes: [UInt8], _ bulk: Bool) -> UInt64 = { _, _, _ in 0 }
    /// Called after every event or command a node handled (an observer, not
    /// a host: it may inject inputs of its own).
    var afterEvent: (Int) -> Void = { _ in }
    /// Independent clocks: node n reads `clocks[n].local(t)` at air time t
    /// (an offset and a rate error in parts per million). Default: every
    /// node reads air time.
    var clocks: [VirtualClock] = []
    /// Boundary enumeration: the air time at which frame `index` reaches
    /// `receiver` (at or after the frame's end), and whether it goes before
    /// (true) or after (false) other events of that tick; nil: the seeded
    /// delay.
    var deliveryOverride: (_ index: Int, _ receiver: Int) -> (at: UInt64, first: Bool)? = { _, _ in nil }
    /// Air time of every timer firing the node acted on (not a stale or
    /// replaced arming), per node, in order.
    private(set) var timerLog: [(node: Int, at: UInt64)] = []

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

    func schedule(at tick: UInt64, node: Int, event: Event, first: Bool? = nil) {
        order += 1
        let rank = first.map { $0 ? 0 : UInt64.max } ?? order
        queue.append(Scheduled(at: tick, order: rank, node: node, event: event))
    }

    /// Process every event up to and including `tick`.
    func run(until tick: UInt64) {
        var atOnce = 0
        while let index = nextIndex(), queue[index].at <= tick {
            let item = queue.remove(at: index)
            atOnce = item.at == now ? atOnce + 1 : 0
            guard atOnce < 10_000 else { return standsStill() }
            now = item.at
            nodes[item.node].now = max(nodes[item.node].now, clock(item.node).local(item.at))
            handle(item.node, item.event)
            afterEvent(item.node)
        }
        now = tick
    }

    private func handle(_ node: Int, _ event: Event) {
        let engine = nodes[node]
        switch event {
        case .input(var input):
            input.now = engine.now
            let outcome = engine.step(input)
            if input.kind == CYRINX_SESSION_INPUT_TIMER_FIRED.rawValue && !outcome.stale {
                timerLog.append((node, now))
            }
            execute(node, outcome)
        case .frameStart(let index):
            frames[index].listeners = runningListeners(except: frames[index].sender)
        case .sound(let index):
            sense(index, node)
        case .frameEnd(let index):
            endFrame(index)
        case .deliver(let bytes, let epoch, let airtime):
            execute(node, engine.receive(bytes, airtime: airtime, epoch: epoch))
        case .deliverBulk(let delivery):
            bulkLog.append((node, delivery))
            execute(node, engine.receiveBulk(delivery))
        }
        logConnection(node)
    }

    /// Give a node one input now, as its application would, and run what it asks for.
    @discardableResult
    func command(
        _ node: Int, _ kind: cyrinx_session_input_kind_t, _ edit: (inout cyrinx_session_input_t) -> Void
    )
        -> SessionStep
    {
        let engine = nodes[node]
        engine.now = max(engine.now, clock(node).local(now))
        var input = SessionEngine.emptyInput(kind)
        input.now = engine.now
        edit(&input)
        let outcome = engine.step(input)
        execute(node, outcome)
        logConnection(node)
        afterEvent(node)
        return outcome
    }

    private func logConnection(_ node: Int) {
        let connection = nodes[node].snapshot().connection
        let last = connectionLog.last { $0.node == node }
        if (last?.id ?? 0) != connection.id || (last?.state ?? 0) != connection.state
            || (last?.role ?? 0) != connection.role
        {
            connectionLog.append(
                ConnectionRecord(
                    tick: now, node: node, id: connection.id, state: connection.state, role: connection.role))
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
                let at = max(now, clock(node).air(effect.deadline))
                schedule(at: at, node: node, event: .input(input))
            case CYRINX_SESSION_EFFECT_DISARM_TIMER.rawValue:
                cancelTimer(node)
            case CYRINX_SESSION_EFFECT_TX_CONTROL.rawValue:
                transmit(node, effect)
            case CYRINX_SESSION_EFFECT_TX_BULK.rawValue:
                transmitBulk(node, effect)
            default:
                break
            }
        }
    }

    /// Whether two frames shared any tick of air; a frame cut to zero length shares none.
    static func overlap(_ first: Frame, _ second: Frame) -> Bool {
        max(first.start, second.start) < min(first.end, second.end)
    }

    private func transmit(_ node: Int, _ effect: cyrinx_session_effect_t) {
        let bytes = controlBytes(node, effect)
        // As the live link does, drop what may no longer start.
        let late = effect.deadline != 0 && clock(node).air(effect.deadline) < now
        if late || sinkRefuses(node, false) {
            refuse(node, effect)
            return
        }
        // Who can hear it is decided when its first sample plays.
        let held = holdBack(node, bytes, false)
        let wait = held + outputLatency
        let listeners = wait == 0 ? runningListeners(except: node) : [:]
        let airtime = controlAirtime(effect.control_class)
        let start = now + wait
        frames.append(
            Frame(sender: node, start: start, end: start + airtime, bytes: bytes, listeners: listeners))
        if wait > 0 { schedule(at: start, node: node, event: .frameStart(frames.count - 1)) }
        scheduleSound(from: start)
        schedule(at: start + airtime, node: node, event: .frameEnd(frames.count - 1))
        var done = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TX_DONE)
        done.epoch = effect.epoch
        done.token = effect.token
        schedule(at: now + held + airtime, node: node, event: .input(done))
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
            if dropFrame(frame.sender, frame.bytes, frame.bulk != nil) { continue }
            if let bulk = frame.bulk {
                let count = frame.bytes.count / Int(bulk.blockBytes)
                var delivery = BulkDelivery(
                    bytes: frame.bytes, valid: blockFaults(&random, count).map { $0 ? 1 : 0 },
                    blockBytes: bulk.blockBytes, profile: bulk.profile, epoch: epoch,
                    airtime: clock(receiver).local(frame.end) - clock(receiver).local(frame.start))
                tamper(&random, &delivery)
                let copies = random.below(1000) < faults.duplicatePerMille ? 2 : 1
                for _ in 0..<copies {
                    let (at, first) = arrival(index, receiver, frame)
                    schedule(at: at, node: receiver, event: .deliverBulk(delivery), first: first)
                }
                continue
            }
            let copies = random.below(1000) < faults.duplicatePerMille ? 2 : 1
            for _ in 0..<copies {
                var bytes = frame.bytes
                if random.below(1000) < faults.corruptPerMille {
                    let bit = Int(random.below(UInt64(bytes.count * 8)))
                    bytes[bit / 8] ^= UInt8(1 << (bit % 8))
                }
                let (at, first) = arrival(index, receiver, frame)
                schedule(
                    at: at, node: receiver,
                    event: .deliver(
                        bytes, epoch: epoch,
                        airtime: clock(receiver).local(frame.end) - clock(receiver).local(frame.start)),
                    first: first)
            }
        }
    }
}

extension VirtualAir {
    /// Schedule START (and an immediate successful bearer open) for a node.
    func start(_ node: Int, at tick: UInt64) {
        schedule(at: tick, node: node, event: .input(SessionEngine.emptyInput(CYRINX_SESSION_INPUT_START)))
    }

    /// Ends the run of an engine that keeps setting its timer for a moment already due.
    fileprivate func standsStill() {
        Issue.record("time stands still at \(now): a timer is set again for a moment already due")
        queue.removeAll()
    }

    fileprivate func nextIndex() -> Int? {
        queue.indices.min { (queue[$0].at, queue[$0].order) < (queue[$1].at, queue[$1].order) }
    }

    /// The newest frame begins at `start`: every other node is to sense it.
    fileprivate func scheduleSound(from start: UInt64) {
        guard let after = soundSensedAfter, let sender = frames.last?.sender else { return }
        for node in nodes.indices where node != sender {
            schedule(at: start + after, node: node, event: .sound(frames.count - 1))
        }
    }

    fileprivate func sense(_ index: Int, _ node: Int) {
        let frame = frames[index]
        guard now < frame.end,
            !frames.contains(where: { $0.sender == node && $0.start <= now && now < $0.end })
        else { return }
        let epoch = nodes[node].snapshot().epoch
        // A host learns the length only by reading the frame: it reports a little more.
        execute(node, nodes[node].receive([], airtime: frame.end - now + 100, epoch: epoch))
    }

    fileprivate func cancelTimer(_ node: Int) {
        queue.removeAll { item in
            if item.node == node, case .input(let input) = item.event {
                return input.kind == CYRINX_SESSION_INPUT_TIMER_FIRED.rawValue
            }
            return false
        }
    }

    fileprivate func result(_ effect: cyrinx_session_effect_t) -> cyrinx_session_input_t {
        var input = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_EFFECT_RESULT)
        input.epoch = effect.epoch
        input.token = effect.token
        return input
    }

    fileprivate func clock(_ node: Int) -> VirtualClock {
        node < clocks.count ? clocks[node] : VirtualClock()
    }

    /// When and in which order a delivery of frame `index` reaches `receiver`.
    fileprivate func arrival(_ index: Int, _ receiver: Int, _ frame: Frame) -> (UInt64, Bool?) {
        let drawn = frame.end + delay()  // drawn even when overridden, so other draws stay put
        guard let forced = deliveryOverride(index, receiver) else { return (drawn, nil) }
        return (max(frame.end, forced.at), forced.first)
    }

    /// Nodes running now, other than `sender`, with their epoch.
    fileprivate func runningListeners(except sender: Int) -> [Int: UInt64] {
        var listeners: [Int: UInt64] = [:]
        for (index, engine) in nodes.enumerated() where index != sender {
            let snapshot = engine.snapshot()
            if snapshot.lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue {
                listeners[index] = snapshot.epoch
            }
        }
        return listeners
    }

    /// One delivery delay; with minDelay 0 the same draw as before.
    fileprivate func delay() -> UInt64 {
        faults.minDelay + random.below(faults.maxDelay - min(faults.minDelay, faults.maxDelay) + 1)
    }

    /// Frames from different senders that shared air, both begun before
    /// `end` and at least one at or after `tick`. Empty: the two never
    /// transmitted at once in that window.
    func overlappingFrames(from tick: UInt64, until end: UInt64 = .max) -> [(Frame, Frame)] {
        var found: [(Frame, Frame)] = []
        for (index, first) in frames.enumerated() where first.start < end {
            for second in frames[(index + 1)...]
            where second.sender != first.sender && second.start < end
                && (first.start >= tick || second.start >= tick) && Self.overlap(first, second)
            {
                found.append((first, second))
            }
        }
        return found
    }

    /// The sink refused the frame: TX_DONE with a failure, nothing on the air.
    fileprivate func refuse(_ node: Int, _ effect: cyrinx_session_effect_t) {
        var refused = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TX_DONE)
        refused.epoch = effect.epoch
        refused.token = effect.token
        refused.status = CYRINX_STATUS_ERR_INTERNAL
        schedule(at: now, node: node, event: .input(refused))
    }

    /// The bytes of a control message: a short text's do not fit in the effect.
    fileprivate func controlBytes(_ node: Int, _ effect: cyrinx_session_effect_t) -> [UInt8] {
        effect.control_class >= CYRINX_CONTROL_CLASS_TEXT
            ? readTX(node, effect)
            : withUnsafeBytes(of: effect.control) { Array($0.prefix(Int(effect.length))) }
    }

    fileprivate func controlAirtime(_ messageClass: UInt32) -> UInt64 {
        if messageClass >= CYRINX_CONTROL_CLASS_TEXT { return textAirtime }
        return messageClass == CYRINX_CONTROL_CLASS_BEACON
            ? faults.airtime : controlAirtimeTicks(messageClass)
    }

    /// The bytes of the bulk frame or short text in flight.
    fileprivate func readTX(_ node: Int, _ effect: cyrinx_session_effect_t) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Int(effect.length))
        var length: UInt64 = 0
        let status = bytes.withUnsafeMutableBytes {
            cyrinx_session_read_tx(
                nodes[node].context, effect.epoch, effect.token, $0.baseAddress, UInt64($0.count), &length)
        }
        precondition(status == CYRINX_STATUS_OK && length == UInt64(effect.length), "read_tx failed")
        return bytes
    }

    fileprivate func transmitBulk(_ node: Int, _ effect: cyrinx_session_effect_t) {
        let bytes = readTX(node, effect)
        if sinkRefuses(node, true) {
            refuse(node, effect)
            return
        }
        // Who can hear it is decided when its first sample plays.
        let held = holdBack(node, bytes, true)
        let wait = held + outputLatency
        let listeners = wait == 0 ? runningListeners(except: node) : [:]
        let start = now + wait
        frames.append(
            Frame(
                sender: node, start: start, end: start + bulkAirtime, bytes: bytes,
                bulk: (effect.block_bytes, effect.profile_id), listeners: listeners))
        if wait > 0 { schedule(at: start, node: node, event: .frameStart(frames.count - 1)) }
        scheduleSound(from: start)
        schedule(at: start + bulkAirtime, node: node, event: .frameEnd(frames.count - 1))
        var done = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TX_DONE)
        done.epoch = effect.epoch
        done.token = effect.token
        schedule(at: now + held + bulkAirtime, node: node, event: .input(done))
    }
}

/// Milliseconds one control frame of a message class occupies at the
/// shortest geometry (CYRINX_CONTROL_GEOMETRY_S120_K45), rounded up.
func controlAirtimeTicks(_ messageClass: UInt32) -> UInt64 {
    var samples: UInt64 = 0
    _ = cyrinx_control_frame_samples(CYRINX_CONTROL_GEOMETRY_S120_K45, messageClass, &samples)
    return (samples + 47) / 48
}

let beaconAirtimeTicks: UInt64 = controlAirtimeTicks(CYRINX_CONTROL_CLASS_BEACON)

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

/// A beacon (format 1, supporting wire version 2) built independently of the engine's encoder.
func makeBeacon(sender: UInt32, nonce: UInt16, service: UInt16 = 0, flags: UInt8 = 0) -> [UInt8] {
    var bytes: [UInt8] = [0x11, 0x22, UInt8(service >> 8), UInt8(service & 0xFF)]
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

    /// Deliver one bulk frame as BULK_RECEIVED.
    @discardableResult
    func receiveBulk(_ delivery: VirtualAir.BulkDelivery) -> SessionStep {
        delivery.bytes.withUnsafeBytes { data in
            delivery.valid.withUnsafeBytes { valid in
                step(CYRINX_SESSION_INPUT_BULK_RECEIVED) {
                    $0.epoch = delivery.epoch
                    $0.data = data.baseAddress
                    $0.data_len = UInt64(data.count)
                    $0.aux = valid.baseAddress
                    $0.aux_len = UInt64(valid.count)
                    $0.arg0 = UInt32(truncatingIfNeeded: delivery.airtime)
                    $0.arg1 = delivery.blockBytes
                    $0.value = UInt64(delivery.profile)
                }
            }
        }
    }

    func transfers() -> [cyrinx_session_transfer_view_t] {
        let snapshot = snapshot()
        return withUnsafeBytes(of: snapshot.transfers) { raw in
            Array(
                raw.bindMemory(to: cyrinx_session_transfer_view_t.self).prefix(Int(snapshot.transfer_count)))
        }
    }

    func peers() -> [cyrinx_session_peer_view_t] {
        let snapshot = snapshot()
        return withUnsafeBytes(of: snapshot.peers) { raw in
            Array(raw.bindMemory(to: cyrinx_session_peer_view_t.self).prefix(Int(snapshot.peer_count)))
        }
    }
}

/// A node's clock: local = offset + t + t * ppm / 1,000,000 at air time t.
struct VirtualClock {
    var offset: UInt64 = 0
    var ppm: Int64 = 0

    func local(_ air: UInt64) -> UInt64 {
        let drift = Int64(air) / 1_000_000 * ppm + Int64(air % 1_000_000) * ppm / 1_000_000
        return offset &+ UInt64(Int64(air) + drift)
    }

    /// The first air time at which this clock reads at least `local`.
    func air(_ local: UInt64) -> UInt64 {
        guard local > offset else { return 0 }
        if local >= UInt64.max / 4 { return UInt64.max / 4 }
        var guess = UInt64(Double(local - offset) * 1_000_000 / Double(1_000_000 + ppm))
        while guess > 0 && self.local(guess - 1) >= local { guess -= 1 }
        while self.local(guess) < local { guess += 1 }
        return guess
    }
}
