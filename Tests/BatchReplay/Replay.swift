import Foundation
import ReplayProfiles

@testable import Cyrinx

enum ReplayError: Error { case input }

func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
}

/// The record layout is Tests/BatchReplay/Packet.h.
func header(status: Int32, metrics: BatchPHY.Metrics?) -> Data {
    guard let metrics else { return bytes(status) + Data(count: 120) }
    var output = bytes(status) + Data(metrics.profileIdentitySHA256)
    let decisions = [metrics.profileID, metrics.selectedReceiver, metrics.selectionReason]
    let blocks = [metrics.blocksTotal, metrics.blocksOK, metrics.blockValidityRequired]
    let evidence = [metrics.clippingEvidence, metrics.nonfiniteEvidence]
    for field in decisions + blocks + evidence { output += bytes(field) }
    let capacities = [metrics.payloadBytesRequired, metrics.logicalFrameSamples]
    for field in capacities + [metrics.logicalSamplesDecoded, metrics.payloadBytesProduced] {
        output += bytes(field)
    }
    for field in [metrics.evmRMS, metrics.primaryHoldoutPilotRMS, metrics.mrcHoldoutPilotRMS] {
        output += bytes(field.bitPattern)
    }
    return output
}

/// The profile a probe argument names: "registered:<id>" for one in the library's registry, or
/// the key of one of the runner's own test geometries (Tests/BatchReplay/Profiles.h).
///
/// A fault is applied to the C profile before the Swift value is made from it, so Swift meets
/// the damaged profile where it meets every profile: when it validates one.
func profile(named argument: String, fault: Int32) throws -> BatchPHY.Profile {
    let prefix = "registered:"
    if argument.hasPrefix(prefix) {
        guard let id = UInt32(argument.dropFirst(prefix.count)) else { throw ReplayError.input }
        if fault == Int32(REPLAY_FAULT_NONE) { return try BatchPHY.Profile(id: id) }
        var raw = cyrinx_profile_v2_t()
        raw.struct_size = CYRINX_PROFILE_V2_SIZE
        raw.abi_version = CYRINX_PROFILE_V2_ABI_VERSION
        try BatchPHY.check(cyrinx_profile_v2_get_by_id_all(id, &raw))
        withUnsafeMutableBytes(of: &raw.identity_sha256) { identity in
            replay_damage_profile(
                fault, &raw.struct_size, &raw.abi_version,
                identity.baseAddress!.assumingMemoryBound(to: UInt8.self), CYRINX_PROFILE_V2_SIZE)
        }
        return try BatchPHY.Profile(validating: raw)
    }
    var raw = cyrinx_profile_t()
    guard let key = Int32(argument), replay_profile(key, &raw) else { throw ReplayError.input }
    withUnsafeMutableBytes(of: &raw.identity_sha256) { identity in
        replay_damage_profile(
            fault, &raw.struct_size, &raw.abi_version,
            identity.baseAddress!.assumingMemoryBound(to: UInt8.self), CYRINX_PROFILE_V1_SIZE)
    }
    return try BatchPHY.Profile(validating: raw)
}

/// `layout` is "1" (mono), "2" (interleaved) or "planar" (the first half, then the second).
func channels(_ samples: [Float], layout: String) throws -> (BatchPHY.Channel, BatchPHY.Channel?) {
    switch layout {
    case "1":
        return (BatchPHY.Channel(samples), nil)
    case "2":
        // An interleaved capture may end inside a frame: the C decoder aligns the channels.
        return (BatchPHY.Channel(samples, stride: 2), BatchPHY.Channel(samples, firstSample: 1, stride: 2))
    case "planar" where samples.count.isMultiple(of: 2):
        let half = samples.count / 2
        return (BatchPHY.Channel(Array(samples[..<half])), BatchPHY.Channel(Array(samples[half...])))
    default:
        throw ReplayError.input
    }
}

func replay(_ argument: String, samples: [Float], layout: String, fault: Int32) throws -> Data {
    let (primary, secondary) = try channels(samples, layout: layout)
    // BatchPHY sizes its own output buffers, so a short-capacity fault cannot be expressed here.
    guard fault != Int32(REPLAY_FAULT_SHORT_CAPACITY) else { throw ReplayError.input }
    do {
        let profile = try profile(named: argument, fault: fault)
        let decoded = try BatchPHY.decode(primary: primary, secondary: secondary, profile: profile)
        return header(status: CYRINX_STATUS_OK, metrics: decoded.metrics) + decoded.blockValidity
            + decoded.payload
    } catch let failure as BatchPHY.Failure {
        // A typed failure is the Swift form of a C status; the record carries that status back.
        switch failure {
        case .invalidArgument: return header(status: CYRINX_STATUS_ERR_INVALID_ARGUMENT, metrics: nil)
        case .profileNotFound: return header(status: CYRINX_STATUS_ERR_NOT_FOUND, metrics: nil)
        case .bufferTooSmall: return header(status: CYRINX_STATUS_ERR_BUFFER_TOO_SMALL, metrics: nil)
        case .decodeFailed(let metrics): return header(status: CYRINX_STATUS_ERR_DECODE, metrics: metrics)
        case .status(let status): return header(status: status, metrics: nil)
        }
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 4 || arguments.count == 5 else { throw ReplayError.input }
var fault: Int32 = 0
guard replay_fault(arguments.count == 5 ? arguments[4] : "none", &fault) else { throw ReplayError.input }
let data = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
guard data.count.isMultiple(of: 4) else { throw ReplayError.input }
let samples = data.withUnsafeBytes { bytes in
    stride(from: 0, to: bytes.count, by: 4).map {
        Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
    }
}
FileHandle.standardOutput.write(
    try replay(arguments[1], samples: samples, layout: arguments[3], fault: fault))
