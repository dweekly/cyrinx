// Run one live link (cyrinx_link.h) on the Mac's default input and output devices: discover a
// peer, settle roles, and exchange a message, all decoded and encoded on the Mac.
//
//   swift run -c release cyrinx-air-link [--send-text TEXT | --send-file PATH] [--speakers left|right|both]
//       [--capture automatic|mono|stereo] [--seconds S] [--out DIR] [--bearer frame|mfsk]
//       [--geometry s120|s240|s360|compact]
//       [--tx-profile ID] [--rx-profile ID] [--second-rx-profile ID] [--seed N] [--best-effort] [--linger S]
//   swift run cyrinx-air-link --dry-run [--dry-run-peer phone|mac] [--send-text TEXT] [--seconds S]
//       [--out DIR] [--bearer ...]
//
// Prints one line per link event (lifecycle, peers, connection, each transfer state) with the
// message's SHA-256, writes the same as JSON lines to DIR/events.jsonl, every received message
// to DIR/received-<transfer>.bin and a DIR/summary.json. Exit status: 0 when at least one
// message was delivered (received here, or confirmed by the peer's receipt), 1 when none was,
// 2 when an argument, the message or the audio route was refused, 3 when an output file could
// not be written (DIR must be new or empty). Without --dry-run this plays and records sound: run it only
// at an acoustic bench you own. --dry-run joins two links in this process through a simulated
// channel (a delay, an echo, noise) and plays nothing.
//
// Once both messages are done (or after --seconds) a live run waits --linger seconds and then
// disconnects, which first sends the receipt the peer may still wait for. That can take more
// than one turn, so a run can last up to about 100 s longer than --seconds.
import CCyrinx
import CryptoKit
import Cyrinx
import Foundation

struct Usage: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct Options {
    var text: String?
    var file: String?
    var speakers = SpeakerRouting.default
    var capture = CaptureLayout.automatic
    var seconds = 120.0
    var out: String?
    var bearer = CYRINX_LINK_BEARER_FRAME
    /// Control-bearer geometry; nil keeps the link's default (S240_K165).
    var geometry: UInt32?
    var txProfile: UInt32 = 12
    var rxProfile: UInt32 = 14
    /// A second profile to listen for, or 0 for none.
    var secondRxProfile: UInt32 = 12
    var seed: UInt64?
    var bestEffort = false
    var linger = 6.0
    var dryRun = false
    /// The other end of a dry run: a phone, on the Android defaults, or another Mac like this one.
    enum DryRunPeer { case phone, mac }
    var dryRunPeer = DryRunPeer.phone

    // swiftlint:disable trailing_comma
    private static let names: Set<String> = [
        "--send-text", "--send-file", "--speakers", "--capture", "--seconds", "--out", "--bearer", "--geometry",
        "--tx-profile", "--rx-profile", "--seed", "--best-effort", "--linger", "--dry-run", "--help", "-h",
    ]
    // swiftlint:enable trailing_comma

