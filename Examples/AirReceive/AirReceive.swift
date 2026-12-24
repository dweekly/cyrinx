// Capture from the Mac's default input device and decode with the C streaming receiver (C3-14).
//
//   swift run cyrinx-air-receive [--profile ID] [--seconds S] --out DIR
//       [--channels automatic|mono|stereo] [--allow-resample] [--dry-run IN.wav]
//
// One line per decoded frame and per gap. Each frame writes DIR/frame-NNNNNN.bin (the whole
// frame payload), DIR/frame-NNNNNN.mask (one '1' or '0' per block, wire order) and a SHA-256 of
// the payload; DIR/summary.txt holds the route and counters. Exits 1 when no frame decoded a
// valid block, 2 when the device was refused. --dry-run feeds a WAV file (16-bit integer or
// 32-bit float) through the same real-time bridge in device-sized pieces and records nothing.
import CryptoKit
import Cyrinx
import Foundation

#if os(macOS)

struct Options {
    var profileID: UInt32?
    var seconds: Double = 30
    var out: String?
    var capture = CaptureLayout.automatic
    var allowResample = false
    var dryRun: String?

    init(_ arguments: [String]) throws {
        var index = 1
        func value() throws -> String {
            index += 1
            guard index < arguments.count else { throw Usage("missing value for \(arguments[index - 1])") }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--profile":
                let text = try value()
                guard let parsed = UInt32(text) else { throw Usage("--profile needs a profile ID, got \(text)") }
                profileID = parsed
            case "--seconds":
                let text = try value()
                guard let parsed = Double(text), parsed.isFinite, parsed > 0 else {
                    throw Usage("--seconds needs a positive number, got \(text)")
                }
                seconds = parsed
            case "--out": out = try value()
            case "--channels":
                let text = try value()
                guard let layout = CaptureLayout(rawValue: text) else {
                    throw Usage("--channels automatic|mono|stereo")
                }
                capture = layout
            case "--allow-resample": allowResample = true
            case "--dry-run": dryRun = try value()
            case "--help", "-h": throw Usage("")
            default: throw Usage("unknown argument \(arguments[index])")
            }
            index += 1
        }
        guard out != nil else { throw Usage("--out DIR is required") }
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
    FileHandle.standardError.write(Data(("cyrinx-air-receive: " + message + "\n").utf8))
    exit(code)
}

func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

/// Profile 14 (phone to Mac, clock-corrected receiver) once the registry has it; 8 until then.
func chooseProfile(_ requested: UInt32?) -> (BatchPHY.Profile, String) {
    if let requested {
        guard let profile = try? BatchPHY.Profile(id: requested) else { fail("profile \(requested) is not registered") }
        return (profile, "requested")
    }
    if let profile = try? BatchPHY.Profile(id: 14) { return (profile, "default for phone to Mac") }
    guard let profile = try? BatchPHY.Profile(id: 8) else { fail("profile 8 is not registered") }
    return (profile, "default; profile 14 is not registered in this build")
}

/// Planar channels and rate of a RIFF WAVE file: PCM 16-bit or IEEE float 32-bit.
func readWAV(_ path: String) -> (channels: [[Float]], rate: Double) {
    guard let data = FileManager.default.contents(atPath: path), data.count > 12 else { fail("cannot read \(path)") }
    let bytes = [UInt8](data)
    func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
    func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
    guard String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF",
        String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE"
    else { fail("\(path) is not a WAVE file") }
    var format = 0, count = 0, rate = 0, bits = 0
    var offset = 12
    while offset + 8 <= bytes.count {
        let id = String(decoding: bytes[offset..<offset + 4], as: UTF8.self)
        let size = u32(offset + 4)
        let body = offset + 8
        // A chunk that claims more than the file holds, or a format chunk too short for its
        // fields, is a damaged file: refuse it rather than read past the end.
        guard size <= bytes.count - body || id == "data" else { fail("\(path): chunk \(id) runs past the end") }
        if id == "fmt " {
            guard size >= 16, body + 16 <= bytes.count else { fail("\(path): format chunk too short") }
            format = u16(body)
            count = u16(body + 2)
            rate = u32(body + 4)
            bits = u16(body + 14)
            if format == 0xFFFE {  // WAVE_FORMAT_EXTENSIBLE subformat
                guard size >= 26, body + 26 <= bytes.count else { fail("\(path): extensible format chunk too short") }
                format = u16(body + 24)
            }
        } else if id == "data" {
            guard count > 0, (format == 1 && bits == 16) || (format == 3 && bits == 32) else {
                fail("\(path): only 16-bit PCM or 32-bit float is supported")
            }
            let width = bits / 8
            let frames = min(size, bytes.count - body) / (width * count)
            var channels = [[Float]](repeating: [Float](repeating: 0, count: frames), count: count)
            for frame in 0..<frames {
                for channel in 0..<count {
                    let at = body + (frame * count + channel) * width
                    channels[channel][frame] =
                        format == 1
                        ? Float(Int16(bitPattern: UInt16(u16(at)))) / 32_768
                        : Float(bitPattern: UInt32(u32(at)))
                }
            }
            return (channels, Double(rate))
        }
        offset = body + size + (size & 1)
    }
    fail("\(path) has no data chunk")
}

