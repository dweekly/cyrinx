import Foundation

/// Decoded acoustic frame metadata for offline interoperability testing.
public struct AcousticPHYDecodeResult: Sendable {
    public let frame: Data
    /// Signal-to-noise ratio of the frame's preamble, in dB.
    public let snrDB: Float
    /// Error vector magnitude of the preamble, in percent. Lower is cleaner.
    public let evmPct: Float
    /// A guess at the packet error rate, 0 to 1, from how well the preamble matched. No packets
    /// are counted.
    public let per2s: Float
    /// Always false: this decoder does not set it.
    public let crcFail: Bool

    init(decoded: AcousticDecodedFrame) {
        frame = Data(decoded.frame)
        snrDB = decoded.report.snr_db
        evmPct = decoded.report.evm_pct
        per2s = decoded.report.per_2s
        crcFail = decoded.report.crc_fail != 0
    }
}

/// Debug helpers for deterministic acoustic waveform fixture generation and decode checks.
public enum AcousticPHYDebug {
    /// Encodes a single core frame into an acoustic waveform.
    public static func encodeFrame(
        config: Config,
        frame: Data,
        dcssSymbolSamples: Int? = nil,
        preambleSyncThreshold: Float? = nil
    ) throws -> [Float] {
        let phy = AcousticPHYLink(
            config: config,
            dcssSymbolSamplesOverride: dcssSymbolSamples,
            preambleSyncThresholdOverride: preambleSyncThreshold
        )
        return try phy.encode(frame: [UInt8](frame))
    }

    /// Decodes all complete frames available in the provided waveform sample buffer.
    public static func decodeWaveform(
        config: Config,
        samples: [Float],
        dcssSymbolSamples: Int? = nil,
        preambleSyncThreshold: Float? = nil
    ) -> [AcousticPHYDecodeResult] {
        let phy = AcousticPHYLink(
            config: config,
            dcssSymbolSamplesOverride: dcssSymbolSamples,
            preambleSyncThresholdOverride: preambleSyncThreshold
        )
        return phy.ingest(samples: samples).map(AcousticPHYDecodeResult.init(decoded:))
    }
}
