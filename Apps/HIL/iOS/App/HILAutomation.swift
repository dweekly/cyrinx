#if os(iOS)
    import AVFoundation
    import Foundation
    import UIKit

    /// iOS HIL automation entry point. There is no `adb am` on iOS, so the Mac-side
    /// harness drives the app over USB with `xcrun devicectl device process launch
    /// --environment-variables '<JSON>'`. The app reads the command + params from
    /// the process environment on launch, runs it, writes a `result.json` summary
    /// (and any PCM capture) into its Documents container, and the harness pulls
    /// those back with `xcrun devicectl device copy from --domain-type
    /// appDataContainer`.
    ///
    /// Debug builds only: a Release build logs one line and does nothing else with a command.
    /// Files are plain names in Documents, and a link there is never followed.
    ///
    /// Recognized env keys (all strings, per devicectl's JSON dictionary contract):
    ///   CYRINX_REQUEST    = any text, copied to result.json as `request`, so that the harness can
    ///                       tell this run's result from another's
    ///   CYRINX_CMD        = rec_pcm | play_pcm | bulk_decode | noop, or a stream or link
    ///                       command (session_probe, stream_tx, stream_rx, stream_file, link,
    ///                       link_selftest; see StreamCommands.swift and LinkCommands.swift)
    ///   CYRINX_OUT        = output file name in Documents (rec_pcm)
    ///   CYRINX_IN         = input file name in Documents (play_pcm, bulk_decode)
    ///   CYRINX_DURATION   = seconds (rec_pcm)
    ///   CYRINX_SR         = sample rate Hz (default 48000)
    ///   CYRINX_CH         = channels (default 1)
    ///   CYRINX_FLO/CYRINX_FHI = band edges Hz (bulk_decode)
    ///   CYRINX_NSYM       = OFDM data symbols (bulk_decode, default 64)
    ///   CYRINX_NPAYLOADS  = candidate frames (bulk_decode, default 5)
    ///   CYRINX_SEEDBASE   = DetRng payload seed base (bulk_decode, default 1000)
    enum HILAutomation {
        // Single-launch HIL automation: these statics are mutated from the launch
        // thread + one background worker, guarded by logLock for logLines. The
        // app is a throwaway test harness, not a concurrent service.
        nonisolated(unsafe) private static var logLines: [String] = []
        /// Set by the app delegate: true when launched with a CYRINX_CMD env var.
        nonisolated(unsafe) static var automationActive = false
        private static let logLock = NSLock()

        static func log(_ s: String) {
            let ts = ISO8601DateFormatter().string(from: Date())
            let line = "\(ts) \(s)"
            logLock.lock()
            logLines.append(line)
            logLock.unlock()
            NSLog("CyrinxHILiOS %@", s)
            print("CyrinxHILiOS \(line)")
        }

        /// The log so far, or its last lines.
        static func logSnapshot(last count: Int = .max) -> [String] {
            logLock.withLock { Array(logLines.suffix(count)) }
        }

        /// Returns true if an automation command was found and dispatched. In a Release build a
        /// command is refused here, before it changes anything.
        @discardableResult
        static func runIfRequested() -> Bool {
            let env = ProcessInfo.processInfo.environment
            guard let cmd = env["CYRINX_CMD"], !cmd.isEmpty else { return false }
            #if DEBUG
                dispatch(cmd, env)
                return true
            #else
                NSLog("CyrinxHILiOS command refused: commands run only in Debug builds")
                return false
            #endif
        }

        private static func dispatch(_ cmd: String, _ env: [String: String]) {
            log("automation cmd=\(cmd) env-keys=\(env.keys.filter { $0.hasPrefix("CYRINX_") }.sorted())")
            // Keep the screen on; iOS silences/throttles audio work when the app is
            // not foreground, so the harness must keep the device unlocked and the
            // app top (the analog of Android's top-visibility mic-silencing gotcha).
            UIApplication.shared.isIdleTimerDisabled = true

            DispatchQueue.global(qos: .userInitiated).async {
                var result: [String: Any] = ["cmd": cmd, "ok": false]
                if let request = env["CYRINX_REQUEST"] { result["request"] = request }
                do {
                    // Stream and link commands (StreamCommands.swift, LinkCommands.swift): the C
                    // streaming path and live link on RemoteIO.
                    let fields =
                        try StreamCommands.run(cmd, env: env, log: { log($0) }) ?? pcmCommand(cmd, env)
                    result.merge(fields) { $1 }
                    result["ok"] = true
                } catch {
                    log("automation \(cmd) failed: \(String(describing: error))")
                    result["err"] = String(describing: error)
                }
                result["log"] = logSnapshot()
                writeResult(result)
            }
        }

        /// The older commands, on whole PCM16 files. Throws unless the command did all it was asked.
        private static func pcmCommand(_ cmd: String, _ env: [String: String]) throws -> [String: Any] {
            switch cmd {
            case "rec_pcm": return try recordPCM(env)
            case "play_pcm": return try playPCM(env)
            case "bulk_decode": return try bulkDecode(env)
            case "noop": return [:]
            default: throw StreamCommands.Failure("unknown command \(cmd)")
            }
        }

        private static func number(
            _ env: [String: String], _ key: String, _ fallback: Double, _ range: ClosedRange<Double>
        )
            throws -> Double
        {
            guard let text = env[key] else { return fallback }
            // NaN is in no range.
            guard let value = Double(text), range.contains(value) else {
                throw StreamCommands.Failure("\(key) needs a number in \(range), got \(text)")
            }
            return value
        }

        private static func count(
            _ env: [String: String], _ key: String, _ fallback: Int, _ range: ClosedRange<Int>
        )
            throws -> Int
        {
            let value = try StreamCommands.integer(env, key, default: fallback)
            guard range.contains(value) else {
                throw StreamCommands.Failure("\(key) must be in \(range), got \(value)")
            }
            return value
        }

        private static func recordPCM(_ env: [String: String]) throws -> [String: Any] {
            let out = try StreamCommands.name(env, "CYRINX_OUT", default: "cap.pcm")
            let r = try IOSAudio.recordPCM(
                duration: number(env, "CYRINX_DURATION", 5, 0.01...3_600),
                sampleRate: number(env, "CYRINX_SR", 48_000, 8_000...192_000),
                channels: count(env, "CYRINX_CH", 1, 1...2), out: out, log: log)
            return ["frames": r.frames, "hw_rate": r.hwRate, "rms": r.rms, "peak": r.peak, "out": out]
        }

        private static func playPCM(_ env: [String: String]) throws -> [String: Any] {
            let input = try StreamCommands.name(env, "CYRINX_IN", default: "tx.pcm")
            try IOSAudio.playPCM(
                name: input, sampleRate: number(env, "CYRINX_SR", 48_000, 8_000...192_000),
                channels: count(env, "CYRINX_CH", 1, 1...2), log: log)
            return ["in": input]
        }

        private static func bulkDecode(_ env: [String: String]) throws -> [String: Any] {
            let input = try StreamCommands.name(env, "CYRINX_IN", default: "cap.pcm")
            let bin = Double(BulkDemod.SRATE) / Double(BulkDemod.NFFT)
            let band = 0...Double(BulkDemod.SRATE) / 2
            let fLo = try number(env, "CYRINX_FLO", 1_100, band)
            let fHi = try number(env, "CYRINX_FHI", 23_000, band)
            // The bins Cfg uses: neither the first nor the last, and room for two pilots.
            let (low, high) = (ceil(fLo / bin), floor(fHi / bin))
            guard low >= 1, high < Double(BulkDemod.NFFT / 2), high - low >= Double(BulkDemod.PILOT_EVERY)
            else {
                throw StreamCommands.Failure("no usable band from \(fLo) to \(fHi) Hz")
            }
            let nSym = try count(env, "CYRINX_NSYM", 64, 1...1_024)
            guard BulkDemod.Cfg(fLo: fLo, fHi: fHi, nSym: nSym).nBlocks > 0 else {
                throw StreamCommands.Failure("a frame of \(nSym) symbols in this band holds no block")
            }
            let t0 = Date()
            let dec = BulkDemod.decodeCapture(
                try Documents.read(input), channels: try count(env, "CYRINX_CH", 1, 1...2), fLo: fLo,
                fHi: fHi,
                nSym: nSym,
                nPayloads: try count(env, "CYRINX_NPAYLOADS", 5, 1...1_024),
                payloadSeedBase: try StreamCommands.integer(env, "CYRINX_SEEDBASE", default: 1_000), log: log)
            let spanS = Double(dec.spanSamples) / Double(BulkDemod.SRATE)
            let gp = spanS > 0 ? Double(dec.verified * BulkDemod.CRC_BLOCK * 8) / spanS : 0
            log(
                String(
                    format:
                        "bulk_decode TOTAL: verified=%d blocks (%d bytes) span=%.2fs goodput=%.0f bps wall_ms=%d",
                    dec.verified, dec.verified * BulkDemod.CRC_BLOCK, spanS, gp,
                    Int(Date().timeIntervalSince(t0) * 1000)))
            return [
                "verified": dec.verified, "verified_bytes": dec.verified * BulkDemod.CRC_BLOCK,
                "span_s": spanS,
                "goodput_bps": gp,
                "frames": dec.frames.map { fr -> [String: Any] in
                    [
                        "start": fr.start, "ok": fr.ok, "blocks_ok": fr.blocksOk,
                        "blocks_total": fr.blocksTotal,
                        "verified": fr.verified, "evm": fr.evm, "decode_ms": fr.decodeMs,
                    ]
                },
            ]
        }

        private static func writeResult(_ result: [String: Any]) {
            do {
                try Documents.writeJSON(result, to: "result.json")
                log("wrote result.json")
            } catch {
                log("result.json not written: \(String(describing: error))")
            }
        }
    }
#endif
