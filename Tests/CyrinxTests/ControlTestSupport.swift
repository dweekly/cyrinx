import CCyrinx
import Foundation

struct ControlPCMCase: Decodable {
    let geometry: UInt32
    let `class`: UInt32
    let payloadHex: String
    let frameSamples: Int
    let stride: Int
    let file: String
    let storedSamples: Int

    enum CodingKeys: String, CodingKey {
        case geometry, `class`, stride, file
        case payloadHex = "payload_hex"
        case frameSamples = "frame_samples"
        case storedSamples = "stored_samples"
    }

    var payload: [UInt8] {
        var bytes: [UInt8] = []
        var index = payloadHex.startIndex
        while index < payloadHex.endIndex {
            let next = payloadHex.index(index, offsetBy: 2)
            bytes.append(UInt8(payloadHex[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }
}

struct ControlPCMManifest: Decodable {
    let format: String
    let floatAbsTol: Double
    let cases: [ControlPCMCase]

    enum CodingKeys: String, CodingKey {
        case format, cases
        case floatAbsTol = "float_abs_tol"
    }
}

/// Helpers shared by the control-bearer suites (C3-12).
enum Control {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Geometry ids are 1...count; class ids 1 (ACK), 2 (beacon), 3 (capability): those every geometry
    /// has. The compact geometry's text classes, 4 and 5, are in CyrinxControlTextTests.
    static let geometries = Array(CYRINX_CONTROL_GEOMETRY_S120_K45...CYRINX_CONTROL_GEOMETRY_COUNT)
    /// The Reed-Solomon multi-tone geometries, without the compact frame.
    static let toneGeometries = geometries.filter { $0 != CYRINX_CONTROL_GEOMETRY_COMPACT }
    static let classes = Array(CYRINX_CONTROL_CLASS_ACK...CYRINX_CONTROL_CLASS_CAPABILITY)

    static func slot(_ messageClass: UInt32) -> Int {
        switch messageClass {
        case CYRINX_CONTROL_CLASS_ACK: return Int(CYRINX_CONTROL_ACK_SLOT_BYTES)
        case CYRINX_CONTROL_CLASS_BEACON: return Int(CYRINX_CONTROL_BEACON_SLOT_BYTES)
        case CYRINX_CONTROL_CLASS_TEXT: return Int(CYRINX_CONTROL_TEXT_SLOT_BYTES)
        case CYRINX_CONTROL_CLASS_LONG_TEXT: return Int(CYRINX_CONTROL_LONG_TEXT_SLOT_BYTES)
        default: return Int(CYRINX_CONTROL_CAPABILITY_SLOT_BYTES)
        }
    }

    static var fixtures: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/control", isDirectory: true)
    }

    static func pcmManifest() throws -> ControlPCMManifest {
        let data = try Data(contentsOf: fixtures.appendingPathComponent("pcm_manifest.json"))
        return try JSONDecoder().decode(ControlPCMManifest.self, from: data)
    }

    static func float32(_ file: String) throws -> [Float] {
        let data = try Data(contentsOf: fixtures.appendingPathComponent(file))
        return data.withUnsafeBytes { raw in
            (0..<(data.count / 4)).map {
                Float(bitPattern: UInt32(littleEndian: raw.load(fromByteOffset: $0 * 4, as: UInt32.self)))
            }
        }
    }

    static func frameSamples(_ geometry: UInt32, _ messageClass: UInt32) -> Int? {
        var samples: UInt64 = 0
        guard cyrinx_control_frame_samples(geometry, messageClass, &samples) == CYRINX_STATUS_OK else {
            return nil
        }
        return Int(samples)
    }

    /// One transmitted frame, or nil on any failure status.
    static func encode(_ geometry: UInt32, _ messageClass: UInt32, _ payload: [UInt8]) -> [Float]? {
        guard let count = frameSamples(geometry, messageClass) else { return nil }
        var pcm = [Float](repeating: 0, count: count)
        var written = 0
        let status = payload.withUnsafeBufferPointer { bytes in
            cyrinx_control_encode(
                geometry, messageClass, bytes.baseAddress, bytes.count, &pcm, pcm.count, &written)
        }
        return status == CYRINX_STATUS_OK && written == count ? pcm : nil
    }

    static func emptyGeometry() -> cyrinx_control_geometry_t {
        var geometry = cyrinx_control_geometry_t()
        geometry.struct_size = CYRINX_CONTROL_GEOMETRY_V1_SIZE
        geometry.abi_version = CYRINX_CONTROL_GEOMETRY_ABI_VERSION
        return geometry
    }

    /// SplitMix64.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func bytes(_ count: Int) -> [UInt8] {
            (0..<count).map { _ in UInt8(truncatingIfNeeded: next()) }
        }
        /// Uniform in (0, 1].
        mutating func unit() -> Double { (Double(next() >> 11) + 1) / 9_007_199_254_740_992.0 }
        /// Standard normal (Box-Muller).
        mutating func gaussian() -> Double {
            let u = unit()
            let v = unit()
            return (-2 * log(u)).squareRoot() * cos(2 * Double.pi * v)
        }
    }
}
