import Foundation

private let basicToneSyncByte: UInt8 = 0x7E
private let basicToneGuardByte: UInt8 = 0xA5

/// Uses two tones, the edges of the configured band, for one bit each, with no repetition. Older test
/// tools use it; the live link does not.
///
/// A frame is six leader symbols, a silent one, 24 alternating bits and the byte 0x7E, then a marker
/// byte, the length, the payload and a check byte, which is only the exclusive-or of the length and the
/// payload. The encoder takes up to 255 bytes, but **the decoder ignores a frame of more than 64**.
///
/// `ingest` keeps a limited amount of sound while it waits, enough for a frame of about 7 payload
/// bytes. A longer message can be lost when it arrives in small pieces, but not when it is in one call.
struct BasicToneCodec {
    private let sampleRateHz: Int
    private let lowHz: Int
    private let highHz: Int
    private let symbolSamples: Int
    private let txGainCap: Float
    private let lowRef: (sin: [Float], cos: [Float])
    private let highRef: (sin: [Float], cos: [Float])
    private let leaderSymbols = 6
    private let gapSymbols = 1
    private let minLeaderRms: Float = 0.0025
    private let maxCandidatePayloadBytes = 64
    private let symbolSearchRadius: Int
    private let symbolSearchStep: Int
    private let preambleBits: [UInt8]
    private let minPreambleScore: Int
    private var rxBuffer: [Float] = []
    /// What each window of `rxBuffer` was found to hold, by its first sample. The search comes back to
    /// the same windows many times.
    private var classified: [(bit: UInt8, strength: Float)?] = []

    init(config: Config, symbolSamples: Int) {
        sampleRateHz = Int(min(max(config.sampleRateHz, 8_000), 192_000))
        lowHz = Int(min(config.bandStartHz, config.bandEndHz))
        highHz = Int(max(config.bandStartHz, config.bandEndHz))
        self.symbolSamples = min(max(symbolSamples, 240), 4096)
        txGainCap = min(max(config.txGainCap, 0.01), 0.80)
        lowRef = BasicToneCodec.makeReference(
            freqHz: lowHz,
            sampleRateHz: sampleRateHz,
            symbolSamples: self.symbolSamples,
            txGainCap: txGainCap
        )
        highRef = BasicToneCodec.makeReference(
            freqHz: highHz,
            sampleRateHz: sampleRateHz,
            symbolSamples: self.symbolSamples,
            txGainCap: txGainCap
        )
        symbolSearchRadius = max(8, self.symbolSamples / 8)
        symbolSearchStep = max(1, self.symbolSamples / 48)
        let preamble = (0..<24).map { UInt8(($0 % 2) == 0 ? 1 : 0) }
        preambleBits = preamble + BasicToneCodec.byteToBits(basicToneSyncByte)
        minPreambleScore = preambleBits.count - 4
    }

    mutating func encode(payload: Data) -> [Float] {
        let trimmed = Data(payload.prefix(255))
        var frame = Data([basicToneGuardByte, UInt8(trimmed.count)])
        frame.append(trimmed)
        frame.append(UInt8(Self.crc8(frame.dropFirst())))

        var bits = preambleBits
        for byte in frame {
            bits.append(contentsOf: Self.byteToBits(byte))
        }

        let totalSymbols = leaderSymbols + gapSymbols + bits.count
        var output = [Float](repeating: 0, count: totalSymbols * symbolSamples)
        var cursor = 0
        for _ in 0..<leaderSymbols {
            writeWaveform(lowRef.sin, into: &output, offset: cursor)
            cursor += symbolSamples
        }
        cursor += gapSymbols * symbolSamples
        for bit in bits {
            let ref = bit == 0 ? lowRef.sin : highRef.sin
            writeWaveform(ref, into: &output, offset: cursor)
            cursor += symbolSamples
        }
        return output
    }

    mutating func ingest(samples: UnsafeBufferPointer<Float>) -> [Data] {
        if samples.isEmpty {
            return []
        }
        rxBuffer.append(contentsOf: samples)
        classified.append(contentsOf: repeatElement(nil, count: samples.count))
        return decodeAvailable()
    }

