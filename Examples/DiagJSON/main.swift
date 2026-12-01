import CCyrinx
import Foundation

// cyrinx-diag-json: print a diagnostic support bundle as JSON.
//
//   swift run cyrinx-diag-json path/to/bundle.cxdiag > bundle.json
//
// The bundle is validated in full first (hashes, structure, limits); a bundle that does not
// validate prints the reason and exits 1. The JSON never contains payload or message bytes,
// and for an opt-in raw section only its length and SHA-256.

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: cyrinx-diag-json <bundle>\n".utf8))
    exit(2)
}
guard let data = FileManager.default.contents(atPath: arguments[1]) else {
    FileHandle.standardError.write(Data("cannot read \(arguments[1])\n".utf8))
    exit(1)
}
let bundle = [UInt8](data)
var needed = 0
let query = bundle.withUnsafeBufferPointer { cyrinx_diag_bundle_to_json($0.baseAddress, $0.count, nil, 0, &needed) }
guard query == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL else {
    let reason: String
    switch query {
    case CYRINX_STATUS_ERR_UNSUPPORTED: reason = "written by a later format version, or over a size limit"
    case CYRINX_STATUS_ERR_DECODE: reason = "truncated, corrupted or inconsistent"
    default: reason = "status \(query)"
    }
    FileHandle.standardError.write(Data("not a readable bundle: \(reason)\n".utf8))
    exit(1)
}
var json = [UInt8](repeating: 0, count: needed)
var written = 0
let status = bundle.withUnsafeBufferPointer {
    cyrinx_diag_bundle_to_json($0.baseAddress, $0.count, &json, json.count, &written)
}
guard status == CYRINX_STATUS_OK else {
    FileHandle.standardError.write(Data("export failed: status \(status)\n".utf8))
    exit(1)
}
FileHandle.standardOutput.write(Data(json[0..<written]))
