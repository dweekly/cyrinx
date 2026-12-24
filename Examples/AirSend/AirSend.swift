// Transmit frames through the Mac's default output device with the C streaming transmitter (C3-14).
//
//   swift run cyrinx-air-send [--profile ID] [--speakers left|right|both] (--file PATH | --bytes N)
//       [--frames K] [--seed S] [--allow-resample] [--dry-run OUT.wav]
//
// Each frame's payload is printed with its SHA-256 over the whole frame payload (zero-filled to
// the profile's capacity), which is what cyrinx-air-receive hashes. --dry-run renders through
// the same real-time bridge into a WAV file (32-bit float, one channel per output channel) and
// plays nothing. Without --dry-run this plays sound: run it only at an acoustic bench you own.
import CryptoKit
import Cyrinx
import Foundation

#if os(macOS)

struct Options {
    var profileID: UInt32?
    var speakers = SpeakerRouting.default
    var file: String?
    var bytes: Int?
    var frames: Int?
    var seed: UInt64 = 1
    var allowResample = false
    var dryRun: String?

    init(_ arguments: [String]) throws {
        var index = 1
        func value() throws -> String {
            index += 1
            guard index < arguments.count else { throw Usage("missing value for \(arguments[index - 1])") }
            return arguments[index]
        }
        // An explicit value that does not parse is a usage error, never a silent default.
        func number<T: FixedWidthInteger>(_ type: T.Type, positive: Bool = false) throws -> T {
            let flag = arguments[index]
            let text = try value()
            guard let parsed = T(text), !positive || parsed > 0 else {
                throw Usage("\(flag) needs \(positive ? "a positive" : "an") integer, got \(text)")
            }
            return parsed
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--profile": profileID = try number(UInt32.self)
            case "--speakers":
                let text = try value()
                guard let routing = SpeakerRouting(rawValue: text) else { throw Usage("--speakers left|right|both") }
                speakers = routing
            case "--file": file = try value()
            case "--bytes": bytes = try number(Int.self)  // 0 is a valid payload; payloads() checks the range
            case "--frames": frames = try number(Int.self, positive: true)
            case "--seed": seed = try number(UInt64.self)
            case "--allow-resample": allowResample = true
            case "--dry-run": dryRun = try value()
            case "--help", "-h": throw Usage("")
            default: throw Usage("unknown argument \(arguments[index])")
            }
            index += 1
        }
        guard (file == nil) != (bytes == nil) else { throw Usage("give exactly one of --file and --bytes") }
    }
}

struct Usage: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

func say(_ line: String) {
    print(line)
    fflush(stdout)
}

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("cyrinx-air-send: " + message + "\n").utf8))
    exit(code)
}

func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

/// Profile 12 (long guard, scrambled, Mac to phone) once the registry has it; 8 until then.
func chooseProfile(_ requested: UInt32?) -> (BatchPHY.Profile, String) {
    if let requested {
        guard let profile = try? BatchPHY.Profile(id: requested) else { fail("profile \(requested) is not registered") }
        return (profile, "requested")
    }
    if let profile = try? BatchPHY.Profile(id: 12) { return (profile, "default for Mac to phone") }
    guard let profile = try? BatchPHY.Profile(id: 8) else { fail("profile 8 is not registered") }
    return (profile, "default; profile 12 is not registered in this build")
}

/// Payloads before zero fill, one per frame.
func payloads(_ options: Options, capacity: Int) -> [[UInt8]] {
    if let path = options.file {
        guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
        let bytes = [UInt8](data)
        var chunks = stride(from: 0, to: max(bytes.count, 1), by: capacity).map {
            Array(bytes[$0..<min($0 + capacity, bytes.count)])
        }
        if let frames = options.frames, frames > 0 {
            chunks = (0..<frames).map { chunks[$0 % chunks.count] }
        }
        return chunks
    }
    let count = options.bytes ?? capacity
    guard count >= 0, count <= capacity else { fail("--bytes must be 0...\(capacity) for this profile") }
    var state = options.seed
    return (0..<(options.frames ?? 1)).map { _ in
        (0..<count).map { _ in
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return UInt8(truncatingIfNeeded: z ^ (z >> 31))
        }
    }
}