    init(_ arguments: [String]) throws {
        var index = 1
        var secondGiven = false
        var rxGiven = false
        func value() throws -> String {
            index += 1
            // An option's name is never taken as a value: `--send-text --dry-run` must not go on the air.
            guard index < arguments.count, !Self.names.contains(arguments[index]) else {
                throw Usage("missing value for \(arguments[index - 1])")
            }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--send-text": text = try value()
            case "--send-file": file = try value()
            case "--speakers":
                guard let routing = SpeakerRouting(rawValue: try value()) else {
                    throw Usage("--speakers left|right|both")
                }
                speakers = routing
            case "--capture":
                guard let layout = CaptureLayout(rawValue: try value()) else {
                    throw Usage("--capture automatic|mono|stereo")
                }
                capture = layout
            case "--seconds": seconds = try duration(try value(), "--seconds")
            case "--out": out = try value()
            case "--bearer":
                switch try value() {
                case "frame": bearer = CYRINX_LINK_BEARER_FRAME
                case "mfsk": bearer = CYRINX_LINK_BEARER_MFSK
                default: throw Usage("--bearer frame|mfsk")
                }
            case "--geometry":
                switch try value() {
                case "s120": geometry = CYRINX_CONTROL_GEOMETRY_S120_K45
                case "s240": geometry = CYRINX_CONTROL_GEOMETRY_S240_K165
                case "s360": geometry = CYRINX_CONTROL_GEOMETRY_S360_K285
                case "compact": geometry = CYRINX_CONTROL_GEOMETRY_COMPACT
                default: throw Usage("--geometry s120|s240|s360|compact")
                }
            case "--tx-profile": txProfile = try number(try value(), "--tx-profile")
            case "--rx-profile":
                rxProfile = try number(try value(), "--rx-profile")
                rxGiven = true
            case "--second-rx-profile":
                secondRxProfile = try number(try value(), "--second-rx-profile")
                secondGiven = true
            case "--dry-run-peer":
                switch try value() {
                case "phone": dryRunPeer = .phone
                case "mac": dryRunPeer = .mac
                default: throw Usage("--dry-run-peer phone|mac")
                }
            case "--seed": seed = try number(try value(), "--seed")
            case "--best-effort": bestEffort = true
            case "--linger": linger = try duration(try value(), "--linger", allowZero: true)
            case "--dry-run": dryRun = true
            case "--help", "-h": throw Usage("")
            default: throw Usage("unknown argument \(arguments[index])")
            }
            index += 1
        }
        // Naming the profile to listen for means that one alone, unless a second is named too.
        if rxGiven && !secondGiven { secondRxProfile = 0 }
        if text != nil && file != nil { throw Usage("give at most one of --send-text and --send-file") }
        if geometry != nil && bearer != CYRINX_LINK_BEARER_MFSK { throw Usage("--geometry needs --bearer mfsk") }
        if let text, text.utf8.count > maxMessageBytes {
            throw Usage("--send-text is over the \(maxMessageBytes)-byte message limit")
        }
        if let text, text.isEmpty { throw Usage("--send-text is empty; leave it out to send nothing") }
    }

    /// The message to send, checked against the limit before anything starts.
    func message() -> [UInt8]? {
        if let text { return Array(text.utf8) }
        if let file {
            guard let handle = FileHandle(forReadingAtPath: file) else { fail("cannot read \(file)", code: 2) }
            defer { try? handle.close() }
            let data: Data
            do { data = try handle.read(upToCount: maxMessageBytes + 1) ?? Data() } catch {
                fail("cannot read \(file): \(error)", code: 2)
            }
            if data.isEmpty { fail("\(file) is empty; a message has at least one byte", code: 2) }
            if data.count > maxMessageBytes { fail("\(file) is over the \(maxMessageBytes)-byte message limit", code: 2) }
            return [UInt8](data)
        }
        return nil
    }
}

/// The largest message the tool configures its links for.
let maxMessageBytes = 32768

/// A whole number, or a usage error naming the option.
func number<T: FixedWidthInteger>(_ text: String, _ option: String) throws -> T {
    guard let value = T(text) else { throw Usage("\(option) needs a whole number, got \(text)") }
    return value
}

/// A finite number of seconds, at most a day, positive unless zero is allowed.
func duration(_ text: String, _ option: String, allowZero: Bool = false) throws -> Double {
    guard let value = Double(text), value.isFinite, value <= 86_400, allowZero ? value >= 0 : value > 0 else {
        throw Usage("\(option) needs a finite number of seconds\(allowZero ? "" : " above zero"), at most 86400")
    }
    return value
}

func say(_ line: String) {
    print(line)
    fflush(stdout)
}

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("cyrinx-air-link: " + message + "\n").utf8))
    exit(code)
}

func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

func sha256(_ bytes: [UInt8]) -> String { hex(SHA256.hash(data: Data(bytes))) }

let kindNames: [UInt32: String] = [
    CYRINX_LINK_EVENT_LIFECYCLE: "lifecycle", CYRINX_LINK_EVENT_PEER_FOUND: "peer-found",
    CYRINX_LINK_EVENT_PEER_LOST: "peer-lost", CYRINX_LINK_EVENT_CONNECTION: "connection",
    CYRINX_LINK_EVENT_TRANSFER: "transfer", CYRINX_LINK_EVENT_COMMAND_REJECTED: "rejected",
    CYRINX_LINK_EVENT_EVENTS_LOST: "events-lost"
]
let lifecycleNames = ["stopped", "starting", "running", "stopping", "failed"]
let connectionNames = ["none", "establishing", "active", "closed", "failed"]
let roleNames = ["none", "initiator", "responder"]
let transferNames = ["none", "accepted", "rendering", "rendered", "awaiting-receipt", "receiving", "terminal"]
let outcomeNames = [
    "none", "best-effort-complete", "receipt-confirmed", "received", "partial", "failed", "cancelled", "unconfirmed",
]

