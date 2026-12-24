#if os(iOS)
    import CryptoKit
    import Cyrinx
    import Foundation

    /// HIL automation for the on-device streaming path: the C streaming receiver and transmitter
    /// behind the Apple adapter (`StreamAudioLink` on RemoteIO), the iOS counterpart of the
    /// Android app's StreamCommands.kt. Commands (`CYRINX_CMD`):
    ///
    ///   session_probe  configure the audio session and report what it granted; no audio IO
    ///   stream_tx      send generated payloads to the speaker (CYRINX_SINK=speaker) or render them
    ///                  to a float32 file (CYRINX_SINK=file, no audio)
    ///   stream_rx      decode the microphone for CYRINX_SECONDS
    ///   stream_file    decode a float32 file through the same bridge and receiver (no audio)
    ///
    /// Keys: CYRINX_PROFILE (default 8), CYRINX_FRAMES (3), CYRINX_SEED (1), CYRINX_PAYLOAD_BYTES
    /// (the profile's payload), CYRINX_SPEAKERS (both|left|right), CYRINX_CAPTURE
    /// (automatic|mono|stereo), CYRINX_MIC (bottom|front|back|systemDefault), CYRINX_PATTERN
    /// (omnidirectional|cardioid|subcardioid|stereo|systemDefault), CYRINX_SECONDS, CYRINX_CH,
    /// CYRINX_IN, CYRINX_OUT (a file name in Documents; letters, digits, dot, underscore, hyphen,
    /// not starting with a dot; at most 80 characters for CYRINX_OUT, which gets suffixes).
    ///
    /// A command that did not do all it was asked fails: a message the transmitter did not hand to
    /// the output whole, or a microphone that stopped, could not be read, gave too little or was
    /// still interrupted at the end. Its summary is written first, so what did happen is on record.
    ///
    /// Outputs in Documents: OUT.events.jsonl, OUT.summary.json, OUT.frame-NNNN.bin (payloads),
    /// OUT.f32 (stream_tx to a file). Payloads come from the generator the Android app and
    /// scripts/android_stream.py share, so the host checks bytes by hash. A received frame carries
    /// the payload filled with zeros to the profile's size: its hash is `frame_sha256`, for the
    /// sender too, and `sha256` is the payload's alone.
    ///
    /// These commands record the microphone and play sound. They exist only in Debug builds;
    /// a Release build refuses them. Their only input is the process environment given at
    /// launch, which on iOS only a paired, trusted host with Developer Mode enabled can set
    /// (`xcrun devicectl device process launch --environment-variables`): the app declares no
    /// URL scheme, document type or other entry another app could use to send a command.
    enum StreamCommands {
        static let names: Set<String> = ["session_probe", "stream_tx", "stream_rx", "stream_file"]

        struct Failure: Error, CustomStringConvertible {
            let description: String
            init(_ description: String) { self.description = description }
        }

        /// Runs `cmd` to completion on the calling (background) thread and returns the fields for
        /// result.json; nil when `cmd` is not a stream command.
        static func run(_ cmd: String, env: [String: String], log: @escaping @Sendable (String) -> Void)
            throws -> [String: Any]?
        {
            guard names.contains(cmd) || LinkCommands.names.contains(cmd) else { return nil }
            #if DEBUG
                let box = ResultBox()
                let done = DispatchSemaphore(value: 0)
                let environment = env
                Task.detached {
                    do {
                        let result: [String: Any]
                        if LinkCommands.names.contains(cmd) {
                            result = try await LinkCommands.run(cmd, env: environment, log: log)
                        } else {
                            result = try await dispatch(cmd, env: environment, log: log)
                        }
                        box.set(.success(result))
                    } catch {
                        box.set(.failure(error))
                    }
                    done.signal()
                }
                done.wait()
                return try box.get()
            #else
                throw Failure("commands run only in Debug builds")
            #endif
        }

        private static func dispatch(
            _ cmd: String, env: [String: String], log: @escaping @Sendable (String) -> Void
        ) async throws -> [String: Any] {
            switch cmd {
            case "session_probe": return try probe(env, log: log)
            case "stream_tx": return try await transmit(env, log: log)
            case "stream_rx": return try await receive(env, log: log)
            case "stream_file": return try decodeFile(env, log: log)
            default: throw Failure("unknown command \(cmd)")
            }
        }

        // MARK: - Arguments

        static func name(_ env: [String: String], _ key: String, default fallback: String) throws -> String {
            let value = env[key] ?? fallback
            guard Documents.isSafeName(value) else {
                throw Failure("\(key) must be a plain file name, got \(value)")
            }
            return value
        }

        /// The prefix of a command's output files: short enough for the longest suffix.
        static func outputPrefix(_ env: [String: String], default fallback: String) throws -> String {
            let prefix = try name(env, "CYRINX_OUT", default: fallback)
            guard prefix.utf8.count <= 80 else { throw Failure("CYRINX_OUT is longer than 80 characters") }
            return prefix
        }

        static func integer<T: FixedWidthInteger>(_ env: [String: String], _ key: String, default fallback: T)
            throws -> T
        {
            guard let text = env[key] else { return fallback }
            guard let value = T(text) else { throw Failure("\(key) needs a whole number, got \(text)") }
            return value
        }

        static func seconds(_ env: [String: String], default fallback: Double) throws -> Double {
            guard let text = env["CYRINX_SECONDS"] else { return fallback }
            guard let value = Double(text), value.isFinite, value > 0, value <= 3_600 else {
                throw Failure("CYRINX_SECONDS needs a number of seconds in (0, 3600], got \(text)")
            }
            return value
        }

        static func choice<T: RawRepresentable>(_ env: [String: String], _ key: String, default fallback: T)
            throws -> T where T.RawValue == String
        {
            guard let text = env[key] else { return fallback }
            guard let value = T(rawValue: text) else { throw Failure("\(key): unknown value \(text)") }
            return value
        }

        static func session(_ env: [String: String]) throws -> AudioSessionPreferences {
            AudioSessionPreferences(
                microphone: try choice(env, "CYRINX_MIC", default: MicrophoneDataSource.bottom),
                polarPattern: try choice(
                    env, "CYRINX_PATTERN", default: MicrophonePolarPattern.omnidirectional))
        }

        // MARK: - session_probe

        private static func probe(_ env: [String: String], log: (String) -> Void) throws -> [String: Any] {
            let configuration = StreamAudioLink.Configuration(
                receiveProfileID: 8, transmit: true,
                speakers: try choice(env, "CYRINX_SPEAKERS", default: .both),
                capture: try choice(env, "CYRINX_CAPTURE", default: .automatic), session: try session(env))
            let probed: (route: StreamAudioRoute, session: AudioSessionReport?)
            var notes: [String] = []
            do {
                probed = try StreamAudioLink.probe(configuration)
            } catch .permissionDenied(let what) {
                // Without record permission the output side can still be probed.
                notes.append("input not probed: permission denied for \(what)")
                log("session_probe: input not probed (\(what)); probing output only")
                var outputOnly = configuration
                outputOnly.receiveProfileID = nil
                probed = try StreamAudioLink.probe(outputOnly)
            }
            log("session_probe route: \(probed.route.summary)")
            if let session = probed.session { log("session_probe session: \(session.summary)") }
            for step in probed.session?.steps ?? [] { log("session_probe step: \(step)") }
            return [
                "route": probed.route.summary, "session": probed.session.map(Report.session) as Any,
                "notes": notes,
            ]
        }

        // MARK: - stream_tx

        private static func transmit(_ env: [String: String], log: @escaping @Sendable (String) -> Void)
            async throws -> [String: Any]
        {
            let profileID: UInt32 = try integer(env, "CYRINX_PROFILE", default: 8)
            let profile = try BatchPHY.Profile(id: profileID)
            let frames: Int = try integer(env, "CYRINX_FRAMES", default: 3)
            let seed: UInt64 = try integer(env, "CYRINX_SEED", default: 1)
            let bytes: Int = try integer(env, "CYRINX_PAYLOAD_BYTES", default: profile.payloadByteCount)
            guard (1...64).contains(frames), (0...profile.payloadByteCount).contains(bytes) else {
                throw Failure("CYRINX_FRAMES 1...64 and CYRINX_PAYLOAD_BYTES 0...\(profile.payloadByteCount)")
            }
            let out = try outputPrefix(env, default: "stream_tx")
            let payloads = (0..<frames).map { StreamPayloads.generate(seed: seed, index: $0, length: bytes) }
            for (index, payload) in payloads.enumerated() {
                log("stream_tx payload: index=\(index) bytes=\(payload.count) sha256=\(sha256(payload))")
            }
            let sink = env["CYRINX_SINK"] ?? "speaker"
            let events = try EventLog(out + ".events.jsonl")
            var summary: [String: Any] = [
                "profile": profileID, "frames": frames, "seed": seed, "payload_bytes": bytes, "sink": sink,
                "sha256": payloads.map(sha256),
                "frame_sha256": payloads.map {
                    sha256($0 + [UInt8](repeating: 0, count: profile.payloadByteCount - $0.count))
                },
            ]
            var shortfall: String?
            switch sink {
            case "file":
                let samples = try renderToFile(payloads, profile: profile, events: events)
                try Documents.writeFloat32(samples, to: out + ".f32")
                summary["samples"] = samples.count
                summary["file"] = out + ".f32"
                log("stream_tx done: sink=file samples=\(samples.count) file=\(out).f32")
            case "speaker":
                let configuration = StreamAudioLink.Configuration(
                    transmit: true, speakers: try choice(env, "CYRINX_SPEAKERS", default: .both),
                    session: try session(env))
                let link = StreamAudioLink(configuration: configuration)
                do {
                    shortfall = try await sendOverSpeaker(
                        link, payloads, profileID: profileID, events: events, log: log)
                } catch {
                    shortfall = String(describing: error)
                }
                await link.close()  // also after an error: nothing keeps playing
                summary.merge(Report.link(await link.report())) { $1 }
                log("stream_tx done: sink=speaker \(shortfall ?? "every message completed")")
            default:
                throw Failure("CYRINX_SINK speaker|file, got \(sink)")
            }
            summary["failure"] = shortfall
            try Documents.writeJSON(summary, to: out + ".summary.json")
            if let shortfall { throw Failure("stream_tx: \(shortfall)") }
            return summary
        }

        /// Messages waiting in the transmitter at once. Its queue holds eight, and the place of a
        /// message that has completed is free only a moment later.
        private static let maxQueued = 7

        /// Renders the payloads through a pump with no audio device: the transmitter's output in
        /// 480-frame calls until every message has completed.
        private static func renderToFile(_ payloads: [[UInt8]], profile: BatchPHY.Profile, events: EventLog)
            throws -> [Float]
        {
            let pump = try StreamAudioPump(receiver: nil, transmitter: try StreamTransmitter())
            var queued = 0
            pump.outputChannelMask = 1
            pump.arm()
            var samples: [Float] = []
            var buffer = [Float](repeating: 0, count: 480)
            var completed = 0
            var calls = 0
            while completed < payloads.count, calls < 100_000 * payloads.count {
                while queued < payloads.count, queued - completed < maxQueued {
                    _ = try pump.send(payloads[queued], profile: profile)
                    queued += 1
                }
                for event in try pump.service() {
                    try events.write(Report.event(event))
                    guard case .transmit(let tx) = event else { continue }
                    if tx.kind == .cancelled {
                        throw Failure("the transmitter cancelled message \(tx.message)")
                    }
                    if tx.kind == .completed { completed += 1 }
                }
                buffer.withUnsafeMutableBufferPointer { out in
                    var channel: UnsafeMutablePointer<Float>? = out.baseAddress
                    _ = withUnsafePointer(to: &channel) {
                        pump.render(UnsafeBufferPointer(start: $0, count: 1), frameCount: 480)
                    }
                }
                samples += buffer
                calls += 1
            }
            guard completed == payloads.count else { throw Failure("render did not complete every message") }
            return samples
        }

        /// Sends every payload and returns nil, or what kept one from completing. A timer closes the
        /// link at the time limit, because an interrupted link may send no event at all. The caller
        /// closes the link.
        private static func sendOverSpeaker(
            _ link: StreamAudioLink, _ payloads: [[UInt8]], profileID: UInt32, events: EventLog,
            log: @escaping @Sendable (String) -> Void
        ) async throws -> String? {
            let route = try await link.start()
            log("stream_tx route: \(route.summary)")
            if let session = await link.report().session { log("stream_tx session: \(session.summary)") }
            let limit = payloads.count * 10 + 10
            let deadline = ContinuousClock.now + .seconds(limit)
            let watchdog = Task {
                try await Task.sleep(for: .seconds(limit))
                await link.close()
            }
            defer { watchdog.cancel() }
            var queued = 0
            var completed = 0
            func refill() async throws {
                while queued < payloads.count, queued - completed < maxQueued {
                    _ = try await link.send(payloads[queued], profileID: profileID)
                    queued += 1
                }
            }
            try await refill()
            for await event in link.events {
                try events.write(Report.event(event))
                if case .transmit(let tx) = event {
                    log("stream_tx event: kind=\(tx.kind) message=\(tx.message) sample=\(tx.sampleIndex)")
                    if tx.kind == .cancelled { return "message \(tx.message) was cancelled" }
                    if tx.kind == .completed {
                        completed += 1
                        try await refill()
                    }
                }
                if case .state(.failed(let reason)) = event { return "link failed: \(reason)" }
                // Closing the link at the limit can still bring a last completion.
                if completed == payloads.count, ContinuousClock.now < deadline {
                    // Let the tail reach the speaker before stopping.
                    try await Task.sleep(for: .milliseconds(300))
                    return nil
                }
            }
            return "\(completed) of \(payloads.count) messages completed within \(limit) s"
        }

        // MARK: - stream_rx

        private static func receive(_ env: [String: String], log: @escaping @Sendable (String) -> Void)
            async throws -> [String: Any]
        {
            let profileID: UInt32 = try integer(env, "CYRINX_PROFILE", default: 8)
            let seconds = try seconds(env, default: 30)
            let out = try outputPrefix(env, default: "stream_rx")
            let configuration = StreamAudioLink.Configuration(
                receiveProfileID: profileID, capture: try choice(env, "CYRINX_CAPTURE", default: .automatic),
                session: try session(env))
            let events = try EventLog(out + ".events.jsonl")
            let link = StreamAudioLink(configuration: configuration)
            let route = try await link.start()
            log("stream_rx route: \(route.summary)")
            if let session = await link.report().session { log("stream_rx session: \(session.summary)") }
            let frames = FrameRecorder(out: out, events: events, log: log, command: "stream_rx")
            let stopper = Task {
                try? await Task.sleep(for: .seconds(seconds))
                await link.close()
            }
            var shortfall: String?
            do {
                for await event in link.events {
                    try frames.record(event)
                    if case .state(.failed(let reason)) = event {
                        shortfall = "link failed: \(reason)"
                        break
                    }
                }
            } catch {
                shortfall = String(describing: error)
            }
            stopper.cancel()
            await link.close()  // also after an error: the microphone does not stay on
            if shortfall == nil, frames.interrupted {
                shortfall = "the microphone was still interrupted at the end"
            }
            let report = await link.report()
            shortfall = shortfall ?? captureShortfall(report, seconds: seconds)
            var summary: [String: Any] = ["profile": profileID, "seconds": seconds]
            summary.merge(Report.link(report)) { $1 }
            summary.merge(frames.summary) { $1 }
            summary["failure"] = shortfall
            try Documents.writeJSON(summary, to: out + ".summary.json")
            if let shortfall { throw Failure("stream_rx: \(shortfall)") }
            log(
                "stream_rx done: frames=\(frames.count) valid_frames=\(frames.validCount) state=\(report.state)"
            )
            return summary
        }

        /// What the events may not have said: they are dropped when nobody reads them in time.
        private static func captureShortfall(_ report: StreamAudioLink.Report, seconds: Double) -> String? {
            for case .failed(let reason) in report.lifecycle { return "link failed: \(reason)" }
            if report.eventsDropped > 0 { return "\(report.eventsDropped) events were lost" }
            guard let counters = report.counters else { return "nothing was captured" }
            if counters.captureDroppedCalls + counters.captureDeviceErrors > 0 {
                return "the microphone could not be read in \(counters.captureDroppedCalls) calls"
            }
            // Starting takes up to half a second; after that, nine tenths of the time asked for.
            // What the receiver had no room for was read from the microphone but never heard.
            let lost = report.receiver?.overflowDroppedSamples ?? 0
            let captured = (Double(counters.captureFrames) - Double(lost)) / 48_000
            guard captured >= 0.9 * seconds - 0.5, captured > 0 else {
                return "the receiver got \(captured) s of the \(seconds) s asked for"
            }
            return nil
        }

        // MARK: - stream_file

        private static func decodeFile(_ env: [String: String], log: @escaping @Sendable (String) -> Void)
            throws
            -> [String: Any]
        {
            let profileID: UInt32 = try integer(env, "CYRINX_PROFILE", default: 8)
            let channels: Int = try integer(env, "CYRINX_CH", default: 1)
            guard (1...2).contains(channels) else { throw Failure("CYRINX_CH 1 or 2") }
            let input = try name(env, "CYRINX_IN", default: "stream_tx.f32")
            let out = try outputPrefix(env, default: "stream_file")
            let samples = try Documents.readFloat32(input)
            guard !samples.isEmpty, samples.count.isMultiple(of: channels) else {
                throw Failure("\(input): \(samples.count) samples are not whole \(channels)-channel frames")
            }
            let total = samples.count / channels
            let receiver = try StreamReceiver(
                profile: try BatchPHY.Profile(id: profileID),
                configuration: .init(channelCount: UInt32(channels)))
            let pump = try StreamAudioPump(receiver: receiver, transmitter: nil)
            pump.arm()
            // One channel after the other.
            var planar = [Float](repeating: 0, count: samples.count)
            for index in samples.indices {
                planar[index % channels * total + index / channels] = samples[index]
            }
            let events = try EventLog(out + ".events.jsonl")
            let frames = FrameRecorder(out: out, events: events, log: log, command: "stream_file")
            let started = Date()
            try planar.withUnsafeBufferPointer { all in
                for offset in stride(from: 0, to: total, by: 480) {
                    let pointers = (0..<channels).map { channel in
                        all.baseAddress.map { $0 + channel * total + offset }
                    }
                    let kept = pointers.withUnsafeBufferPointer {
                        pump.capture($0, frameCount: min(480, total - offset))
                    }
                    guard kept else { throw Failure("samples were lost at \(offset)") }
                    for event in try pump.service() { try frames.record(event) }
                }
            }
            // A break ends the input: without it the receiver waits for more after the last frame.
            guard try receiver.declareGap(missingFrames: 0) == .stored else {
                throw Failure("the end of the file was not taken")
            }
            for event in try pump.service() {
                if case .gap = event { continue }
                try frames.record(event)
            }
            var summary: [String: Any] = [
                "profile": profileID, "channels": channels, "input": input, "samples": total,
                "wall_seconds": Date().timeIntervalSince(started),
            ]
            summary.merge(frames.summary) { $1 }
            try Documents.writeJSON(summary, to: out + ".summary.json")
            log("stream_file done: frames=\(frames.count) valid_frames=\(frames.validCount) samples=\(total)")
            return summary
        }
    }

    // MARK: - Shared pieces

    /// The deterministic payloads shared with the Android app (StreamPayloads.kt) and
    /// scripts/android_stream.py: the first `length` bytes of SHA-256("cyrinx-stream-payload-v1"
    /// || seed || index || counter) for counter = 0, 1, 2, ..., seed as 8 bytes and index and
    /// counter as 4 bytes, all little-endian.
    enum StreamPayloads {
        static func generate(seed: UInt64, index: Int, length: Int) -> [UInt8] {
            var out: [UInt8] = []
            var counter: UInt32 = 0
            while out.count < length {
                var hasher = SHA256()
                hasher.update(data: Data("cyrinx-stream-payload-v1".utf8))
                withUnsafeBytes(of: seed.littleEndian) { hasher.update(bufferPointer: $0) }
                withUnsafeBytes(of: UInt32(truncatingIfNeeded: index).littleEndian) {
                    hasher.update(bufferPointer: $0)
                }
                withUnsafeBytes(of: counter.littleEndian) { hasher.update(bufferPointer: $0) }
                out += Array(hasher.finalize()).prefix(length - out.count)
                counter += 1
            }
            return out
        }
    }

    func sha256(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }

    /// The app's Documents directory, the only place commands read or write. Links are not
    /// followed, since one could lead out of it.
    enum Documents {
        static func isSafeName(_ name: String) -> Bool {
            guard (1...128).contains(name.utf8.count), !name.hasPrefix(".") else { return false }
            return name.unicodeScalars.allSatisfy {
                ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
                    || $0 == "." || $0 == "_" || $0 == "-"
            }
        }

        static func url(_ name: String) throws -> URL {
            guard isSafeName(name) else { throw StreamCommands.Failure("unsafe file name \(name)") }
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(name, isDirectory: false)
        }

        static func writeJSON(_ value: Any, to name: String) throws {
            try write(
                JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
                to: name)
        }

        /// A new empty file under this name. One that is there already is removed first; where that
        /// is a link, the link goes and not the file it leads to.
        static func create(_ name: String) throws -> FileHandle {
            let path = try url(name).path
            _ = unlink(path)
            return try open(path, O_WRONLY | O_CREAT | O_EXCL, "create", name)
        }

        /// Writes the file whole: a reader finds the old one or the new one.
        static func write(_ data: Data, to name: String) throws {
            let part = "part-\(UUID().uuidString)"
            do {
                let handle = try create(part)
                defer { try? handle.close() }
                try handle.write(contentsOf: data)
                guard rename(try url(part).path, try url(name).path) == 0 else {
                    throw StreamCommands.Failure("cannot write \(name): \(String(cString: strerror(errno)))")
                }
            } catch {
                if let left = try? url(part).path { _ = unlink(left) }
                throw error
            }
        }

        static func read(_ name: String) throws -> Data {
            let handle = try open(try url(name).path, O_RDONLY | O_NONBLOCK, "read", name)
            defer { try? handle.close() }
            return try handle.readToEnd() ?? Data()
        }

        private static func open(_ path: String, _ flags: Int32, _ verb: String, _ name: String) throws
            -> FileHandle
        {
            let descriptor = Darwin.open(path, flags | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else {
                throw StreamCommands.Failure("cannot \(verb) \(name): \(String(cString: strerror(errno)))")
            }
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }

        static func writeFloat32(_ samples: [Float], to name: String) throws {
            let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }  // little-endian on iOS
            try write(data, to: name)
        }

        static func readFloat32(_ name: String) throws -> [Float] {
            let data = try read(name)
            guard data.count % 4 == 0 else {
                throw StreamCommands.Failure("\(name) is not whole float32 samples")
            }
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
    }

    /// JSON lines, one per event.
    final class EventLog {
        private let handle: FileHandle

        init(_ name: String) throws { handle = try Documents.create(name) }

        deinit { try? handle.close() }

        func write(_ record: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            try handle.write(contentsOf: data + Data("\n".utf8))
        }
    }

    /// Writes every decoded frame's payload and one log line per frame.
    final class FrameRecorder {
        private let out: String
        private let events: EventLog
        private let log: (String) -> Void
        private let command: String
        private(set) var count = 0
        private(set) var validCount = 0
        /// The link was interrupted and has not run since.
        private(set) var interrupted = false
        private var gaps = 0
        private var hashes: [String] = []

        init(out: String, events: EventLog, log: @escaping (String) -> Void, command: String) {
            self.out = out
            self.events = events
            self.log = log
            self.command = command
        }

        func record(_ event: StreamAudioEvent) throws {
            try events.write(Report.event(event))
            switch event {
            case .frame(let frame):
                let mask = frame.blockValidity.map { $0 != 0 ? "1" : "0" }.joined()
                let digest = sha256(frame.payload)
                log(
                    "\(command) frame: index=\(count) start=\(frame.frameStartSample) blocks=\(frame.blocksOK)"
                        + "/\(frame.blockValidity.count) mask=\(mask) sha256=\(digest)")
                try Documents.write(Data(frame.payload), to: String(format: "%@.frame-%04d.bin", out, count))
                if frame.blocksOK > 0 { validCount += 1 }
                hashes.append(digest)
                count += 1
            case .gap(let gap):
                gaps += 1
                log("\(command) gap: \(gap.startSample)..\(gap.endSample)")
            case .state(let state):
                log("\(command) state: \(state)")
                if state == .interrupted { interrupted = true }
                if state == .running { interrupted = false }
            default:
                break
            }
        }

        var summary: [String: Any] {
            ["frames": count, "valid_frames": validCount, "gaps": gaps, "frame_sha256": hashes]
        }
    }

    /// JSON-ready forms of the adapter's values.
    enum Report {
        static func event(_ event: StreamAudioEvent) -> [String: Any] {
            switch event {
            case .frame(let frame):
                return [
                    "kind": "frame", "start": frame.frameStartSample, "end": frame.frameEndSample,
                    "blocks_ok": frame.blocksOK, "mask": frame.blockValidity.map { $0 != 0 ? 1 : 0 },
                    "receiver": frame.selectedReceiver, "sha256": sha256(frame.payload),
                ]
            case .gap(let gap): return ["kind": "gap", "start": gap.startSample, "end": gap.endSample]
            case .transmit(let tx):
                return [
                    "kind": "transmit", "event": "\(tx.kind)", "message": tx.message,
                    "sample": tx.sampleIndex,
                    "rendered_first": tx.renderedFirst, "rendered_count": tx.renderedCount,
                ]
            case .state(let state): return ["kind": "state", "state": "\(state)"]
            case .routeChanged(let route): return ["kind": "route", "route": route.summary]
            case .overload: return ["kind": "overload"]
            }
        }

        static func session(_ session: AudioSessionReport) -> [String: Any] {
            let input = session.inputs.first
            return [
                "category": session.category, "mode": session.mode, "options": session.options,
                "sample_rate": session.sampleRate, "preferred_sample_rate": session.preferredSampleRate,
                "io_buffer_duration": session.ioBufferDuration,
                "preferred_io_buffer_duration": session.preferredIOBufferDuration,
                "input_latency": session.inputLatency, "output_latency": session.outputLatency,
                "input_channels": session.inputChannels, "output_channels": session.outputChannels,
                "input_port": input.map { "\($0.kind) \($0.name)" } as Any,
                "data_source": input?.selectedDataSource?.name as Any,
                "polar_pattern": input?.selectedDataSource?.selectedPolarPattern as Any,
                "data_sources": input?.dataSources.map { "\($0.name):\($0.supportedPolarPatterns)" } as Any,
                "outputs": session.outputs.map { "\($0.kind) \($0.name) \($0.channels)" },
                "output_volume": session.outputVolume, "record_permission": session.recordPermission,
                "echo_cancelled_input": session.echoCancelledInput as Any, "steps": session.steps,
            ]
        }

        static func timing(_ timing: StreamAudioTiming) -> [String: Any] {
            var out: [String: Any] = ["sample_rate": timing.sampleRate]
            if let capture = timing.capture {
                out["capture"] = [
                    "position": capture.position, "host_seconds": capture.hostSeconds as Any,
                    "frames": capture.frames,
                ]
            }
            if let render = timing.render {
                out["render"] = [
                    "position": render.position, "host_seconds": render.hostSeconds as Any,
                    "frames": render.frames,
                ]
            }
            if let latency = timing.latency {
                out["input_latency"] = latency.inputSeconds as Any
                out["output_latency"] = latency.outputSeconds as Any
                out["io_buffer"] = latency.ioBufferSeconds as Any
            }
            out["predicted_echo_offset_samples"] = timing.predictedEchoOffsetSamples as Any
            return out
        }

        static func link(_ report: StreamAudioLink.Report) -> [String: Any] {
            var out: [String: Any] = [
                "state": "\(report.state)", "lifecycle": report.lifecycle.map { "\($0)" },
                "route": report.route?.summary as Any, "route_changes": report.routeChanges,
                "interruptions": report.interruptions, "device_losses": report.deviceLosses,
                "events_dropped": report.eventsDropped,
            ]
            if let counters = report.counters {
                out["capture_frames"] = counters.captureFrames
                out["capture_callbacks"] = counters.captureCallbacks
                out["capture_max_frames"] = counters.captureMaxFrames
                out["capture_timestamp_gaps"] = counters.captureTimestampGaps
                out["capture_overflow_calls"] = counters.captureOverflowCalls
                out["capture_clipped"] = counters.captureClippedSamples
                out["render_frames"] = counters.renderFrames
                out["render_callbacks"] = counters.renderCallbacks
                out["render_max_frames"] = counters.renderMaxFrames
            }
            if let value = report.timing { out["timing"] = Self.timing(value) }
            if let value = report.session { out["session"] = Self.session(value) }
            return out
        }
    }

    /// Hands a result from the command's task back to the launch thread.
    final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<[String: Any], Error> = .success([:])

        func set(_ value: Result<[String: Any], Error>) {
            lock.lock()
            result = value
            lock.unlock()
        }

        func get() throws -> [String: Any] {
            lock.lock()
            defer { lock.unlock() }
            return try result.get()
        }
    }
#endif
