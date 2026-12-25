import Foundation
import Testing

@testable import Cyrinx

/// The tone codecs of the 2.x sessions, each reading back its own waveform with silence around it.
/// The decoders search sample by sample, which a sanitizer slows down a lot, so under one the tests that
/// repeat the search for many recordings run few of them (`testCases`): both keypad recordings are
/// needed to send all 16 tones.
@Suite("Tone codecs read back their own waveforms")
struct ToneCodecRoundTripTests {
    private static var config: Config {
        Config(role: .master, bandStartHz: 1_200, bandEndHz: 2_400, txGainCap: 0.2)
    }

    private static func payload(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 * 37 + 11) })
    }

    private static func recording(_ waveform: [Float], lead: Int = 700, tail: Int = 2_000) -> [Float] {
        [Float](repeating: 0, count: lead) + waveform + [Float](repeating: 0, count: tail)
    }

    @Test(
        "A whole recording",
        arguments: [RawAcousticCodec.basic, .nibble, .dtmf, .ook, .morse, .reverseBurst],
        testCases([0, 1, 5]) { $0 != 1 })
    func wholeRecording(codec: RawAcousticCodec, count: Int) {
        let waveform = RawAcousticDebug.encodeWaveform(
            config: Self.config, payload: Self.payload(count), symbolSamples: 240, rawCodec: codec)
        // The start of the message must not have to fall on a convenient sample.
        for lead in testCases(Array(stride(from: 300, through: 1_300, by: 250)), reduced: { $0 == 550 }) {
            let decoded = RawAcousticDebug.decodeWaveform(
                config: Self.config, samples: Self.recording(waveform, lead: lead), symbolSamples: 240,
                rawCodec: codec)
            #expect(decoded == [Self.payload(count)], "after \(lead) silent samples")
        }
    }

    /// The keypad-tone decoder used to miss 14 of these 40 recordings and get one wrong. They end where the
    /// message ends, so nothing may depend on silence after it.
    @Test("The keypad-tone codec finds a message wherever it starts")
    func keypadTonesAtAnyStart() {
        for step in testCases(Array(0..<40), reduced: { $0 == 1 || $0 == 31 }) {
            let payload = Data((0..<5).map { UInt8(truncatingIfNeeded: ($0 + step) * 37 + 11) })
            let waveform = RawAcousticDebug.encodeWaveform(
                config: Self.config, payload: payload, symbolSamples: 960, rawCodec: .dtmf)
            let decoded = RawAcousticDebug.decodeWaveform(
                config: Self.config, samples: Self.recording(waveform, lead: 300 + step * 97, tail: 0),
                symbolSamples: 960, rawCodec: .dtmf)
            #expect(decoded == [payload], "recording \(step)")
        }
    }

    /// The two codecs start alike, so only the marker byte tells them apart.
    @Test("The basic codec ignores a reverse-burst message, then reads its own")
    func basicIgnoresReverseBurst() {
        func waveform(_ codec: RawAcousticCodec) -> [Float] {
            RawAcousticDebug.encodeWaveform(
                config: Self.config, payload: Self.payload(5), symbolSamples: 240, rawCodec: codec)
        }
        let samples = Self.recording(waveform(.reverseBurst)) + waveform(.basic)
        let decoded = RawAcousticDebug.decodeWaveform(
            config: Self.config, samples: samples, symbolSamples: 240, rawCodec: .basic)
        #expect(decoded == [Self.payload(5)])
    }

    /// The decoder used to drop a frame whose end had not arrived yet. With the longer silence it starts to
    /// look before the length of the message is there.
    @Test("The basic codec waits for the rest of a frame", arguments: [700, 9_000])
    func basicInPieces(lead: Int) {
        var codec = BasicToneCodec(config: Self.config, symbolSamples: 240)
        let samples = Self.recording(codec.encode(payload: Self.payload(5)), lead: lead)
        var decoded: [Data] = []
        for start in stride(from: 0, to: samples.count, by: 2_048) {
            let piece = samples[start..<min(start + 2_048, samples.count)]
            decoded += piece.withUnsafeBufferPointer { codec.ingest(samples: $0) }
        }
        #expect(decoded == [Self.payload(5)])
    }
}
