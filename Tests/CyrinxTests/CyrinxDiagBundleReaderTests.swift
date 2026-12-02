import CCyrinx
import Foundation
import Testing

/// Reading support bundles (C3-26): versions, unknown sections, truncation, limits, and seeded
/// corruption with and without re-signing.
@Suite struct CyrinxDiagBundleReaderTests {
    static func bundle() throws -> [UInt8] {
        try Diag.bundle(try CyrinxDiagBundleTests.twoSources()).get()
    }

    @Test func aLaterMajorVersionIsUnsupportedAndAnEarlierOneCorrupt() throws {
        var bundle = try Self.bundle()
        bundle[8] = 2
        #expect(Diag.open(bundle).0 == CYRINX_STATUS_ERR_UNSUPPORTED)
        Diag.resign(&bundle)
        #expect(Diag.open(bundle).0 == CYRINX_STATUS_ERR_UNSUPPORTED)
        bundle[8] = 0
        Diag.resign(&bundle)
        #expect(Diag.open(bundle).0 == CYRINX_STATUS_ERR_DECODE)
    }

    /// A later minor version may add header bytes and optional sections; this reader skips them.
    /// An unknown section marked required is refused.
    @Test func laterMinorAdditionsAreSkippedAndUnknownRequiredSectionsRefused() throws {
        let original = try Self.bundle()
        let body: [UInt8] = Array("future section".utf8)
        var section = [UInt8](repeating: 0, count: 48) + body
        Diag.put32(&section, 0, 77)
        Diag.put64(&section, 8, UInt64(body.count))
        var later = Array(original[0..<32]) + [UInt8](repeating: 0xEE, count: 16)
        later += original[32..<(original.count - 32)] + section + [UInt8](repeating: 0, count: 32)
        later[10] = 3  // minor 3
        Diag.put32(&later, 12, 48)
        Diag.put32(&later, 24, Diag.get32(original, 24) + 1)
        Diag.resign(&later)
        let (status, info) = Diag.open(later)
        #expect(status == CYRINX_STATUS_OK)
        #expect(info.format_minor == 3 && info.skipped_sections == 1 && info.section_count == 4)

        Diag.put32(&later, later.count - 32 - 48 - body.count + 4, CYRINX_DIAG_SECTION_FLAG_REQUIRED)
        Diag.resign(&later)
        #expect(Diag.open(later).0 == CYRINX_STATUS_ERR_UNSUPPORTED)
    }

    @Test func everyTruncationIsRejected() throws {
        let bundle = try Self.bundle()
        var length = 0
        var accepted = 0
        while length < bundle.count {
            var truncated = Array(bundle[0..<length])
            if Diag.open(truncated).0 == CYRINX_STATUS_OK { accepted += 1 }
            Diag.resign(&truncated)  // even with its hashes and size made to agree
            if Diag.open(truncated).0 == CYRINX_STATUS_OK { accepted += 1 }
            length += 1
        }
        #expect(accepted == 0)
        #expect(Diag.open(bundle).0 == CYRINX_STATUS_OK)
    }

    @Test func limitsAndArgumentsAreChecked() throws {
        let bundle = try Self.bundle()
        var info = Diag.emptyInfo()
        // A claimed length over the limit is refused before any byte past the magic is read.
        #expect(
            bundle.withUnsafeBufferPointer {
                cyrinx_diag_bundle_open($0.baseAddress, Int(CYRINX_DIAG_BUNDLE_MAX_BYTES) + 1, &info)
            } == CYRINX_STATUS_ERR_DECODE)
        #expect(cyrinx_diag_bundle_open(nil, 0, &info) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        info.abi_version = 2
        info.format_major = 99
        #expect(
            bundle.withUnsafeBufferPointer { cyrinx_diag_bundle_open($0.baseAddress, $0.count, &info) }
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(info.format_major == 99)
        var tooMany = bundle
        Diag.put32(&tooMany, 24, CYRINX_DIAG_BUNDLE_MAX_SECTIONS + 1)
        Diag.resign(&tooMany)
        #expect(Diag.open(tooMany).0 == CYRINX_STATUS_ERR_DECODE)
        var wrongMagic = bundle
        wrongMagic[0] = 0x63
        #expect(Diag.open(wrongMagic).0 == CYRINX_STATUS_ERR_DECODE)
        var flagged = bundle
        flagged[28] = 1  // claims raw content that is not there
        Diag.resign(&flagged)
        #expect(Diag.open(flagged).0 == CYRINX_STATUS_ERR_DECODE)
    }

    struct Outcomes {
        var opened = 0
        var refused = 0
        var recordsDecoded = 0
    }

    /// Seeded corruption. Without re-signing, every change must be caught. With re-signing (the
    /// hashes and size recomputed), the structural checks behind the hashes are what is
    /// exercised; whatever opens is then walked and decoded record by record. Under the
    /// AddressSanitizer and UndefinedBehaviorSanitizer runs this is the memory-safety fuzz.
    @Test func corruptedBundlesAreReadSafely() throws {
        let original = try Self.bundle()
        var random = Diag.Random(0xB0D1E)
        var unsigned = 0
        var outcomes = Outcomes()
        var round = 0
        while round < 2_000 {
            var bytes = original
            CyrinxDiagFuzzTests.mutate(&bytes, &random)
            if bytes != original && Diag.open(bytes).0 == CYRINX_STATUS_OK { unsigned += 1 }
            Diag.resign(&bytes)
            Self.readEverything(bytes, &outcomes)
            round += 1
        }
        #expect(unsigned == 0)
        #expect(outcomes.opened > 100 && outcomes.refused > 100 && outcomes.recordsDecoded > 1_000)
    }

    static func readEverything(_ bytes: [UInt8], _ outcomes: inout Outcomes) {
        let (status, info) = Diag.open(bytes)
        guard status == CYRINX_STATUS_OK else {
            outcomes.refused += 1
            return
        }
        outcomes.opened += 1
        _ = Diag.manifest(bytes)
        var source: UInt32 = 0
        while source < info.source_count {
            var offset = 0
            var length = 0
            let located = bytes.withUnsafeBufferPointer {
                cyrinx_diag_bundle_records($0.baseAddress, $0.count, source, &offset, &length)
            }
            if located == CYRINX_STATUS_OK {
                outcomes.recordsDecoded +=
                    CyrinxDiagFuzzTests.decodeAll(Array(bytes[offset..<(offset + length)])).decoded
            }
            source += 1
        }
    }
}
