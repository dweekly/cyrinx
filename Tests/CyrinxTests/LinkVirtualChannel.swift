import CCyrinx
import Foundation

/// One `cyrinx_link_t` and everything a test needs to read from it.
final class LinkEndpoint {
    let link: OpaquePointer
    let name: String
    private(set) var events: [cyrinx_link_event_t] = []
    /// Every sample this endpoint rendered, on its own render clock.
    private(set) var rendered: [Float] = []

    init(name: String, configure: (inout cyrinx_link_config_t) -> Void) throws {
        var config = cyrinx_link_config_t()
        cyrinx_link_config_init(&config)
        configure(&config)
        var out: OpaquePointer?
        let status = cyrinx_link_create(&config, &out)
        guard status == CYRINX_STATUS_OK, let out else {
            throw LinkTestError.create(status)
        }
        link = out
        self.name = name
    }

    deinit { cyrinx_link_destroy(link) }

    func render(_ count: Int) {
        let start = rendered.count
        rendered.append(contentsOf: repeatElement(0, count: count))
        guard !speakerStalled else { return }
        rendered.withUnsafeMutableBufferPointer { buffer in
            _ = cyrinx_link_render(link, buffer.baseAddress! + start, count)
        }
    }

    func capture(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { buffer in
            _ = cyrinx_link_push_capture(link, buffer.baseAddress, buffer.count / channelCount)
        }
    }

    var channelCount = 1
    /// When false, events stay in the link's queue (to exercise its overflow).
    var pollsEvents = true
    /// When true the worker is stalled: audio goes on, the link is not serviced.
    var stalled = false
    /// When true the speaker asks for nothing (silence is heard) while the microphone goes on.
    var speakerStalled = false

    func service() {
        guard !stalled else { return }
        _ = cyrinx_link_service(link)
        guard pollsEvents else { return }
        var event = cyrinx_link_event_t()
        while true {
            event.struct_size = CYRINX_LINK_EVENT_V1_SIZE
            event.abi_version = CYRINX_LINK_ABI_VERSION
            if cyrinx_link_poll_event(link, &event) != CYRINX_STATUS_OK { break }
            events.append(event)
        }
    }

    @discardableResult
    func start() -> UInt64 {
        var command: UInt64 = 0
        _ = cyrinx_link_start(link, &command)
        return command
    }

    @discardableResult
    func stop() -> UInt64 {
        var command: UInt64 = 0
        _ = cyrinx_link_stop(link, &command)
        return command
    }

    @discardableResult
    func send(_ bytes: [UInt8], flags: UInt32 = 0) -> UInt64 {
        var command: UInt64 = 0
        let status = bytes.withUnsafeBufferPointer {
            cyrinx_link_send(link, $0.baseAddress, $0.count, flags, &command)
        }
        precondition(status == CYRINX_STATUS_OK, "send enqueue failed: \(status)")
        return command
    }

    @discardableResult
    func cancel(_ transfer: UInt64) -> UInt64 {
        var command: UInt64 = 0
        _ = cyrinx_link_cancel(link, transfer, &command)
        return command
    }

    func claim(_ transfer: UInt64) -> [UInt8]? {
        var length = 0
        var status = cyrinx_link_claim(link, transfer, nil, 0, &length)
        if status == CYRINX_STATUS_ERR_NOT_FOUND { return nil }
        if status == CYRINX_STATUS_OK { return [] }  // an empty message: claimed by that call
        var bytes = [UInt8](repeating: 0, count: max(length, 1))
        status = bytes.withUnsafeMutableBufferPointer {
            cyrinx_link_claim(link, transfer, $0.baseAddress, $0.count, &length)
        }
        return status == CYRINX_STATUS_OK ? Array(bytes.prefix(length)) : nil
    }

    func snapshot() -> cyrinx_link_snapshot_t {
        var snapshot = cyrinx_link_snapshot_t()
        snapshot.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_LINK_ABI_VERSION
        _ = cyrinx_link_snapshot(link, &snapshot)
        return snapshot
    }

    // MARK: Event queries

    func connection(_ state: UInt32) -> cyrinx_link_event_t? {
        events.first { $0.kind == CYRINX_LINK_EVENT_CONNECTION && $0.state == state }
    }