func name(_ table: [String], _ value: UInt32) -> String {
    Int(value) < table.count ? table[Int(value)] : String(value)
}

/// One link, its events and the files it writes.
final class Endpoint {
    let link: OpaquePointer
    let label: String
    let directory: URL?
    private var log: FileHandle?
    var message: [UInt8]?
    let flags: UInt32
    var sentCommand: UInt64 = 0
    var outboundOutcome: UInt32?
    var outboundSHA: String?
    var inbound: [(outcome: UInt32, sha: String, bytes: UInt64)] = []
    var connectedAt: UInt64?
    var discoveredAt: UInt64?
    var role: UInt32 = 0
    var stopped = false
    /// The current connection is establishing or active.
    var connectionLive = false
    var lastTick: UInt64 = 0

    init(label: String, config: inout cyrinx_link_config_t, directory: URL?, message: [UInt8]?, flags: UInt32) {
        var out: OpaquePointer?
        let status = cyrinx_link_create(&config, &out)
        guard status == CYRINX_STATUS_OK, let out else {
            fail("the link settings were refused: status \(status)", code: 2)
        }
        link = out
        self.label = label
        self.directory = directory
        self.message = message
        self.flags = flags
        if let directory {
            let path = directory.appendingPathComponent("events.jsonl")
            guard FileManager.default.createFile(atPath: path.path, contents: nil),
                let handle = try? FileHandle(forWritingTo: path)
            else { fail("cannot write \(path.path)", code: 3) }
            log = handle
        }
    }

    deinit { cyrinx_link_destroy(link) }

    var delivered: Bool {
        outboundOutcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED
            || inbound.contains { $0.outcome == CYRINX_LINK_OUTCOME_RECEIVED }
    }

    /// Service the link, handle and print every event. Sends the message once connected.
    func service() {
        _ = cyrinx_link_service(link)
        var event = cyrinx_link_event_t()
        while true {
            event.struct_size = CYRINX_LINK_EVENT_V1_SIZE
            event.abi_version = CYRINX_LINK_ABI_VERSION
            guard cyrinx_link_poll_event(link, &event) == CYRINX_STATUS_OK else { break }
            handle(event)
        }
    }

