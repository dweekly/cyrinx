import CCyrinx
import Foundation

// cyrinx-diag-json: print a diagnostic support bundle as JSON.
//
//   swift run cyrinx-diag-json path/to/bundle.cxdiag > bundle.json
//
// The bundle is validated in full first (hashes, structure, limits); a bundle that does not
// validate prints the reason and exits 1. The JSON never contains payload or message bytes,
// and for an opt-in raw section only its length and SHA-256.

func fail(_ message: String, code: Int32 = 1) -> Never {
    try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
    exit(code)
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else { fail("usage: cyrinx-diag-json <bundle>", code: 2) }
let path = arguments[1]
// A file over the format's limit cannot be a bundle. The file is opened once; its size is taken
// from that handle, not the path (a symlink names a different file than it opens), and at most
// the limit plus one byte is read from it.
guard let handle = FileHandle(forReadingAtPath: path) else { fail("cannot read \(path)") }
defer { try? handle.close() }
guard let size = try? handle.seekToEnd() else { fail("cannot read \(path)") }
guard size <= UInt64(CYRINX_DIAG_BUNDLE_MAX_BYTES) else {
    fail("not a readable bundle: larger than \(CYRINX_DIAG_BUNDLE_MAX_BYTES) bytes")
}
let data: Data
do {
    try handle.seek(toOffset: 0)
    data = try handle.read(upToCount: Int(CYRINX_DIAG_BUNDLE_MAX_BYTES) + 1) ?? Data()
} catch {
    fail("cannot read \(path)")
}
guard data.count <= Int(CYRINX_DIAG_BUNDLE_MAX_BYTES) else {
    fail("not a readable bundle: larger than \(CYRINX_DIAG_BUNDLE_MAX_BYTES) bytes")
}
var needed = 0
let query = data.withUnsafeBytes { raw in
    cyrinx_diag_bundle_to_json(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, nil, 0, &needed)
}
guard query == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL else {
    switch query {
    case CYRINX_STATUS_ERR_UNSUPPORTED: fail("not a readable bundle: a later format version, or over a size limit")
    case CYRINX_STATUS_ERR_DECODE: fail("not a readable bundle: truncated, corrupted or inconsistent")
    default: fail("not a readable bundle: status \(query)")
    }
}
var json = Data(count: needed)
var written = 0
let status = data.withUnsafeBytes { raw in
    json.withUnsafeMutableBytes { out in
        cyrinx_diag_bundle_to_json(
            raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
            out.bindMemory(to: UInt8.self).baseAddress, out.count, &written)
    }
}
guard status == CYRINX_STATUS_OK, written == json.count else { fail("export failed: status \(status)") }
do { try FileHandle.standardOutput.write(contentsOf: json) } catch { fail("cannot write the export: \(error)") }