func writeWAV(path: String, channels: [[Float]], rate: Int) throws {
    let frames = channels.first?.count ?? 0
    var data = Data()
    func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    let bytes = frames * channels.count * 4
    data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + bytes))
    data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(3)); put(UInt16(channels.count))
    put(UInt32(rate)); put(UInt32(rate * channels.count * 4)); put(UInt16(channels.count * 4)); put(UInt16(32))
    data.append(contentsOf: Array("data".utf8)); put(UInt32(bytes))
    for frame in 0..<frames {
        for channel in channels { put(channel[frame].bitPattern) }
    }
    try data.write(to: URL(fileURLWithPath: path))
}

func describeEvent(_ event: StreamTransmitter.Event, index: [UInt64: Int]) -> String? {
    let frame = index[event.message].map(String.init) ?? "?"
    switch event.kind {
    case .firstSample: return "first-sample frame=\(frame) message=\(event.message) sample=\(event.sampleIndex)"
    case .completed:
        return "completed frame=\(frame) message=\(event.message) frameSamples=\(event.renderedFirst)"
            + "+\(event.renderedCount) end=\(event.sampleIndex)"
    case .cancelled:
        return "cancelled frame=\(frame) message=\(event.message) rendered=\(event.renderedFirst)"
            + "+\(event.renderedCount)"
    default: return nil
    }
}

@main
struct AirSend {
    static func main() async {
        let options: Options
        do { options = try Options(CommandLine.arguments) } catch {
            let usage = "usage: cyrinx-air-send [--profile ID] [--speakers left|right|both] (--file PATH | --bytes N) "
                + "[--frames K] [--seed S] [--allow-resample] [--dry-run OUT.wav]"
            if let error = error as? Usage, !error.message.isEmpty { fail(error.message + "\n" + usage, code: 64) }
            say(usage)
            exit(0)
        }
        let (profile, why) = chooseProfile(options.profileID)
        say("profile=\(profile.id) (\(why)) scrambled=\(profile.isScrambled) capacity=\(profile.payloadByteCount) "
            + "frameSamples=\(profile.frameSampleCount) rate=\(profile.sampleRate)")
        let frames = payloads(options, capacity: profile.payloadByteCount)
        if !profile.isScrambled, frames.contains(where: { $0.count < profile.payloadByteCount }) {
            say("warning: zero fill on an unscrambled profile can lose the frame (docs/BATCH_PHY.md)")
        }
        for (index, payload) in frames.enumerated() {
            let full = payload + [UInt8](repeating: 0, count: profile.payloadByteCount - payload.count)
            say("frame=\(index) bytes=\(payload.count) sha256=\(hex(SHA256.hash(data: full)))")
        }

        let configuration = StreamAudioLink.Configuration(
            transmit: true, speakers: options.speakers, sampleRate: Double(profile.sampleRate),
            allowOutputResampling: options.allowResample)
        do {
            say("device: " + (try StreamAudioLink.plannedRoute(configuration)).summary)
        } catch {
            guard options.dryRun != nil else { fail("device check refused: \(error)", code: 2) }
            say("device check: a live run would be refused: \(error)")
        }

        if let path = options.dryRun {
            await dryRun(path: path, frames: frames, profile: profile, speakers: options.speakers)
        } else {
            await live(configuration: configuration, frames: frames, profile: profile)
        }
    }