    mutating func decodeWaveform(_ samples: [Float]) -> [Data] {
        samples.withUnsafeBufferPointer { ingest(samples: $0) }
    }

    private mutating func decodeAvailable() -> [Data] {
        var decoded: [Data] = []
        let minBits = preambleBits.count + 24
        let minSamples = (leaderSymbols + gapSymbols + minBits) * symbolSamples

        while rxBuffer.count >= minSamples {
            guard let leaderStart = findLeaderStart() else {
                break
            }
            let nominalStart = leaderStart + ((leaderSymbols + gapSymbols) * symbolSamples)
            guard let refinedStart = refinePayloadStart(near: nominalStart) else {
                dropFront(leaderStart + symbolSamples)
                continue
            }
            let guardStartBit = preambleBits.count
            let lengthStartBit = guardStartBit + 8
            let searchFrom = max(0, refinedStart - (symbolSamples / 2))
            let searchTo = min(
                rxBuffer.count - (preambleBits.count * symbolSamples), refinedStart + (symbolSamples / 2))
            var acceptedFrame: (payload: Data, frameEnd: Int)?
            var frameIsIncomplete = false
            for candidateStart in searchFrom...searchTo {
                let preambleScore = scorePreamble(at: candidateStart)
                if preambleScore < minPreambleScore - 1 {
                    continue
                }
                if rxBuffer.count < candidateStart + ((lengthStartBit + 8) * symbolSamples) {
                    frameIsIncomplete = true
                    continue
                }
                guard decodeByte(at: candidateStart, startBit: guardStartBit) == basicToneGuardByte,
                    let length = decodeByte(at: candidateStart, startBit: lengthStartBit)
                else {
                    continue
                }
                if Int(length) > maxCandidatePayloadBytes {
                    continue
                }
                let totalFrameBytes = Int(length) + 3
                let totalBits = preambleBits.count + (totalFrameBytes * 8)
                let frameEnd = candidateStart + (totalBits * symbolSamples)
                if rxBuffer.count < frameEnd {
                    frameIsIncomplete = true
                    continue
                }

                var frame = [UInt8](repeating: 0, count: totalFrameBytes)
                var valid = true
                for index in 0..<totalFrameBytes {
                    guard let byte = decodeByte(at: candidateStart, startBit: guardStartBit + (index * 8))
                    else {
                        valid = false
                        break
                    }
                    frame[index] = byte
                }
                if !valid {
                    continue
                }

                let expected = Self.crc8(frame.dropFirst().dropLast())
                let actual = Int(frame.last ?? 0)
                if expected != actual {
                    continue
                }
                acceptedFrame = (Data(frame[2..<frame.count - 1]), frameEnd)
                break
            }
            guard let acceptedFrame else {
                if frameIsIncomplete {
                    // The rest of the frame has not arrived: keep its start and wait for more sound.
                    dropFront(leaderStart)
                    break
                }
                dropFront(leaderStart + symbolSamples)
                continue
            }

            decoded.append(acceptedFrame.payload)
            dropFront(acceptedFrame.frameEnd)
        }

        let keep = max(symbolSamples * 16, minSamples * 2)
        if rxBuffer.count > keep {
            dropFront(rxBuffer.count - keep)
        }
        return decoded
    }
}

// The search for a message, and the arithmetic of a frame.
extension BasicToneCodec {
    private mutating func findLeaderStart() -> Int? {
        let maxStart = rxBuffer.count - ((leaderSymbols + gapSymbols + preambleBits.count) * symbolSamples)
        if maxStart <= 0 {
            return nil
        }

        var bestStart = -1
        var bestScore = Int.min
        let coarseStep = max(8, symbolSamples / 6)
        var coarse = 0
        while coarse <= maxStart {
            let score = scoreLeader(at: coarse)
            if score > bestScore {
                bestScore = score
                bestStart = coarse
            }
            coarse += coarseStep
        }

        if bestStart < 0 {
            return nil
        }

        let refineFrom = max(0, bestStart - coarseStep)
        let refineTo = min(maxStart, bestStart + coarseStep)
        for candidate in refineFrom...refineTo {
            let score = scoreLeader(at: candidate)
            if score > bestScore {
                bestScore = score
                bestStart = candidate
            }
        }
        return bestScore >= leaderSymbols ? bestStart : nil
    }

