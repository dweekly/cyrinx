import CCyrinx
import CRealtimeProbe
import Foundation
import Testing

/// The real-time contract of the streaming transmitter's render path (C3-10, gate spec
/// "Real-time-path proof mechanism"): an allocator probe with its negative control, a source
/// audit of the render path with its own, and the render cost on this machine. The soak and the
/// two-thread test are in CyrinxStreamTXSoakTests and CyrinxStreamTXThreadTests.
@Suite struct CyrinxStreamTXRealtimeTests {
    static let pads = StreamTX.Pads()

    // MARK: Allocator probe

    /// The negative control: one deliberate allocation inside a probe window must be counted.
    /// Without it, a zero count from render could mean the probe saw nothing.
    @Test func probeCatchesADeliberateAllocation() {
        let mechanism = String(cString: cyrinx_rt_probe_mechanism())
        #expect(["malloc_logger", "malloc_replaced", "sanitizer_hooks"].contains(mechanism))
        var allocations: UInt64 = 0
        var deallocations: UInt64 = 0
        let began = cyrinx_rt_probe_begin()
        cyrinx_rt_probe_allocate_once()
        let ended = cyrinx_rt_probe_end(&allocations, &deallocations)
        #expect(began == 0 && ended == 0)
        #expect(allocations >= 1, "the \(mechanism) probe missed a malloc")
        #expect(deallocations >= 1, "the \(mechanism) probe missed a free")
        // An empty window counts nothing. No expectation runs inside it: recording one allocates.
        let opened = cyrinx_rt_probe_begin()
        let closed = cyrinx_rt_probe_end(&allocations, &deallocations)
        #expect(opened == 0 && closed == 0)
        #expect(allocations == 0 && deallocations == 0)
    }

    /// The same probe sees the encoder allocate inside prepare, so it can see allocations made
    /// inside the C library, not only in the probe's own file.
    @Test func probeSeesAllocationsInsideTheLibrary() throws {
        let context = try StreamTX.Context(StreamTX.config())
        _ = try context.enqueueOrThrow(.init(profile: try StreamTX.profile(6), payload: [1, 2, 3]))
        var allocations: UInt64 = 0
        var deallocations: UInt64 = 0
        let began = cyrinx_rt_probe_begin()
        let status = cyrinx_stream_tx_prepare(context.tx, nil)
        let ended = cyrinx_rt_probe_end(&allocations, &deallocations)
        #expect(began == 0 && ended == 0)
        #expect(status == CYRINX_STATUS_OK)
        #expect(allocations > 0 && allocations == deallocations)
    }

    // MARK: Source audit

    /// Calls permitted between the REALTIME PATH markers of cyrinx_stream_tx.c.
    static let permittedCalls = Set(
        ("memcpy memset atomic_load_explicit atomic_store_explicit atomic_fetch_add_explicit "
            + "atomic_compare_exchange_strong_explicit finish_active cyrinx_stream_tx_render sizeof "
            + "cyrinx_internal_stream_tx_render starts_late if for while switch return").split(separator: " ")
            .map(
                String.init))

