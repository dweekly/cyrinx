import CCyrinx
import Foundation
import Testing

/// The control bearer's transmitter and geometry table (C3-12): golden frames from the Python
/// reference for every class and geometry, the declared geometry values, and argument checks.
@Suite struct CyrinxControlEncodeTests {
    @Test func geometryStructureHasItsNamedSize() {
        #expect(MemoryLayout<cyrinx_control_geometry_t>.size == Int(CYRINX_CONTROL_GEOMETRY_V1_SIZE))
        #expect(MemoryLayout<cyrinx_control_geometry_t>.offset(of: \.low_hz) == 56)
        #expect(MemoryLayout<cyrinx_control_geometry_t>.offset(of: \.max_erasures) == 96)
    }

    @Test func geometriesDeclareTheirParameters() throws {
        let symbols: [UInt32] = [5_760, 11_520, 17_280]
        let skips: [UInt32] = [2_160, 7_920, 13_680]
        #expect(CYRINX_CONTROL_GEOMETRY_S240_K165 == 2 && CYRINX_CONTROL_GEOMETRY_S360_K285 == 3)
        #expect(Control.geometries == [1, 2, 3, 4])
        for (index, id) in Control.toneGeometries.enumerated() {
            let symbol = symbols[index]
            let skip = skips[index]
            var geometry = Control.emptyGeometry()
            #expect(cyrinx_control_geometry_get(id, &geometry) == CYRINX_STATUS_OK)
            #expect(geometry.id == id && geometry.symbol_samples == symbol && geometry.skip_samples == skip)
            #expect(geometry.wire_version == CYRINX_CONTROL_WIRE_VERSION)
            #expect(geometry.sample_rate == CYRINX_CONTROL_SAMPLE_RATE)
            #expect(geometry.chirp_samples == 5_760 && geometry.chirp_ramp_samples == 384)
            #expect(geometry.gap_samples == 2_400 && geometry.symbol_ramp_samples == 288)
            #expect(geometry.tone_count == 128 && geometry.blocks_per_symbol == 8)
            #expect(geometry.low_hz == 2_000 && geometry.high_hz == 15_000 && geometry.amplitude == 0.6)
            #expect(geometry.erasure_ratio == 1.3 && geometry.max_erasures == 4)
            #expect(geometry.detection_threshold > 0 && geometry.detection_threshold < 1)
        }
        var geometry = Control.emptyGeometry()
        #expect(cyrinx_control_geometry_get(0, &geometry) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_control_geometry_get(5, &geometry) == CYRINX_STATUS_ERR_NOT_FOUND)
        geometry.abi_version = 2
        #expect(cyrinx_control_geometry_get(1, &geometry) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(geometry.id == 0)
        #expect(cyrinx_control_geometry_get(1, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// The compact geometry: 683 carriers from 2 to 10 kHz and its own wire version.
    @Test func compactGeometryDeclaresItsParameters() {
        var geometry = Control.emptyGeometry()
        #expect(cyrinx_control_geometry_get(CYRINX_CONTROL_GEOMETRY_COMPACT, &geometry) == CYRINX_STATUS_OK)
        #expect(geometry.id == CYRINX_CONTROL_GEOMETRY_COMPACT)
        #expect(geometry.wire_version == CYRINX_CONTROL_WIRE_VERSION_COMPACT)
        #expect(geometry.symbol_samples == 8_192 && geometry.skip_samples == 4_096)
        #expect(geometry.chirp_samples == 4_096 && geometry.gap_samples == 2_048)
        #expect(geometry.tone_count == 683 && geometry.blocks_per_symbol == 0)
        #expect(geometry.low_hz == 2_000 && geometry.high_hz == 10_000 && geometry.amplitude == 0.5)
        #expect(geometry.max_erasures == 0 && geometry.erasure_ratio == 0)
        #expect(geometry.detection_threshold > 0 && geometry.detection_threshold < 1)
    }

    /// Chirp 5760 + gap 2400 + symbols; 6, 8 and 25 symbols for the three classes. The compact
    /// frame is 4096 + 2048 + symbols of 8192: two for training and one or two of data.
    @Test func frameLengthsFollowTheLayout() {
        #expect(Control.classes == [CYRINX_CONTROL_CLASS_ACK, CYRINX_CONTROL_CLASS_BEACON, 3])
        let symbols = [6, 8, 25]
        let symbolSamples = [5_760, 11_520, 17_280]
        let compact = CYRINX_CONTROL_GEOMETRY_COMPACT
        #expect(Control.classes.map { Control.frameSamples(compact, $0) } == [30_720, 30_720, 38_912])
        for geometry in Control.toneGeometries {
            for messageClass in Control.classes {
                let expected =
                    5_760 + 2_400 + symbols[Int(messageClass) - 1] * symbolSamples[Int(geometry) - 1]
                #expect(Control.frameSamples(geometry, messageClass) == expected)
            }
        }
        var samples: UInt64 = 7
        #expect(cyrinx_control_frame_samples(1, 0, &samples) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_frame_samples(1, 4, &samples) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_frame_samples(9, 1, &samples) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_control_frame_samples(1, 1, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(samples == 7)
    }

    /// Every class at every geometry agrees with the Python reference within the declared
    /// tolerance: mfsk.modulate, and compact_ofdm.encode for the compact geometry (which has no
    /// 8-byte slot, so its ACK is checked only by the receiver's tests).
    @Test func framesMatchThePythonReference() throws {
        let manifest = try Control.pcmManifest()
        #expect(manifest.format == "cyrinx-control-pcm-v1")
        #expect(manifest.floatAbsTol == 1e-6)
        var covered = Set<String>()
        var compared = 0
        var exact = 0
        for fixture in manifest.cases {
            let reference = try Control.float32(fixture.file)
            #expect(reference.count == fixture.storedSamples)
            #expect(Control.frameSamples(fixture.geometry, fixture.class) == fixture.frameSamples)
            let pcm = try #require(Control.encode(fixture.geometry, fixture.class, fixture.payload))
            #expect(pcm.count == fixture.frameSamples)
            let tones = fixture.geometry != CYRINX_CONTROL_GEOMETRY_COMPACT
            var worst: Float = 0
            for (index, value) in reference.enumerated() {
                let sample = pcm[index * fixture.stride]
                worst = max(worst, abs(sample - value))
                if tones && sample.bitPattern == value.bitPattern { exact += 1 }
            }
            if tones { compared += reference.count }
            #expect(Double(worst) <= manifest.floatAbsTol, "\(fixture.file): worst \(worst)")
            #expect(pcm.allSatisfy { abs($0) <= 0.6 + 1e-6 })
            covered.insert("\(fixture.geometry)-\(fixture.class)")
        }
        #expect(covered.count == 11)
        #expect(compared > 400_000)
        // On macOS every sample is bit-identical (measured 2026-12-01); the tolerance is for a C
        // library whose sine differs from numpy's in the last bits. Nine in ten must still match.
        // The compact frame is a sum of 683 carriers where the reference uses an FFT, so its last
        // bits differ and only the tolerance applies.
        #expect(exact * 10 > compared * 9)
    }

    /// The comparison above can fail: one changed payload bit moves samples far past tolerance.
    @Test func goldenComparisonDetectsAOneBitChange() throws {
        let fixture = try #require(
            try Control.pcmManifest().cases.first { $0.geometry == 1 && $0.class == 2 })
        let reference = try Control.float32(fixture.file)
        var payload = fixture.payload
        payload[5] ^= 0x10
        let pcm = try #require(Control.encode(fixture.geometry, fixture.class, payload))
        let worst = zip(pcm, reference).map { abs($0 - $1) }.max() ?? 0
        #expect(worst > 0.1)
    }