final class FrameWriter {
    let directory: URL
    var decoded = 0
    var frames = 0
    var gaps = 0
    /// Why the link stopped before its time, if it did.
    var failure: String?

    /// Refuses a directory that already holds another run's frames, which this run would mix with its own.
    init(_ path: String) {
        directory = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let present = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            if present.contains(where: { $0 == "summary.txt" || $0.hasPrefix("frame-") }) {
                fail("\(path) already holds a run; choose a new or empty directory", code: 2)
            }
        } catch {
            fail("cannot create \(path): \(error)")
        }
    }

    func handle(_ event: StreamAudioEvent) {
        switch event {
        case .frame(let frame):
            frames += 1
            if frame.status == 0, frame.blocksOK > 0 { decoded += 1 }
            let name = String(format: "frame-%06llu", frame.sequence)
            let mask = String(frame.blockValidity.map { $0 == 1 ? "1" : "0" })
            let digest = hex(SHA256.hash(data: frame.payload))
            do {
                try Data(frame.payload).write(to: directory.appendingPathComponent(name + ".bin"))
                try Data((mask + "\n").utf8).write(to: directory.appendingPathComponent(name + ".mask"))
            } catch {
                fail("cannot write \(name): \(error)")
            }
            say(
                "frame seq=\(frame.sequence) start=\(frame.frameStartSample) status=\(frame.status) "
                    + "blocks=\(frame.blocksOK)/\(frame.blocksTotal) mask=\(mask) receiver=\(frame.selectedReceiver) "
                    + "reason=\(frame.selectionReason) evm=\(String(format: "%.4f", frame.evmRMS)) "
                    + "clip=\(frame.clippingEvidence) sha256=\(digest) file=\(name).bin")
        case .gap(let gap):
            gaps += 1
            say("gap seq=\(gap.sequence) start=\(gap.startSample) end=\(gap.endSample) causes=\(gap.causes)")
        case .state(let state):
            say("state=\(state)")
            if case .failed(let reason) = state { failure = reason }
        case .routeChanged(let route): say("route-changed: " + route.summary)
        case .overload: say("overload")
        case .transmit: break
        }
    }

    func summary(route: StreamAudioRoute?, counters: StreamAudioCounters?, receiver: StreamReceiver.Snapshot?,
                 extra: String) {
        var lines = ["frames=\(frames) decoded=\(decoded) gaps=\(gaps)"]
        if let route { lines.append("route: " + route.summary) }
        if let counters {
            lines.append(
                "captureCalls=\(counters.captureCallbacks) captureFrames=\(counters.captureFrames) "
                    + "maxCallback=\(counters.captureMaxFrames) overflowCalls=\(counters.captureOverflowCalls) "
                    + "timestampGaps=\(counters.captureTimestampGaps)/\(counters.captureTimestampGapFrames) "
                    + "backsteps=\(counters.captureTimestampBacksteps) breaks=\(counters.captureBreaks) "
                    + "dropped=\(counters.captureDroppedCalls) deviceErrors=\(counters.captureDeviceErrors) "
                    + "clipped=\(counters.captureClippedSamples) nonfinite=\(counters.captureNonfiniteSamples) "
                    + "duplicatedCalls=\(counters.captureDuplicatedCalls)")
        }
        if let receiver {
            lines.append(
                "rx producer=\(receiver.producerPosition) consumer=\(receiver.consumerPosition) "
                    + "delivered=\(receiver.framesDelivered) abandoned=\(receiver.framesAbandoned) "
                    + "overflowDropped=\(receiver.overflowDroppedSamples) declaredGapSamples=\(receiver.declaredGapSamples) "
                    + "ingressHighWater=\(receiver.ingressHighWaterFrames)/\(receiver.ingressCapacityFrames) "
                    + "realtimeViolations=\(receiver.realtimeViolations)")
        }
        if !extra.isEmpty { lines.append(extra) }
        for line in lines { say(line) }
        let path = directory.appendingPathComponent("summary.txt")
        do {
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: path)
        } catch {
            fail("cannot write \(path.path): \(error)")
        }
    }
}