    /// Identifiers used as calls in C source, with comments removed. A call through a
    /// parenthesized or indexed expression, such as `(*tx->callback)(tx)` or
    /// `handlers[kind](tx)`, is reported as "indirect call".
    static func calls(in source: String) -> Set<String> {
        let noBlock = source.replacingOccurrences(
            of: #"/\*[\s\S]*?\*/"#, with: " ", options: .regularExpression)
        let noLine = noBlock.replacingOccurrences(of: #"//[^\n]*"#, with: " ", options: .regularExpression)
        let pattern = try? NSRegularExpression(pattern: #"([A-Za-z_][A-Za-z0-9_]*)\s*\("#)
        let range = NSRange(noLine.startIndex..., in: noLine)
        var found = Set<String>()
        pattern?.enumerateMatches(in: noLine, range: range) { match, _, _ in
            if let match, let name = Range(match.range(at: 1), in: noLine) {
                found.insert(String(noLine[name]))
            }
        }
        if noLine.range(of: #"[\)\]]\s*\("#, options: .regularExpression) != nil {
            found.insert("indirect call")
        }
        return found
    }

    static func realtimeSection() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/CCyrinx/cyrinx_stream_tx.c"), encoding: .utf8)
        let begin = try #require(source.range(of: "REALTIME PATH BEGIN"))
        let end = try #require(source.range(of: "/* REALTIME PATH END */"))
        // Start after the comment that holds the begin marker.
        let body = try #require(source.range(of: "*/", range: begin.upperBound..<end.lowerBound))
        return String(source[body.upperBound..<end.lowerBound])
    }

    @Test func renderPathCallsOnlyCopiesAndAtomics() throws {
        let section = try Self.realtimeSection()
        // Both definitions, not only call sites, are inside the audited text.
        #expect(section.contains("static void finish_active(cyrinx_stream_tx_t *tx"))
        #expect(section.contains("cyrinx_abi_status_t cyrinx_stream_tx_render(cyrinx_stream_tx_t *tx"))
        #expect(
            section.contains("cyrinx_abi_status_t cyrinx_internal_stream_tx_render(cyrinx_stream_tx_t *tx"))
        let forbidden = Self.calls(in: section).subtracting(Self.permittedCalls)
        #expect(forbidden.isEmpty, "render path calls \(forbidden.sorted())")
    }

    /// Negative controls for the audit: one injected allocation, lock, wait, log, or callback,
    /// direct or through a function pointer, must each be reported by name. Each entry is the
    /// injected statement and the name the audit must report.
    static let injections =
        #"malloc(16);=malloc|free(p);=free|pthread_mutex_lock(&m);=pthread_mutex_lock"#
        + #"|pthread_cond_wait(&c, &m);=pthread_cond_wait|printf("x");=printf|os_log(log, "x");=os_log"#
        + #"|tx->callback(tx);=callback|(*tx->callback)(tx);=indirect call"#
        + #"|handlers[input->kind](session, input);=indirect call"#
        + #"|cyrinx_profile_v2_validate(p);=cyrinx_profile_v2_validate|kiss_fftr(cfg, in, out);=kiss_fftr"#

    /// Where to inject: inside the renderer, and inside finish_active, which completes and cancels.
    static let anchors = ["size_t i = 0;", "slot->end_index = at;"]

    @Test(arguments: injections.split(separator: "|").map(String.init), anchors)
    func auditCatchesInjectedForbiddenCall(injection: String, anchor: String) throws {
        let parts = injection.components(separatedBy: "=")
        let section = try Self.realtimeSection()
        #expect(section.components(separatedBy: anchor).count == 2, "anchor \(anchor) occurs once")
        let tampered = section.replacingOccurrences(of: anchor, with: "\(anchor)\n    \(parts[0])")
        #expect(tampered != section)
        let forbidden = Self.calls(in: tampered).subtracting(Self.permittedCalls)
        #expect(forbidden == [parts[1]], "audit reported \(forbidden.sorted()) for \(parts[0]) at \(anchor)")
    }

    // MARK: Cost

    /// Render cost on this machine: 16 prepared profile-9 frames, half rendered in 256-sample
    /// calls and half in one-sample calls. Printed for the record; the assertion is only the
    /// plan's 4x real-time budget at 48 kHz.
    /// Nanoseconds per sample of rendering `samples` samples in calls of `callSize`.
    static func timeRender(_ tx: OpaquePointer, samples: Int, callSize: Int) -> Double {
        var buffer = [Float](repeating: 0, count: callSize)
        let start = DispatchTime.now().uptimeNanoseconds
        buffer.withUnsafeMutableBufferPointer { pointer in
            var done = 0
            while done < samples {
                _ = cyrinx_stream_tx_render(tx, pointer.baseAddress!, callSize)
                done += callSize
            }
        }
        let rendered = (samples + callSize - 1) / callSize * callSize
        return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(rendered)
    }

    @Test func renderCostOnThisMachine() throws {
        let context = try StreamTX.Context(StreamTX.config(messages: 16, prepared: 16, bytes: 1 << 20))
        let message = StreamTX.Message(profile: try StreamTX.profile(9), payload: C3V2.varied(4_000, seed: 9))
        var prepareNanoseconds: UInt64 = 0
        for _ in 0..<16 {
            _ = try context.enqueueOrThrow(message)
            let start = DispatchTime.now().uptimeNanoseconds
            #expect(cyrinx_stream_tx_prepare(context.tx, nil) == CYRINX_STATUS_OK)
            prepareNanoseconds += DispatchTime.now().uptimeNanoseconds - start
        }
        // The first eight messages in 256-sample calls, the last eight in one-sample calls.
        let half = 8 * (216_256 + Self.pads.tail + Self.pads.gap)
        let large = Self.timeRender(context.tx, samples: half + Self.pads.lead - Self.pads.gap, callSize: 256)
        let single = Self.timeRender(context.tx, samples: half, callSize: 1)
        let realtime = 1e9 / 48_000 / large
        let perPrepare = Double(prepareNanoseconds) / 16 / 1e6
        print(
            String(
                format:
                    "stream TX cost: render %.3f ns/sample in 256-sample calls (%.0fx real time at 48 kHz), "
                    + "%.1f ns per one-sample call; "
                    + "prepare %.2f ms per profile-9 frame (frame lasts 4505 ms)",
                large, realtime, single, perPrepare))
        #expect(realtime > 4)
        #expect(context.snapshot().messages_completed == 16)
    }
}