    /// Renders through the real-time bridge into a WAV file; no device IO. The file is stereo, left then
    /// right, whatever channels the Mac's own output uses.
    static func dryRun(path: String, frames: [[UInt8]], profile: BatchPHY.Profile, speakers: SpeakerRouting) async {
        let outputs = 2
        let mask: UInt32 = speakers == .left ? 1 : speakers == .right ? 2 : 3
        do {
            let pump = try StreamAudioPump(receiver: nil, transmitter: StreamTransmitter())
            pump.outputChannelMask = mask
            pump.arm()
            var index: [UInt64: Int] = [:]
            var next = 0
            var finished = 0
            var channels = [[Float]](repeating: [], count: outputs)
            let sizes = [512, 471, 1_024, 128]
            var call = 0
            let buffers = (0..<outputs).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: 1_024) }
            defer { buffers.forEach { $0.deallocate() } }
            while finished < frames.count {
                while next < frames.count, let message = try? pump.send(frames[next], profile: profile) {
                    index[message] = next
                    next += 1
                }
                for event in try pump.service() {
                    guard case .transmit(let event) = event else { continue }
                    if let line = describeEvent(event, index: index) { say(line) }
                    if event.kind == .completed || event.kind == .cancelled { finished += 1 }
                }
                let size = sizes[call % sizes.count]
                call += 1
                let pointers: [UnsafeMutablePointer<Float>?] = buffers
                pointers.withUnsafeBufferPointer { _ = pump.render($0, frameCount: size) }
                for channel in 0..<outputs { channels[channel] += UnsafeBufferPointer(start: buffers[channel], count: size) }
                if channels[0].count > 48_000 * 600 { fail("dry run did not finish within 600 s of audio") }
            }
            try writeWAV(path: path, channels: channels, rate: Int(profile.sampleRate))
            let counters = pump.counters()
            say("dry-run wrote \(path) channels=\(outputs) mask=0x\(String(mask, radix: 16)) "
                + "frames=\(channels[0].count) renderCalls=\(counters.renderCallbacks) "
                + "clipped=\(counters.renderClippedSamples)")
        } catch {
            fail("dry run failed: \(error)")
        }
    }

    static func live(configuration: StreamAudioLink.Configuration, frames: [[UInt8]], profile: BatchPHY.Profile)
        async
    {
        let link = StreamAudioLink(configuration: configuration)
        do {
            let route = try await link.start()
            say("started: " + route.summary)
        } catch {
            fail("start failed: \(error)", code: 2)
        }
        let seconds = Double(frames.count * (profile.frameSampleCount + 4 * 4_800)) / Double(profile.sampleRate) + 15
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(seconds))
            await link.close()
        }
        var index: [UInt64: Int] = [:]
        var next = 0
        var completed = 0
        var finished = 0
        var iterator = link.events.makeAsyncIterator()
        func fill() async {
            while next < frames.count {
                do {
                    let message = try await link.send(frames[next], profileID: profile.id)
                    index[message] = next
                    next += 1
                } catch StreamAudioError.stream(let status) where status.code == -6 {
                    return  // queue full (CYRINX_STREAM_TX_STATUS_QUEUE_FULL): wait for an outcome
                } catch {
                    fail("send failed: \(error)")
                }
            }
        }
        await fill()
        while finished < frames.count, let event = await iterator.next() {
            switch event {
            case .transmit(let event):
                if let line = describeEvent(event, index: index) { say(line) }
                if event.kind == .completed { completed += 1 }
                if event.kind == .completed || event.kind == .cancelled {
                    finished += 1
                    await fill()
                }
            case .state(let state):
                say("state=\(state)")
                if case .failed = state { await link.close() }  // nothing more will play
            case .routeChanged(let route): say("route-changed: " + route.summary)
            case .overload: say("overload")
            default: break
            }
        }
        watchdog.cancel()
        await link.close()
        let report = await link.report()
        if let counters = report.counters {
            say("renderCalls=\(counters.renderCallbacks) renderFrames=\(counters.renderFrames) "
                + "silentFrames=\(counters.renderSilentFrames) clipped=\(counters.renderClippedSamples) "
                + "maxCallback=\(counters.renderMaxFrames)")
        }
        if let tx = report.transmitter {
            say("underrunSamples=\(tx.underrunSamples) underrunEpisodes=\(tx.underrunEpisodes) "
                + "completed=\(tx.messagesCompleted) cancelled=\(tx.messagesCancelled)")
        }
        say("lifecycle=\(report.lifecycle) routeChanges=\(report.routeChanges) overloads=\(report.overloads)")
        // From the report too: the event of a failure is lost when the event buffer is full.
        let failed = report.lifecycle.contains { if case .failed = $0 { true } else { false } }
        exit(completed == frames.count && !failed ? 0 : 1)
    }
}
#else
// The live device path is macOS-only (StreamAudioLink); elsewhere the tool only says so, so the
// package's executable targets still build for iOS.
@main
struct AirSend {
    static func main() {
        FileHandle.standardError.write(Data("cyrinx-air-send: macOS only\n".utf8))
        exit(2)
    }
}
#endif