    private mutating func scoreLeader(at start: Int) -> Int {
        var score = 0
        for symbolIndex in 0..<leaderSymbols {
            let windowStart = start + (symbolIndex * symbolSamples)
            if windowRms(start: windowStart) < minLeaderRms {
                return Int.min
            }
            guard let bit = decodeBit(at: start, bitIndex: symbolIndex) else {
                return Int.min
            }
            if bit == 0 {
                score += 1
            }
        }
        return score
    }

    private mutating func scorePreamble(at start: Int) -> Int {
        var score = 0
        for (index, expectedBit) in preambleBits.enumerated() {
            guard let bit = decodeBit(at: start, bitIndex: index) else {
                return Int.min
            }
            if bit == expectedBit {
                score += 1
            }
        }
        return score
    }

    private mutating func refinePayloadStart(near nominalStart: Int) -> Int? {
        let maxStart = rxBuffer.count - (preambleBits.count * symbolSamples)
        if maxStart <= 0 {
            return nil
        }
        let searchRadius = symbolSamples
        let from = max(0, nominalStart - searchRadius)
        let to = min(maxStart, nominalStart + searchRadius)
        if from > to {
            return nil
        }

        var bestStart = -1
        var bestScore = Int.min
        for candidate in from...to {
            let score = scorePreamble(at: candidate)
            if score > bestScore {
                bestScore = score
                bestStart = candidate
            }
        }
        return bestScore >= minPreambleScore ? bestStart : nil
    }

    private mutating func decodeByte(at start: Int, startBit: Int) -> UInt8? {
        var value: UInt8 = 0
        for bitOffset in 0..<8 {
            guard let bit = decodeBit(at: start, bitIndex: startBit + bitOffset) else {
                return nil
            }
            value = (value << 1) | bit
        }
        return value
    }

    private mutating func decodeBit(at start: Int, bitIndex: Int) -> UInt8? {
        let nominalStart = start + (bitIndex * symbolSamples)
        guard nominalStart >= 0 else {
            return nil
        }

        let searchFrom = max(0, nominalStart - symbolSearchRadius)
        let searchTo = min(rxBuffer.count - symbolSamples, nominalStart + symbolSearchRadius)
        if searchFrom > searchTo {
            return nil
        }

        var bestBit: UInt8?
        var bestScore: Float = -.greatestFiniteMagnitude
        var candidateStart = searchFrom
        while candidateStart <= searchTo {
            let result = classifyBit(windowStart: candidateStart)
            if result.strength > bestScore {
                bestScore = result.strength
                bestBit = result.bit
            }
            candidateStart += symbolSearchStep
        }
        return bestBit
    }

    private mutating func classifyBit(windowStart: Int) -> (bit: UInt8, strength: Float) {
        if let known = classified[windowStart] {
            return known
        }
        var lowI: Float = 0
        var lowQ: Float = 0
        var highI: Float = 0
        var highQ: Float = 0
        for idx in 0..<symbolSamples {
            let sample = rxBuffer[windowStart + idx]
            lowI += sample * lowRef.sin[idx]
            lowQ += sample * lowRef.cos[idx]
            highI += sample * highRef.sin[idx]
            highQ += sample * highRef.cos[idx]
        }
        let lowMag = sqrt((lowI * lowI) + (lowQ * lowQ))
        let highMag = sqrt((highI * highI) + (highQ * highQ))
        let result: (bit: UInt8, strength: Float) = (highMag > lowMag ? 1 : 0, abs(highMag - lowMag))
        classified[windowStart] = result
        return result
    }

    private mutating func dropFront(_ count: Int) {
        if count <= 0 || rxBuffer.isEmpty {
            return
        }
        let clamped = min(count, rxBuffer.count)
        rxBuffer.removeFirst(clamped)
        classified.removeFirst(clamped)
    }

    private func windowRms(start: Int) -> Float {
        let end = start + symbolSamples
        if start < 0 || end > rxBuffer.count {
            return 0
        }
        var energy: Float = 0
        for index in start..<end {
            let sample = rxBuffer[index]
            energy += sample * sample
        }
        return sqrt(energy / Float(symbolSamples))
    }

