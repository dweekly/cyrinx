import Foundation
import Testing

@testable import Cyrinx

/// The tone codecs of the 2.x sessions, each reading back its own waveform with silence around it.
@Suite("Tone codecs read back their own waveforms")
struct ToneCodecRoundTripTests {
    private static let config = Config(role: .master, bandStartHz: 1_200, bandEndHz: 2_400, txGainCap: 0.2)

    private static func payload(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 * 37 + 11) })
    }

    private static func recording(_ waveform: [Float], lead: Int = 700) -> [Float] {
        [Float](repeating: 0, count: lead) + waveform + [Float](repeating: 0, count: 2_000)
    }

    @Test(
        "A whole recording",
        arguments: [RawAcousticCodec.basic, .nibble, .dtmf, .ook, .morse, .reverseBurst], [0, 1, 5])
    func wholeRecording(codec: RawAcousticCodec, count: Int) {
        let waveform = RawAcousticDebug.encodeWaveform(
            config: Self.config, payload: Self.payload(count), symbolSamples: 240, rawCodec: codec)
        // The start of the message must not have to fall on a convenient sample.
        for lead in stride(from: 300, through: 1_300, by: 250) {
            let decoded = RawAcousticDebug.decodeWaveform(
                config: Self.config, samples: Self.recording(waveform, lead: lead), symbolSamples: 240,
                rawCodec: codec)
            #expect(decoded == [Self.payload(count)], "after \(lead) silent samples")
        }
    }

    /// The decoder used to drop a frame whose end had not arrived yet.
    @Test("The basic codec waits for the rest of a frame")
    func basicInPieces() {
        var codec = BasicToneCodec(config: Self.config, symbolSamples: 240)
        let samples = Self.recording(codec.encode(payload: Self.payload(5)))
        var decoded: [Data] = []
        for start in stride(from: 0, to: samples.count, by: 2_048) {
            let piece = samples[start..<min(start + 2_048, samples.count)]
            decoded += piece.withUnsafeBufferPointer { codec.ingest(samples: $0) }
        }
        #expect(decoded == [Self.payload(5)])
    }
}