    private func handle(_ e: cyrinx_link_event_t) {
        lastTick = e.tick
        var fields: [(String, String)] = [("t_ms", String(e.tick)), ("kind", kindNames[e.kind] ?? String(e.kind))]
        var record: [String: Any] = ["end": label, "t_ms": e.tick, "kind": kindNames[e.kind] ?? String(e.kind)]
        func add(_ key: String, _ value: Any) {
            fields.append((key, "\(value)"))
            record[key] = value
        }
        switch e.kind {
        case CYRINX_LINK_EVENT_LIFECYCLE:
            add("state", name(lifecycleNames, e.state))
            add("reason", e.reason)
            if e.state == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue { stopped = true }
        case CYRINX_LINK_EVENT_PEER_FOUND, CYRINX_LINK_EVENT_PEER_LOST:
            add("peer", String(format: "%08x", e.peer_wire_id))
            add("local", String(format: "%08x", e.local_wire_id))
            if e.kind == CYRINX_LINK_EVENT_PEER_FOUND && discoveredAt == nil { discoveredAt = e.tick }
        case CYRINX_LINK_EVENT_CONNECTION:
            add("state", name(connectionNames, e.state))
            add("role", name(roleNames, e.role))
            add("peer", String(format: "%08x", e.peer_wire_id))
            add("local", String(format: "%08x", e.local_wire_id))
            add("reason", e.reason)
            role = e.role
            connectionLive =
                e.state == CYRINX_LINK_CONNECTION_ACTIVE || e.state == CYRINX_LINK_CONNECTION_ESTABLISHING
            if e.state == CYRINX_LINK_CONNECTION_ACTIVE {
                if connectedAt == nil { connectedAt = e.tick }
                sendOnce()
            }
        case CYRINX_LINK_EVENT_TRANSFER:
            let direction = e.direction == CYRINX_LINK_DIRECTION_OUTBOUND ? "out" : "in"
            add("dir", direction)
            add("transfer", e.transfer)
            add("state", name(transferNames, e.state))
            if e.state == CYRINX_LINK_TRANSFER_TERMINAL {
                add("outcome", name(outcomeNames, e.outcome))
                add("reason", e.reason)
            }
            add("bytes", e.bytes)
            add("fragments", "\(e.fragments_valid)/\(e.fragments_total)")
            add("mask", String(format: "0x%x", e.fragment_mask))
            if e.sample_end > 0 { add("samples", "\(e.sample_first)..\(e.sample_end)") }
            let digest = withUnsafeBytes(of: e.sha256) { hex($0) }
            let known = digest != String(repeating: "0", count: 64)
            if known { add("sha256", digest) }
            if e.state == CYRINX_LINK_TRANSFER_TERMINAL && e.direction == CYRINX_LINK_DIRECTION_OUTBOUND {
                outboundOutcome = e.outcome
                outboundSHA = known ? digest : nil
            }
            if e.state == CYRINX_LINK_TRANSFER_TERMINAL && e.direction == CYRINX_LINK_DIRECTION_INBOUND {
                inbound.append((e.outcome, known ? digest : "", e.bytes))
                if e.outcome == CYRINX_LINK_OUTCOME_RECEIVED { claim(e.transfer, bytes: e.bytes, add: add) }
            }
        case CYRINX_LINK_EVENT_COMMAND_REJECTED:
            add("command", e.command)
            add("status", e.status)
            add("reason", e.reason)
        default:
            add("value", e.value)
        }
        // Peer-supplied text reaches the terminal only escaped; the JSON log keeps it raw (the
        // serializer escapes it there).
        say("[\(label)] " + fields.map { "\($0.0)=\(LiveLinkText.terminalSafe($0.1))" }.joined(separator: " "))
        if let log {
            guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else {
                fail("cannot serialize an event", code: 3)
            }
            do { try log.write(contentsOf: data + Data("\n".utf8)) } catch {
                fail("cannot write the event log: \(error)", code: 3)
            }
        }
    }

    private func claim(_ transfer: UInt64, bytes expected: UInt64, add: (String, Any) -> Void) {
        // One claim, sized from the event: a claim removes the entry, an empty one included.
        var length = 0
        var bytes = [UInt8](repeating: 0, count: max(Int(clamping: expected), 1))
        let status = bytes.withUnsafeMutableBufferPointer {
            cyrinx_link_claim(link, transfer, $0.baseAddress, $0.count, &length)
        }
        guard status == CYRINX_STATUS_OK else {
            add("claim_status", status)
            return
        }
        bytes = Array(bytes.prefix(length))
        add("claimed_sha256", sha256(bytes))
        if let text = String(bytes: bytes, encoding: .utf8), text.count <= 200 { add("text", text) }
        if let directory {
            let path = directory.appendingPathComponent("received-\(transfer).bin")
            do { try Data(bytes).write(to: path) } catch { fail("cannot write \(path.path): \(error)", code: 3) }
        }
    }

    private func sendOnce() {
        guard let message, sentCommand == 0 else { return }
        let status = message.withUnsafeBufferPointer {
            cyrinx_link_send(link, $0.baseAddress, $0.count, flags, &sentCommand)
        }
        if status != CYRINX_STATUS_OK { fail("cyrinx_link_send: status \(status)") }
        say("[\(label)] send bytes=\(message.count) sha256=\(sha256(message))")
    }

    /// Done sending and receiving what this run expects.
    func finished(expectInbound: Bool) -> Bool {
        let sendDone = message == nil || outboundOutcome != nil
        let receiveDone = !expectInbound || !inbound.isEmpty
        return sendDone && receiveDone
    }