    var isConnected: Bool {
        guard let last = events.last(where: { $0.kind == CYRINX_LINK_EVENT_CONNECTION }) else { return false }
        return last.state == CYRINX_LINK_CONNECTION_ACTIVE
    }

    func transfers(direction: UInt32) -> [cyrinx_link_event_t] {
        events.filter { $0.kind == CYRINX_LINK_EVENT_TRANSFER && $0.direction == direction }
    }

    func terminal(direction: UInt32) -> [cyrinx_link_event_t] {
        transfers(direction: direction).filter { $0.state == CYRINX_LINK_TRANSFER_TERMINAL }
    }

    /// The transfer states of one transfer, in order.
    func states(of transfer: UInt64) -> [UInt32] {
        events.filter { $0.kind == CYRINX_LINK_EVENT_TRANSFER && $0.transfer == transfer }.map(\.state)
    }

    func accepted(command: UInt64) -> cyrinx_link_event_t? {
        events.first {
            $0.kind == CYRINX_LINK_EVENT_TRANSFER && $0.command == command
                && $0.state == CYRINX_LINK_TRANSFER_ACCEPTED
        }
    }
}

enum LinkTestError: Error { case create(Int32) }

/// A seeded virtual acoustic channel between two links, driven only by the
/// sample clock: each step, both endpoints render `chunk` samples, each
/// capture is the other's rendering (delayed, resampled for a clock offset,
/// with one echo, noise and optional lost spans) plus its own rendering's
/// echo, and both are serviced.
final class LinkVirtualChannel {
    struct Options {
        var seed: UInt64 = 1
        var chunk = 960
        var delay = 480  // samples, A->B and B->A
        var gain: Float = 0.5
        var echoDelay = 1200
        var echoGain: Float = 0.15
        var selfDelay = 96  // own speaker to own microphone
        var selfGain: Float = 0.4
        var noiseRMS: Float = 0.002
        /// Clock offset of B relative to A, parts per million (B's sample n is A's n * (1 + ppm)).
        var clockPPM = 0.0
    }

    let a: LinkEndpoint
    let b: LinkEndpoint
    let options: Options
    private var rng: UInt64
    /// Seeded unit-variance Gaussian noise, read at a different offset for each direction.
    private var noise: [Float] = []
    private static let noiseLength = 1 << 17
    private(set) var position = 0  // samples rendered by each endpoint
    /// Spans of a sender's render clock replaced by silence before they reach the other end.
    var lostSpansFromA: [Range<Int>] = []
    var lostSpansFromB: [Range<Int>] = []
    /// Samples added to B's capture from the next step on (a forged sender), consumed in order.
    var injectIntoB: [Float] = [] {
        didSet { injectedB = 0 }
    }
    private var injectedB = 0
    var injectionPending: Bool { injectedB < injectIntoB.count }

    init(a: LinkEndpoint, b: LinkEndpoint, options: Options = .init()) {
        self.a = a
        self.b = b
        self.options = options
        rng = options.seed ^ 0xA5A5_5A5A_1234_5678
        noise = (0..<Self.noiseLength).map { _ in gaussian() }
    }

    private func nextUniform() -> Double {
        rng &+= 0x9E37_79B9_7F4A_7C15
        var z = rng
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return (Double(z >> 11) + 0.5) / Double(1 << 53)
    }

    private func gaussian() -> Float {
        let u1 = nextUniform()
        let u2 = nextUniform()
        return Float((-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2))
    }

    /// The far end's rendering at fractional position `t` of its clock, 0 outside what exists.
    private func sample(_ source: UnsafeBufferPointer<Float>, at t: Double, lost: [Range<Int>]) -> Float {
        guard t >= 0 else { return 0 }
        let i = Int(t)
        guard i + 1 < source.count else { return 0 }
        if !lost.isEmpty {
            for span in lost where span.contains(i) || span.contains(i + 1) { return 0 }
        }
        let frac = Float(t - Double(i))
        return source[i] * (1 - frac) + source[i + 1] * frac
    }

