import CCyrinx
import Foundation

/// A speed setting, from fastest to most robust: how many bits each tone carries and how much
/// error correction is added ("MCS" is modulation and coding scheme).
///
/// `recommendMCS` picks one from measurements the caller supplies. Nothing in the library calls it on
/// its own: the live link uses the profile it is given.
public enum MCSTier: Sendable, Equatable {
    case fast  // 16-QAM r3/4
    case medium  // 16-QAM r1/2
    case qpsk  // QPSK r1/2
    case bpsk  // BPSK r1/2 (coherent OFDM floor)
    case nonCoherent  // MT-FSK (SNR or delay spread outside every tier above)

    fileprivate init(_ c: cyrinx_mcs_tier) {
        switch c {
        case CYRINX_TIER_FAST: self = .fast
        case CYRINX_TIER_MEDIUM: self = .medium
        case CYRINX_TIER_QPSK: self = .qpsk
        case CYRINX_TIER_BPSK: self = .bpsk
        default: self = .nonCoherent
        }
    }
}

/// The setting `recommendMCS` suggests.
public struct MCSRecommendation: Sendable {
    public let tier: MCSTier
    /// "16-QAM", "QPSK", "BPSK" or "MT-FSK".
    public let modulation: String
    /// Error-correction rate, or "n/a".
    public let rate: String
    /// Bits each tone carries per symbol; 0 for the non-coherent tier.
    public let bitsPerBin: Int
    public let isNonCoherent: Bool
    /// Guard between symbols, in samples.
    public let cyclicPrefix: Int
    public let fftSize: Int
    /// The guard in milliseconds, before it was cut to a whole number of samples.
    public let cyclicPrefixMs: Double
    /// Advisory only: a better physical spot would help.
    public let adviseReposition: Bool
}

/// Recommend an MCS tier + CP + FFT size from the measured median per-bin SNR and
/// the −15 dB Schroeder delay spread. The limits of each tier are listed at
/// `cyrinx_sounder_recommend` in `cyrinx_sounder.h`.
///
/// It always returns a tier, but `BulkPHY` cannot send the non-coherent one: the library has that
/// tone signal only as the live link's short control messages.
public func recommendMCS(
    medianSNRdB: Double, delaySpreadMs15: Double, sampleRate: Int = 48000
) -> MCSRecommendation {
    let r = cyrinx_sounder_recommend(medianSNRdB, delaySpreadMs15, Int32(sampleRate))
    return MCSRecommendation(
        tier: MCSTier(r.tier),
        modulation: String(cString: r.mcs),
        rate: String(cString: r.rate),
        bitsPerBin: Int(r.bits_per_bin),
        isNonCoherent: r.noncoherent != 0,
        cyclicPrefix: Int(r.cp),
        fftSize: Int(r.nfft),
        cyclicPrefixMs: r.cp_ms,
        adviseReposition: r.advise_reposition != 0)
}

/// Per-subcarrier bit loading, in bits per symbol, from per-bin SNR (dB): 0 (<5), 2 (≥5), 4 (≥15),
/// 6 (≥23). Thresholds calibrated to the rate-1/2 FEC reach.
public func bitLoading(perBinSNRdB snr: [Double]) -> [Int] {
    var out = [UInt8](repeating: 0, count: snr.count)
    snr.withUnsafeBufferPointer { p in
        cyrinx_sounder_bit_loading(p.baseAddress, Int32(snr.count), &out)
    }
    return out.map(Int.init)
}