    func summary(seed: UInt64) -> [String: Any] {
        var s: [String: Any] = [
            "end": label, "seed": seed, "delivered": delivered, "role": name(roleNames, role),
            "inbound": inbound.map { ["outcome": name(outcomeNames, $0.outcome), "sha256": $0.sha, "bytes": $0.bytes] }
        ]
        if let discoveredAt { s["discovered_ms"] = discoveredAt }
        if let connectedAt { s["connected_ms"] = connectedAt }
        if let message { s["sent_sha256"] = sha256(message); s["sent_bytes"] = message.count }
        if let outboundOutcome { s["outbound_outcome"] = name(outcomeNames, outboundOutcome) }
        var snapshot = cyrinx_link_snapshot_t()
        snapshot.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_LINK_ABI_VERSION
        if cyrinx_link_snapshot(link, &snapshot) == CYRINX_STATUS_OK {
            s["frames_received"] = snapshot.frames_received
            s["self_frames_gated"] = snapshot.self_frames_gated
            s["self_frames_by_id"] = snapshot.self_frames_by_id
            s["frames_unparsed"] = snapshot.frames_unparsed
            s["fragments_damaged"] = snapshot.fragments_damaged
            s["transmissions"] = snapshot.transmissions
            s["receiver_overflows"] = snapshot.receiver_overflows
            s["render_underruns"] = snapshot.render_underruns
        }
        return s
    }
}

func writeSummary(_ value: Any, to directory: URL?) {
    guard let directory else { return }
    let path = directory.appendingPathComponent("summary.json")
    do {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: path)
    } catch { fail("cannot write \(path.path): \(error)", code: 3) }
}

func makeConfig(_ options: Options, seed: UInt64, tx: UInt32, rx: UInt32, second: UInt32, channels: Int)
    -> cyrinx_link_config_t
{
    var config = cyrinx_link_config_t()
    cyrinx_link_config_init(&config)
    config.bearer = options.bearer
    if let geometry = options.geometry { config.control_geometry = geometry }
    config.tx_profile_id = tx
    config.rx_profile_id = rx
    config.second_rx_profile_id = second
    config.channel_count = UInt32(channels)
    config.random_seed = seed
    config.max_message_bytes = UInt32(maxMessageBytes)
    return config
}

/// The run's output directory: created if missing, refused if it already holds anything, so a file
/// from an earlier run cannot pass for evidence of this one.
func outputDirectory(_ options: Options) -> URL? {
    guard let out = options.out else { return nil }
    let url = URL(fileURLWithPath: out)
    do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch {
        fail("cannot create \(out): \(error)", code: 3)
    }
    let existing = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? ["?"]
    if !existing.isEmpty { fail("\(out) is not empty; give each run a new directory", code: 3) }
    return url
}

func makeDirectory(_ url: URL) {
    do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) } catch {
        fail("cannot create \(url.path): \(error)", code: 3)
    }
}

func randomSeed() -> UInt64 {
    var generator = SystemRandomNumberGenerator()
    return generator.next() | 1
}

// MARK: - Dry run: two links in this process

