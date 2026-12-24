import CCyrinx
import Foundation
import Testing

/// JSON export of support bundles (C3-26): the committed fixture, determinism, the size query,
/// values JSON cannot hold, unknown kinds, and that no payload bytes appear.
@Suite struct CyrinxDiagJSONTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/diag")

    /// The fixture records without the versions record, whose registry digest changes whenever a
    /// profile is registered: the fixture should change only when the format or the writer does.
    static func fixtureBundle() throws -> [UInt8] {
        let recorder = try Diag.Recorder()
        try DiagFixture().recordAll(recorder.pointer)
        var source = try Diag.source(recorder)
        let records = try Diag.records(source.records)
        let first = records[0]
        #expect(first.kind == CYRINX_DIAG_KIND_VERSIONS)
        source.records.removeFirst(Int(first.view.record_bytes))
        return try Diag.bundle([source], revision: "fixture").get()
    }

    static func json(_ bundle: [UInt8]) -> (cyrinx_abi_status_t, [UInt8]) {
        var needed = 0
        let query = bundle.withUnsafeBufferPointer {
            cyrinx_diag_bundle_to_json($0.baseAddress, $0.count, nil, 0, &needed)
        }
        guard query == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL else { return (query, []) }
        var out = [UInt8](repeating: 0, count: needed)
        var written = 0
        let status = bundle.withUnsafeBufferPointer {
            cyrinx_diag_bundle_to_json($0.baseAddress, $0.count, &out, out.count, &written)
        }
        return (status, Array(out[0..<written]))
    }

    /// The library writes exactly the committed bundle and JSON. Regenerate them, after a
    /// deliberate format or writer change, with CYRINX_DIAG_WRITE_FIXTURES=1 swift test --filter
    /// CyrinxDiagJSONTests; the schema test in Tests/ContractTools then validates the new JSON.
    @Test func exportMatchesTheCommittedFixture() throws {
        let bundle = try Self.fixtureBundle()
        let (status, json) = Self.json(bundle)
        try #require(status == CYRINX_STATUS_OK)
        let bundleURL = Self.fixtures.appendingPathComponent("bundle-v1.cxdiag")
        let jsonURL = Self.fixtures.appendingPathComponent("bundle-v1.json")
        if ProcessInfo.processInfo.environment["CYRINX_DIAG_WRITE_FIXTURES"] == "1" {
            try FileManager.default.createDirectory(at: Self.fixtures, withIntermediateDirectories: true)
            try Data(bundle).write(to: bundleURL)
            try Data(json).write(to: jsonURL)
        }
        #expect(Array(try Data(contentsOf: bundleURL)) == bundle)
        #expect(Array(try Data(contentsOf: jsonURL)) == json)
        // The committed bundle still opens and exports to the committed JSON.
        let committed = Array(try Data(contentsOf: bundleURL))
        #expect(Self.json(committed).1 == json)
        let parsed = try JSONSerialization.jsonObject(with: Data(json)) as? [String: Any]
        #expect(parsed?["format"] as? String == "cyrinx-diagnostic-bundle")
    }

    @Test func exportIsDeterministicAndSized() throws {
        let bundle = try Self.fixtureBundle()
        let (_, first) = Self.json(bundle)
        let (_, second) = Self.json(bundle)
        #expect(first == second && first.last == 0x0A)
        var short = [UInt8](repeating: 0x5A, count: first.count - 1)
        var written = 0
        let status = bundle.withUnsafeBufferPointer {
            cyrinx_diag_bundle_to_json($0.baseAddress, $0.count, &short, short.count, &written)
        }
        #expect(status == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL && written == first.count)
        #expect(short.allSatisfy { $0 == 0x5A })
        var broken = bundle
        broken[40] ^= 1
        #expect(Self.json(broken).0 == CYRINX_STATUS_ERR_DECODE)
        #expect(cyrinx_diag_bundle_to_json(nil, 0, nil, 0, &written) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// The export rereads the bundle while writing, so an output buffer that shares any byte with
    /// the bundle is refused before anything is written: the fixture in a buffer large enough for
    /// its export, passed as both input and output, once at the same address and once shifted by
    /// one byte. A buffer that only touches the bundle's end is accepted.
    @Test func overlappingInputAndOutputAreRefused() throws {
        let bundle = try Self.fixtureBundle()
        let (_, expected) = Self.json(bundle)
        let capacity = bundle.count + expected.count + 1
        var shared = bundle + [UInt8](repeating: 0x5A, count: capacity - bundle.count)
        let before = shared
        for shift in [0, 1] {
            var written = 0
            let status = shared.withUnsafeMutableBufferPointer { buffer -> cyrinx_abi_status_t in
                let base = buffer.baseAddress!
                return cyrinx_diag_bundle_to_json(
                    base, bundle.count, base + shift, buffer.count - shift, &written)
            }
            #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "shift \(shift)")
            #expect(written == 0)
            #expect(shared == before)
        }
        var written = 0
        let status = shared.withUnsafeMutableBufferPointer { buffer -> cyrinx_abi_status_t in
            let base = buffer.baseAddress!
            return cyrinx_diag_bundle_to_json(
                base, bundle.count, base + bundle.count, buffer.count - bundle.count, &written)
        }
        #expect(status == CYRINX_STATUS_OK)
        #expect(Array(shared[bundle.count..<(bundle.count + written)]) == expected)
    }

    @Test func valuesJSONCannotHoldAreStrings() throws {
        let text = (String(bytes: Self.json(try Self.fixtureBundle()).1, encoding: .utf8) ?? "")
        // The fixture batch result has evm 0.125, a primary pilot RMS of -0.0 and an MRC RMS of
        // infinity.
        #expect(text.contains("\"result.evm_rms\":0.125"))
        #expect(text.contains("\"result.primary_holdout_pilot_rms\":-0"))
        #expect(text.contains("\"result.mrc_holdout_pilot_rms\":\"Infinity\""))
        #expect(text.contains("\"value\":\"Pixel 7a \u{2013} bottom mic\""))
    }

    /// A record of a kind this library does not know (made by relabelling a gap and re-signing)
    /// is exported with no fields, only its payload's digest.
    @Test func unknownKindsAreExportedWithoutTheirPayload() throws {
        var bundle = try Self.fixtureBundle()
        var offset = 0
        var length = 0
        try #require(
            bundle.withUnsafeBufferPointer {
                cyrinx_diag_bundle_records($0.baseAddress, $0.count, 0, &offset, &length)
            } == CYRINX_STATUS_OK)
        let records = try Diag.records(Array(bundle[offset..<(offset + length)]))
        let gap = try #require(records.first { $0.kind == CYRINX_DIAG_KIND_GAP })
        let at = offset + Int(gap.view.payload_offset) - 32
        bundle[at] = 99
        Diag.resign(&bundle)
        let (status, json) = Self.json(bundle)
        try #require(status == CYRINX_STATUS_OK)
        let payload = Array(bundle[(at + 32)..<(at + 32 + Int(gap.view.payload_bytes))])
        let digest = Diag.sha256(payload).map { String(format: "%02x", $0) }.joined()
        let text = (String(bytes: json, encoding: .utf8) ?? "")
        #expect(text.contains("\"kind\":99,\"kind_name\":null"))
        #expect(text.contains("\"fields\":null,\"payload_sha256\":\"\(digest)\""))
    }

    /// No 8-byte run of any payload or message given to the recorder appears in the JSON, as bytes
    /// or as hex; their digests do. A bundle with an opt-in raw section exports the raw section's
    /// length and digest, not its bytes.
    @Test func exportHoldsNoPayloadBytes() throws {
        let fixture = DiagFixture()
        let bundle = try Self.fixtureBundle()
        let (_, json) = Self.json(bundle)
        let text = (String(bytes: json, encoding: .utf8) ?? "")
        var secrets = [fixture.batchPayload, fixture.controlPayload, DiagFixture.receivedMessage]
        secrets += (0..<3).map { DiagFixture.effectMessage($0) }
        for (index, secret) in secrets.enumerated() {
            let hex = secret.map { String(format: "%02x", $0) }.joined()
            var start = 0
            while start + 16 <= hex.count {
                let window = String(hex.dropFirst(start).prefix(16))
                #expect(!text.contains(window), "secret \(index) at \(start / 2)")
                start += 2
            }
            #expect(!Diag.containsAnyWindow(json, of: secret), "secret \(index)")
            #expect(text.contains(Diag.sha256(secret).map { String(format: "%02x", $0) }.joined()))
        }
        let recorder = try Diag.Recorder()
        try fixture.recordAll(recorder.pointer)
        let source = try Diag.source(recorder)
        let withRaw = fixture.batchPayload.withUnsafeBufferPointer { payload -> [UInt8]? in
            let raw = cyrinx_diag_raw_section_t(
                bytes: payload.baseAddress, length: UInt64(payload.count), content: CYRINX_DIAG_RAW_PAYLOAD,
                source_id: 7, start: 0, channels: 0, sample_rate: 0)
            return try? Diag.bundle([source], raw: [raw]).get()
        }
        let (rawStatus, rawJSON) = Self.json(try #require(withRaw))
        #expect(rawStatus == CYRINX_STATUS_OK)
        #expect(!Diag.containsAnyWindow(rawJSON, of: fixture.batchPayload))
        let rawText = (String(bytes: rawJSON, encoding: .utf8) ?? "")
        #expect(rawText.contains("\"contains_raw\":true"))
        #expect(rawText.contains("\"bytes\":300"))
        let parsed = try JSONSerialization.jsonObject(with: Data(rawJSON)) as? [String: Any]
        let sections = try #require(parsed?["raw_sections"] as? [[String: Any]])
        try #require(sections.count == 1)
        let keys = Set(sections[0].keys)
        #expect(keys == ["content", "source_id", "start", "channels", "sample_rate", "bytes", "sha256"])
        let digest = Diag.sha256(fixture.batchPayload).map { String(format: "%02x", $0) }.joined()
        #expect(sections[0]["sha256"] as? String == digest)
        #expect(sections[0]["content"] as? Int == Int(CYRINX_DIAG_RAW_PAYLOAD))
    }

    /// Seeded corruptions of a bundle with its hashes recomputed: every bundle that opens exports
    /// JSON that Foundation parses, and every one that does not open exports nothing.
    @Test func corruptedBundlesExportValidJSONOrNothing() throws {
        let original = try Self.fixtureBundle()
        var random = Diag.Random(0x15_0D)
        var exported = 0
        var refused = 0
        var round = 0
        while round < 600 {
            var bytes = original
            CyrinxDiagFuzzTests.mutate(&bytes, &random)
            Diag.resign(&bytes)
            let (status, json) = Self.json(bytes)
            #expect(status == Diag.open(bytes).0, "round \(round): export and open disagree")
            if status == CYRINX_STATUS_OK {
                exported += 1
                #expect((try? JSONSerialization.jsonObject(with: Data(json))) != nil, "round \(round)")
            } else {
                refused += 1
                #expect(json.isEmpty)
            }
            round += 1
        }
        #expect(exported > 50 && refused > 50)
    }

    /// The export is byte-identical whatever the calling thread's numeric locale, including one
    /// whose decimal point is several bytes (U+066B in ar_EG on macOS and in ps_AF on Linux).
    @Test func exportIsTheSameInEveryLocale() throws {
        let bundle = try Self.fixtureBundle()
        let (_, reference) = Self.json(bundle)
        #if os(Linux)
            let multibyte = "ps_AF.UTF-8"
        #else
            let multibyte = "ar_EG.UTF-8"
        #endif
        for name in ["de_DE.UTF-8", multibyte, "fr_FR.UTF-8"] {
            let locale = try #require(
                newlocale(LC_NUMERIC_MASK, name, nil), "locale \(name) is not installed")
            let previous = uselocale(locale)
            var probe = [CChar](repeating: 0, count: 16)
            _ = withVaList([0.5]) { vsnprintf(&probe, probe.count, "%.1f", $0) }
            let localized = String(cString: probe)
            let (status, json) = Self.json(bundle)
            uselocale(previous)
            freelocale(locale)
            #expect(
                localized != "0.5", "\(name) did not change the decimal point, so this case proves nothing")
            #expect(status == CYRINX_STATUS_OK && json == reference, "\(name)")
        }
    }

    /// Review finding (round 3): the decimal point was read from shared locale state, which another
    /// thread's export in a different locale could change mid-export. Exports running concurrently
    /// in the C and German locales all give the reference bytes. (On macOS the race did not
    /// reproduce with the old code either; the reviewer's reproduction was on glibc.)
    @Test func concurrentExportsInDifferentLocalesAgree() async throws {
        let bundle = try Self.fixtureBundle()
        let (_, reference) = Self.json(bundle)
        let results = await withTaskGroup(of: Bool.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    let name = worker % 2 == 0 ? "de_DE.UTF-8" : "C"
                    guard let locale = newlocale(LC_NUMERIC_MASK, name, nil) else { return false }
                    let previous = uselocale(locale)
                    defer {
                        uselocale(previous)
                        freelocale(locale)
                    }
                    return (0..<200).allSatisfy { _ in Self.json(bundle) == (CYRINX_STATUS_OK, reference) }
                }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(results.count == 8 && results.allSatisfy { $0 })
    }

    /// A session commit that still carries an identity (made by relabelling a lifecycle change
    /// and re-signing) is exported like an undecodable record: no fields, only the digest.
    @Test func unredactedCommitsAreExportedWithoutTheirFields() throws {
        let recorder = try Diag.Recorder()
        #expect(DiagFixture.recordSession(recorder.pointer, CYRINX_DIAG_TIME_SAMPLE_CLOCK) == [0, 0])
        var bundle = try Diag.bundle([try Diag.source(recorder)]).get()
        var offset = 0
        var length = 0
        try #require(
            bundle.withUnsafeBufferPointer {
                cyrinx_diag_bundle_records($0.baseAddress, $0.count, 0, &offset, &length)
            } == CYRINX_STATUS_OK)
        let commit = try Diag.records(Array(bundle[offset..<(offset + length)]))[1]
        // The second change has value 10; make it a local-identity change.
        bundle[offset + Int(commit.view.payload_offset) + 64] = UInt8(
            CYRINX_SESSION_CHANGE_LOCAL_IDENTITY.rawValue)
        Diag.resign(&bundle)
        let (status, json) = Self.json(bundle)
        try #require(status == CYRINX_STATUS_OK)
        let parsed = try JSONSerialization.jsonObject(with: Data(json)) as? [String: Any]
        let sources = try #require(parsed?["sources"] as? [[String: Any]])
        let records = try #require(sources.first?["records"] as? [[String: Any]])
        #expect(records[0]["fields"] is [String: Any], "the step is still shown")
        #expect(records[1]["fields"] is NSNull)
        #expect(records[1]["payload_sha256"] is String)
    }
}