    private static func makeReference(
        freqHz: Int,
        sampleRateHz: Int,
        symbolSamples: Int,
        txGainCap: Float
    ) -> (sin: [Float], cos: [Float]) {
        let gain = txGainCap
        let values = (0..<symbolSamples).map { index -> (Float, Float) in
            let phase = (2.0 * Float.pi * Float(freqHz) * Float(index)) / Float(sampleRateHz)
            return (gain * Foundation.sin(phase), gain * Foundation.cos(phase))
        }
        return (values.map(\.0), values.map(\.1))
    }

    private static func byteToBits(_ value: UInt8) -> [UInt8] {
        (0..<8).map { bitIndex in (value >> UInt8(7 - bitIndex)) & 0x1 }
    }

    private static func crc8<S: Sequence>(_ bytes: S) -> Int where S.Element == UInt8 {
        var crc = 0
        for byte in bytes {
            crc ^= Int(byte)
        }
        return crc & 0xFF
    }
}

/// Turns bytes into the waveform of one of the 2.x tone codecs and back, with no audio hardware, for
/// tests and test recordings. The live link does not use these codecs.
public enum RawAcousticDebug {
    /// The waveform of `payload`. `symbolSamples` is the length of one symbol or timing unit, in
    /// samples, which each codec holds to a range of its own. It must match the decoder's. A payload
    /// longer than the codec carries is cut without an error: the limit is 32 bytes for `.morse`, 5
    /// for `.reverseBurst`, which `.auto` can choose, and 255 for the others. The `.basic` decoder
    /// ignores a message of more than 64 bytes.
    public static func encodeWaveform(
        config: Config,
        payload: Data,
        symbolSamples: Int,
        rawCodec: RawAcousticCodec = .auto
    ) -> [Float] {
        switch RawAcousticCodec.resolved(rawCodec, config: config) {
        case .ook:
            var codec = OOKToneCodec(config: config, symbolSamples: symbolSamples)
            return codec.encode(payload: payload)
        case .morse:
            var codec = MorseToneCodec(config: config, symbolSamples: symbolSamples)
            return codec.encode(payload: payload)
        case .reverseBurst:
            var codec = ReverseBurstCodec(config: config, symbolSamples: symbolSamples)
            return codec.encode(payload: payload)
        case .dtmf:
            var codec = DTMFCodec(config: config, symbolSamples: symbolSamples)
            return codec.encode(payload: payload)
        case .nibble:
            var codec = NibbleToneCodec(config: config, symbolSamples: symbolSamples)
            return codec.encode(payload: payload)
        case .basic, .auto:
            var codec = BasicToneCodec(config: config, symbolSamples: symbolSamples)
            return codec.encode(payload: payload)
        }
    }

    /// The payloads found in `samples`, in order. Use the same `config`, `symbolSamples` and
    /// `rawCodec` as the encoder.
    public static func decodeWaveform(
        config: Config,
        samples: [Float],
        symbolSamples: Int,
        rawCodec: RawAcousticCodec = .auto
    ) -> [Data] {
        switch RawAcousticCodec.resolved(rawCodec, config: config) {
        case .ook:
            var codec = OOKToneCodec(config: config, symbolSamples: symbolSamples)
            return codec.decodeWaveform(samples)
        case .morse:
            var codec = MorseToneCodec(config: config, symbolSamples: symbolSamples)
            return codec.decodeWaveform(samples)
        case .reverseBurst:
            var codec = ReverseBurstCodec(config: config, symbolSamples: symbolSamples)
            return codec.decodeWaveform(samples)
        case .dtmf:
            var codec = DTMFCodec(config: config, symbolSamples: symbolSamples)
            return codec.decodeWaveform(samples)
        case .nibble:
            var codec = NibbleToneCodec(config: config, symbolSamples: symbolSamples)
            return codec.decodeWaveform(samples)
        case .basic, .auto:
            var codec = BasicToneCodec(config: config, symbolSamples: symbolSamples)
            return codec.decodeWaveform(samples)
        }
    }
}