/// A simple simulated channel: each end hears the other's rendering 10 ms late at half
/// amplitude, a 25 ms echo, its own rendering, and a little noise.
func dryRun(_ options: Options) -> Int32 {
    let directory = outputDirectory(options)
    let seed = options.seed ?? 1
    // Two distinct nonzero seeds, with wrapping arithmetic for any 64-bit seed.
    let seedA = seed &* 2 &+ 1  // odd, so never zero
    let seedB = seedA &+ 1 == 0 ? 2 : seedA &+ 1
    let aDir = directory?.appendingPathComponent("mac")
    let bDir = directory?.appendingPathComponent("peer")
    for dir in [aDir, bDir].compactMap({ $0 }) { makeDirectory(dir) }
    var aConfig = makeConfig(
        options, seed: seedA, tx: options.txProfile, rx: options.rxProfile, second: options.secondRxProfile, channels: 1)
    // The peer runs on its own defaults, not on this end's settings swapped, so a dry run fails
    // when the two would not hear each other. The phone's are LinkCommands.kt's.
    guard let mac = try? Options([]) else { return 2 }
    let peer: (tx: UInt32, rx: UInt32, second: UInt32) =
        options.dryRunPeer == .phone ? (14, 12, 14) : (mac.txProfile, mac.rxProfile, mac.secondRxProfile)
    var bConfig = makeConfig(options, seed: seedB, tx: peer.tx, rx: peer.rx, second: peer.second, channels: 1)
    let flags = options.bestEffort ? CYRINX_LINK_SEND_BEST_EFFORT : 0
    let a = Endpoint(
        label: "mac", config: &aConfig, directory: aDir,
        message: options.message() ?? Array("hello from the Mac (dry run)".utf8), flags: flags)
    let b = Endpoint(
        label: "peer", config: &bConfig, directory: bDir, message: Array("hello back (dry run)".utf8), flags: flags)
    say("dry run: two links in one process, simulated channel; tx \(options.txProfile) "
        + "rx \(options.rxProfile),\(options.secondRxProfile); peer tx \(peer.tx) rx \(peer.rx),\(peer.second)")
    _ = cyrinx_link_start(a.link, nil)
    _ = cyrinx_link_start(b.link, nil)
    let chunk = 960
    var renderedA: [Float] = []
    var renderedB: [Float] = []
    var noise = seed
    func next() -> Float {
        noise = noise &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(Int64(bitPattern: noise) >> 40) / Float(1 << 23) * 0.002
    }
    // Only the last `history` samples are kept: the longest delay is 1680.
    let history = 4096
    var base = 0  // render position of renderedA[0] and renderedB[0]
    func hear(_ far: [Float], _ own: [Float], _ n: Int) -> Float {
        var v = next()
        func tap(_ source: [Float], _ delay: Int, _ gain: Float) -> Float {
            let i = n - delay - base
            return n >= delay && i >= 0 && i < source.count ? gain * source[i] : 0
        }
        v += tap(far, 480, 0.5) + tap(far, 1680, 0.15) + tap(own, 96, 0.4)
        return v
    }
    let limit = Int(options.seconds * 48000)
    let lingerSamples = Int(options.linger * 48000)
    var doneAt: Int?
    var position = 0
    while position < limit {
        var outA = [Float](repeating: 0, count: chunk)
        var outB = [Float](repeating: 0, count: chunk)
        _ = outA.withUnsafeMutableBufferPointer { cyrinx_link_render(a.link, $0.baseAddress, chunk) }
        _ = outB.withUnsafeMutableBufferPointer { cyrinx_link_render(b.link, $0.baseAddress, chunk) }
        renderedA += outA
        renderedB += outB
        let capA = (0..<chunk).map { hear(renderedB, renderedA, position + $0) }
        let capB = (0..<chunk).map { hear(renderedA, renderedB, position + $0) }
        _ = capA.withUnsafeBufferPointer { cyrinx_link_push_capture(a.link, $0.baseAddress, chunk) }
        _ = capB.withUnsafeBufferPointer { cyrinx_link_push_capture(b.link, $0.baseAddress, chunk) }
        position += chunk
        if renderedA.count > history + chunk {
            let drop = renderedA.count - history
            renderedA.removeFirst(drop)
            renderedB.removeFirst(drop)
            base += drop
        }
        a.service()
        b.service()
        if doneAt == nil && a.finished(expectInbound: true) && b.finished(expectInbound: true) { doneAt = position }
        if let doneAt, position - doneAt >= lingerSamples { break }
    }
    writeSummary(["seed": seed, "simulated_seconds": Double(position) / 48000,
                  "ends": [a.summary(seed: seedA), b.summary(seed: seedB)]], to: directory)
    let ok = a.delivered || b.delivered  // as documented: at least one message delivered
    say("dry run: simulated \(String(format: "%.1f", Double(position) / 48000)) s; mac delivered=\(a.delivered) peer delivered=\(b.delivered)")
    return ok ? 0 : 1
}

// MARK: - Live