    @Test func shortPayloadsArePaddedToTheirSlot() throws {
        let geometry = CYRINX_CONTROL_GEOMETRY_S120_K45
        let empty = try #require(Control.encode(geometry, CYRINX_CONTROL_CLASS_ACK, []))
        #expect(empty.count == Control.frameSamples(geometry, CYRINX_CONTROL_CLASS_ACK))
        // A shorter payload is a different frame from the zero-padded full-length one: the
        // length field differs.
        let short = try #require(Control.encode(geometry, CYRINX_CONTROL_CLASS_ACK, [1, 2, 3]))
        let padded = try #require(
            Control.encode(geometry, CYRINX_CONTROL_CLASS_ACK, [1, 2, 3, 0, 0, 0, 0, 0]))
        #expect(short != padded)
    }

    /// A payload lying in the output buffer is read before it is overwritten.
    @Test func payloadMayOverlapTheOutput() throws {
        for geometry in Control.geometries {
            let payload = Array(UInt8(1)...16)
            let expected = try #require(Control.encode(geometry, CYRINX_CONTROL_CLASS_BEACON, payload))
            var pcm = [Float](repeating: 0, count: expected.count)
            var written = 0
            let status = pcm.withUnsafeMutableBytes { raw -> cyrinx_abi_status_t in
                raw.copyBytes(from: payload)
                let samples = raw.bindMemory(to: Float.self)
                let bytes = UnsafeRawPointer(raw.baseAddress!).assumingMemoryBound(to: UInt8.self)
                return cyrinx_control_encode(
                    geometry, CYRINX_CONTROL_CLASS_BEACON, bytes, payload.count, samples.baseAddress,
                    samples.count, &written)
            }
            #expect(status == CYRINX_STATUS_OK && written == expected.count)
            #expect(pcm == expected, "geometry \(geometry)")
        }
    }

    @Test func badArgumentsAreRefusedWithoutWriting() {
        let geometry = CYRINX_CONTROL_GEOMETRY_S120_K45
        let needed = Control.frameSamples(geometry, CYRINX_CONTROL_CLASS_BEACON)!
        var pcm = [Float](repeating: 9, count: needed)
        var written = 0
        let payload = [UInt8](repeating: 7, count: 65)
        func run(_ g: UInt32, _ c: UInt32, _ length: Int, _ capacity: Int) -> Int32 {
            payload.withUnsafeBufferPointer { bytes in
                cyrinx_control_encode(g, c, bytes.baseAddress, length, &pcm, capacity, &written)
            }
        }
        #expect(run(geometry, 0, 8, needed) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(run(geometry, 4, 8, needed) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(run(geometry, CYRINX_CONTROL_CLASS_BEACON, 17, needed) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(run(geometry, CYRINX_CONTROL_CLASS_ACK, 9, needed) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            run(geometry, CYRINX_CONTROL_CLASS_CAPABILITY, 65, needed) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(run(7, CYRINX_CONTROL_CLASS_BEACON, 16, needed) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(written == 0)
        #expect(
            run(geometry, CYRINX_CONTROL_CLASS_BEACON, 16, needed - 1) == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        #expect(written == needed)
        #expect(pcm.allSatisfy { $0 == 9 })
        #expect(
            cyrinx_control_encode(geometry, CYRINX_CONTROL_CLASS_ACK, nil, 1, &pcm, needed, &written)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        // A size query: no buffer, zero capacity.
        written = 0
        #expect(
            cyrinx_control_encode(geometry, CYRINX_CONTROL_CLASS_ACK, nil, 0, nil, 0, &written)
                == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        #expect(written == Control.frameSamples(geometry, CYRINX_CONTROL_CLASS_ACK))
        written = 0
        #expect(
            cyrinx_control_encode(geometry, CYRINX_CONTROL_CLASS_ACK, nil, 0, nil, 5, &written)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(written == 0)
        #expect(pcm.allSatisfy { $0 == 9 })
    }
}