    // swiftlint:disable:next function_parameter_count
    private func captureFor(
        _ own: UnsafeBufferPointer<Float>, far: UnsafeBufferPointer<Float>, start: Int, count: Int,
        farRate: Double, lost: [Range<Int>], noiseOffset: Int
    ) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        let mask = Self.noiseLength - 1
        for k in 0..<count {
            let n = start + k
            var value: Float = 0
            let direct = Double(n - options.delay) * farRate
            value += options.gain * sample(far, at: direct, lost: lost)
            let echo = Double(n - options.delay - options.echoDelay) * farRate
            value += options.echoGain * sample(far, at: echo, lost: lost)
            let selfIndex = n - options.selfDelay
            if selfIndex >= 0 && selfIndex < own.count {
                value += options.selfGain * own[selfIndex]
            }
            if options.noiseRMS > 0 {
                value += options.noiseRMS * noise[(n + noiseOffset) & mask]
            }
            out[k] = value
        }
        return out
    }

    func step() {
        let count = options.chunk
        a.render(count)
        b.render(count)
        let start = position
        position += count
        let rateBtoA = 1.0 + options.clockPPM * 1e-6
        let rateAtoB = 1.0 / rateBtoA
        let captureA = a.rendered.withUnsafeBufferPointer { own in
            b.rendered.withUnsafeBufferPointer { far in
                captureFor(
                    own, far: far, start: start, count: count, farRate: rateBtoA, lost: lostSpansFromB,
                    noiseOffset: 0)
            }
        }
        let captureB = b.rendered.withUnsafeBufferPointer { own in
            a.rendered.withUnsafeBufferPointer { far in
                captureFor(
                    own, far: far, start: start, count: count, farRate: rateAtoB, lost: lostSpansFromA,
                    noiseOffset: 40503)
            }
        }
        var mixedB = captureB
        if injectedB < injectIntoB.count {
            for k in 0..<count where injectedB < injectIntoB.count {
                mixedB[k] += injectIntoB[injectedB]
                injectedB += 1
            }
        }
        a.capture(a.channelCount == 2 ? captureA.flatMap { [$0, $0] } : captureA)
        b.capture(b.channelCount == 2 ? mixedB.flatMap { [$0, $0] } : mixedB)
        a.service()
        b.service()
    }

    /// Run until `done` holds or `seconds` of audio have passed. Returns whether `done` held.
    @discardableResult
    func run(seconds: Double, until done: () -> Bool = { false }) -> Bool {
        let limit = position + Int(seconds * 48000)
        while position < limit {
            step()
            if done() { return true }
        }
        return done()
    }
}

/// Configuration shared by the live-link tests: profile 12 from A (the Mac's
/// default) and 14 from B (the phone's), with discovery timings shortened so a
/// test spends less audio on beacons.
func liveLinkConfig(
    _ config: inout cyrinx_link_config_t, seed: UInt64, txProfile: UInt32, rxProfile: UInt32
) {
    config.random_seed = seed
    config.tx_profile_id = txProfile
    config.rx_profile_id = rxProfile
    config.beacon_interval_ticks = 5000
    config.beacon_jitter_ticks = 5000
}

func makeLinkPair(
    seed: UInt64, options: LinkVirtualChannel.Options? = nil,
    configureA: (inout cyrinx_link_config_t) -> Void = { _ in },
    configureB: (inout cyrinx_link_config_t) -> Void = { _ in }
) throws -> LinkVirtualChannel {
    let a = try LinkEndpoint(name: "A") {
        liveLinkConfig(&$0, seed: seed &* 2 &+ 1, txProfile: 12, rxProfile: 14)
        configureA(&$0)
    }
    let b = try LinkEndpoint(name: "B") {
        liveLinkConfig(&$0, seed: seed &* 2 &+ 2, txProfile: 14, rxProfile: 12)
        configureB(&$0)
    }
    var channelOptions = options ?? .init()
    channelOptions.seed = seed
    return LinkVirtualChannel(a: a, b: b, options: channelOptions)
}

func describe(_ event: cyrinx_link_event_t) -> String {
    // swiftlint:disable trailing_comma
    let kinds = [
        1: "lifecycle", 2: "peer-found", 3: "peer-lost", 4: "connection", 5: "transfer", 6: "rejected",
        7: "events-lost",
    ]
    // swiftlint:enable trailing_comma
    let kind = kinds[Int(event.kind)] ?? "\(event.kind)"
    return "t=\(event.tick) \(kind) state=\(event.state) outcome=\(event.outcome) reason=\(event.reason) "
        + "dir=\(event.direction) role=\(event.role) transfer=\(event.transfer) mask=\(event.fragment_mask) "
        + "bytes=\(event.bytes) peer=\(event.peer_wire_id)"
}