#if os(macOS)
func live(_ options: Options) -> Int32 {
    let route: StreamAudioRoute
    do { route = try LiveLinkAudioIO.plan(speakers: options.speakers, capture: options.capture) } catch {
        fail("audio route refused: \(error)", code: 2)
    }
    say("route: \(route.summary)")
    let seed = options.seed ?? randomSeed()
    let directory = outputDirectory(options)
    var config = makeConfig(
        options, seed: seed, tx: options.txProfile, rx: options.rxProfile, second: options.secondRxProfile,
        channels: route.captureChannels.count)
    let endpoint = Endpoint(
        label: "mac", config: &config, directory: directory, message: options.message(),
        flags: options.bestEffort ? CYRINX_LINK_SEND_BEST_EFFORT : 0)
    say("link: bearer \(options.bearer == CYRINX_LINK_BEARER_MFSK ? "mfsk" : "frame") tx \(options.txProfile) "
        + "rx \(options.rxProfile),\(options.secondRxProfile) channels \(route.captureChannels.count) seed \(seed) "
        + "geometry \(config.control_geometry)")
    let audio: LiveLinkAudioIO
    do {
        audio = try LiveLinkAudioIO(link: endpoint.link, route: route)
        try audio.start()
    } catch { fail("audio start failed: \(error)", code: 2) }
    _ = cyrinx_link_start(endpoint.link, nil)
    let started = Date()
    var doneAt: Date?
    while Date().timeIntervalSince(started) < options.seconds {
        endpoint.service()
        if doneAt == nil && endpoint.finished(expectInbound: true) { doneAt = Date() }
        if let doneAt, Date().timeIntervalSince(doneAt) >= options.linger { break }
        Thread.sleep(forTimeInterval: 0.01)
    }
    func serve(atMost seconds: Double, while condition: () -> Bool) {
        let from = Date()
        while condition() && Date().timeIntervalSince(from) < seconds {
            endpoint.service()
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
    // Disconnect before stopping. The peer may still wait for the receipt of its last message, which
    // goes out in this end's next turn: a disconnect sends it first, a stop does not. The engine gives
    // up by itself, after at most 61 s with profiles 12 and 14 and 83 s with the slower control
    // format. Then half a second for what the speaker still holds, an allowance, not a measurement.
    if endpoint.connectionLive {
        _ = cyrinx_link_disconnect(endpoint.link, nil)
        serve(atMost: 90) { endpoint.connectionLive }
        serve(atMost: 0.5) { true }
    }
    // Stop the link while audio still runs, so the transmitter drains and stop completes.
    _ = cyrinx_link_stop(endpoint.link, nil)
    serve(atMost: 10) { !endpoint.stopped }
    audio.stop()
    let counters = audio.counters()
    var summary = endpoint.summary(seed: seed)
    summary["route"] = route.summary
    summary["capture_frames"] = counters.captureFrames
    summary["render_frames"] = counters.renderFrames
    summary["capture_overflow_calls"] = counters.captureOverflowCalls
    summary["capture_timestamp_gaps"] = counters.captureTimestampGaps
    summary["seconds"] = Date().timeIntervalSince(started)
    writeSummary(summary, to: directory)
    say("summary: delivered=\(endpoint.delivered) outbound=\(endpoint.outboundOutcome.map { name(outcomeNames, $0) } ?? "none") "
        + "inbound=\(endpoint.inbound.map { name(outcomeNames, $0.outcome) })")
    return endpoint.delivered ? 0 : 1
}
#else
// The live device path is macOS-only (LiveLinkAudioIO); elsewhere only --dry-run runs.
func live(_ options: Options) -> Int32 {
    fail("live mode needs the Mac's audio devices; use --dry-run", code: 2)
}
#endif

let options: Options
do { options = try Options(CommandLine.arguments) } catch let usage as Usage {
    if !usage.message.isEmpty { FileHandle.standardError.write(Data((usage.message + "\n").utf8)) }
    print("usage: cyrinx-air-link [--send-text TEXT | --send-file PATH] [--speakers left|right|both] "
        + "[--capture automatic|mono|stereo] [--seconds S] [--out DIR] [--bearer frame|mfsk] [--geometry s120|s240|s360|compact] "
        + "[--tx-profile ID] [--rx-profile ID] [--second-rx-profile ID] [--dry-run-peer phone|mac] [--seed N] [--best-effort] [--linger S] [--dry-run]")
    exit(usage.message.isEmpty ? 0 : 2)
} catch { fail("\(error)", code: 2) }

exit(options.dryRun ? dryRun(options) : live(options))