@main
struct AirReceive {
    static func main() async {
        let options: Options
        do { options = try Options(CommandLine.arguments) } catch {
            let usage = "usage: cyrinx-air-receive [--profile ID] [--seconds S] --out DIR "
                + "[--channels automatic|mono|stereo] [--allow-resample] [--dry-run IN.wav]"
            if let error = error as? Usage, !error.message.isEmpty { fail(error.message + "\n" + usage, code: 64) }
            say(usage)
            exit(0)
        }
        let (profile, why) = chooseProfile(options.profileID)
        say("profile=\(profile.id) (\(why)) scrambled=\(profile.isScrambled) capacity=\(profile.payloadByteCount) "
            + "frameSamples=\(profile.frameSampleCount) rate=\(profile.sampleRate)")
        let configuration = StreamAudioLink.Configuration(
            receiveProfileID: profile.id, capture: options.capture, sampleRate: Double(profile.sampleRate))
        if options.allowResample {
            say("note: --allow-resample does not apply to input; input resampling is not implemented, "
                + "so a non-\(profile.sampleRate) Hz input device is refused")
        }
        let writer = FrameWriter(options.out!)
        var route: StreamAudioRoute?
        do {
            route = try StreamAudioLink.plannedRoute(configuration)
            say("device: " + route!.summary)
        } catch {
            guard options.dryRun != nil else { fail("device check refused: \(error)", code: 2) }
            say("device check: a live run would be refused: \(error)")
        }
        if let path = options.dryRun {
            dryRun(path: path, profile: profile, capture: options.capture, writer: writer)
        } else {
            await live(configuration: configuration, seconds: options.seconds, writer: writer)
        }
        if let failure = writer.failure { fail("the capture ended early: \(failure)") }
        exit(writer.decoded > 0 ? 0 : 1)
    }

    /// Feeds a WAV file through the real-time bridge in device-sized pieces; no device IO.
    static func dryRun(path: String, profile: BatchPHY.Profile, capture: CaptureLayout, writer: FrameWriter) {
        let (channels, rate) = readWAV(path)
        let file = AudioDeviceDescription(
            name: path, uid: "file", sampleRate: rate, channelCount: channels.count,
            stereoChannels: channels.count >= 2 ? [0, 1] : [], transport: "file")
        do {
            let route = try StreamAudioRoute.plan(
                input: file, output: nil,
                preferences: .init(sampleRate: Double(profile.sampleRate), capture: capture))
            say("dry-run input: " + route.summary)
            let frames = channels[0].count
            let receiver = try StreamReceiver(
                profile: profile,
                configuration: .init(
                    channelCount: UInt32(route.captureChannels.count)))
            let pump = try StreamAudioPump(receiver: receiver, transmitter: nil)
            try pump.setInputChannels(route.captureChannels)
            pump.arm()
            let sizes = [512, 471, 1_024, 128]
            var offset = 0
            var call = 0
            while offset < frames {
                let size = min(sizes[call % sizes.count], frames - offset)
                withPlanar(channels, offset: offset) { pointers in
                    _ = pump.capture(pointers, frameCount: size, sampleTime: Double(offset))
                }
                offset += size
                call += 1
                if call % 64 == 0 { for event in try pump.service() { writer.handle(event) } }
            }
            for event in try pump.service() { writer.handle(event) }
            // Say that the file has ended, or a frame at its very end waits for samples after it.
            let end = try receiver.snapshot().producerPosition
            _ = try receiver.declareGap(missingFrames: 0)
            for event in try pump.service() {
                if case .gap(let gap) = event, gap.startSample == end, gap.endSample == end { continue }
                writer.handle(event)
            }
            writer.summary(
                route: route, counters: pump.counters(), receiver: try pump.receiverSnapshot(),
                extra: "dry-run file=\(path) frames=\(frames)")
        } catch {
            fail("dry run failed: \(error)", code: 2)
        }
    }

    static func withPlanar(_ channels: [[Float]], offset: Int, _ body: (UnsafeBufferPointer<UnsafePointer<Float>?>) -> Void) {
        func nest(_ index: Int, _ pointers: [UnsafePointer<Float>?]) {
            if index == channels.count {
                pointers.withUnsafeBufferPointer(body)
                return
            }
            channels[index].withUnsafeBufferPointer { nest(index + 1, pointers + [$0.baseAddress! + offset]) }
        }
        nest(0, [])
    }

    static func live(configuration: StreamAudioLink.Configuration, seconds: Double, writer: FrameWriter) async {
        let link = StreamAudioLink(configuration: configuration)
        do {
            let route = try await link.start()
            say("started: " + route.summary)
        } catch {
            fail("start failed: \(error)", code: 2)
        }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(seconds))
            await link.close()
        }
        for await event in link.events {
            writer.handle(event)
            // A failed link records nothing more: do not wait out the rest of the time.
            if writer.failure != nil { await link.close() }
        }
        watchdog.cancel()
        let report = await link.report()
        // From the report too: the event of a failure is lost when the event buffer is full.
        for case .failed(let reason) in report.lifecycle { writer.failure = writer.failure ?? reason }
        writer.summary(
            route: report.route, counters: report.counters, receiver: report.receiver,
            extra: "lifecycle=\(report.lifecycle) routeChanges=\(report.routeChanges) overloads=\(report.overloads) "
                + "eventsDropped=\(report.eventsDropped)")
    }
}
#else
// The live device path is macOS-only (StreamAudioLink); elsewhere the tool only says so, so the
// package's executable targets still build for iOS.
@main
struct AirReceive {
    static func main() {
        FileHandle.standardError.write(Data("cyrinx-air-receive: macOS only\n".utf8))
        exit(2)
    }
}
#endif
