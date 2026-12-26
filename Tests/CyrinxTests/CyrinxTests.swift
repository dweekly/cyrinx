import CCyrinx
import XCTest

@testable import Cyrinx

final class CyrinxTests: XCTestCase {
    func testVersionMatchesRelease() {
        XCTAssertEqual(Cyrinx.version, "3.0.0-beta.1")
    }

    func testStatusHelpersExposeNamesAndDescriptions() {
        XCTAssertEqual(Cyrinx.statusName(for: -4), "CYRINX_ERR_TIMEOUT")
        XCTAssertTrue(Cyrinx.statusDescription(for: -4).localizedCaseInsensitiveContains("timed out"))
        XCTAssertEqual(Cyrinx.statusName(for: -1234), "CYRINX_ERR_UNKNOWN")
    }

    func testCyrinxErrorDescriptionIncludesStatusMetadata() {
        let error = CyrinxError.status(-4)
        XCTAssertEqual(error.statusCode, -4)
        XCTAssertEqual(error.statusName, "CYRINX_ERR_TIMEOUT")
        XCTAssertTrue(error.description.contains("CYRINX_ERR_TIMEOUT"))
        XCTAssertTrue(error.description.localizedCaseInsensitiveContains("timed out"))
        XCTAssertNotNil(error.recoverySuggestion)
    }

    func testLoopbackBidirectionalReliableTransfer() throws {
        let a = try CyrinxSession(config: Config(role: .master))
        let b = try CyrinxSession(config: Config(role: .slave))

        try CyrinxSession.linkInMemory(a, b)
        try a.start()
        try b.start()

        let first = Data("mac-to-phone".utf8)
        try a.send(first, streamID: 1, qos: .reliable, priority: .high, flags: [.fin])
        let receivedAtB = try b.receive(timeoutMS: 100)
        XCTAssertEqual(receivedAtB?.data, first)
        XCTAssertEqual(receivedAtB?.streamID, 1)
        XCTAssertEqual(receivedAtB?.priority, .high)
        XCTAssertEqual(receivedAtB?.flags, [.fin])

        let second = Data("phone-to-mac".utf8)
        try b.send(second, streamID: 3, qos: .reliable, priority: .normal, flags: [.fin])
        let receivedAtA = try a.receive(timeoutMS: 100)
        XCTAssertEqual(receivedAtA?.data, second)
        XCTAssertEqual(receivedAtA?.streamID, 3)
        XCTAssertEqual(receivedAtA?.flags, [.fin])
    }

    func testFirstValidInboundFramePromotesDiscoveryToRobust() throws {
        let a = try CyrinxSession(config: Config(role: .master))
        let b = try CyrinxSession(config: Config(role: .slave))

        try CyrinxSession.linkInMemory(a, b)
        try a.start()
        try b.start()

        XCTAssertEqual(b.metrics.gear, .discovery)

        try a.send(Data("hello".utf8), streamID: 1, qos: .bestEffort, priority: .normal, flags: [.fin])
        let received = try b.receive(timeoutMS: 100)
        XCTAssertEqual(received?.data, Data("hello".utf8))

        XCTAssertNotEqual(b.metrics.gear, .discovery)
    }

    func testFragmentationAndReassemblyAt4KB() throws {
        let a = try CyrinxSession(config: Config(role: .master))
        let b = try CyrinxSession(config: Config(role: .slave))

        try CyrinxSession.linkInMemory(a, b)
        try a.start()
        try b.start()

        let payload = Data((0..<4096).map { UInt8($0 % 251) })
        try a.send(payload, streamID: 5, qos: .reliable, priority: .critical, flags: [.fin])

        let received = try b.receive(timeoutMS: 200)
        XCTAssertEqual(received?.data, payload)
        XCTAssertEqual(received?.streamID, 5)
        XCTAssertEqual(received?.priority, .critical)
    }

    func testMultiplexedStreamsInterleaveWithoutLosingMetadata() throws {
        let a = try CyrinxSession(config: Config(role: .master))
        let b = try CyrinxSession(config: Config(role: .slave))

        try CyrinxSession.linkInMemory(a, b)
        try a.start()
        try b.start()

        let alpha = Data("alpha".utf8)
        let beta = Data("beta".utf8)
        let gamma = Data("gamma".utf8)

        try a.send(alpha, streamID: 7, qos: .reliable, priority: .low)
        try a.send(beta, streamID: 9, qos: .reliable, priority: .critical, flags: [.fin])
        try a.send(gamma, streamID: 7, qos: .reliable, priority: .high, flags: [.fin])

        let r1 = try b.receive(timeoutMS: 100)
        let r2 = try b.receive(timeoutMS: 100)
        let r3 = try b.receive(timeoutMS: 100)

        XCTAssertEqual(r1?.data, alpha)
        XCTAssertEqual(r1?.streamID, 7)
        XCTAssertEqual(r1?.priority, .low)

        XCTAssertEqual(r2?.data, beta)
        XCTAssertEqual(r2?.streamID, 9)
        XCTAssertEqual(r2?.priority, .critical)
        XCTAssertEqual(r2?.flags, [.fin])

        XCTAssertEqual(r3?.data, gamma)
        XCTAssertEqual(r3?.streamID, 7)
        XCTAssertEqual(r3?.priority, .high)
        XCTAssertEqual(r3?.flags, [.fin])
    }

    func testControlStreamIsRejectedForApplicationSend() throws {
        let a = try CyrinxSession(config: Config(role: .master))
        try a.start()

        XCTAssertThrowsError(try a.send(Data("x".utf8), streamID: 0, qos: .reliable)) { error in
            guard case CyrinxError.status(let code) = error else {
                return XCTFail("Expected cyrinx status error")
            }
            XCTAssertEqual(code, CYRINX_ERR_INVALID_ARGUMENT.rawValue)
        }
    }

    func testAudibleBeaconRequiresAudioBackend() throws {
        let session = try CyrinxSession(config: Config(role: .master, transportBackend: .inMemory))
        XCTAssertThrowsError(try session.playLocalAudibleBeacon()) { error in
            guard case CyrinxError.status(let code) = error else {
                return XCTFail("Expected cyrinx status error")
            }
            XCTAssertEqual(code, CYRINX_ERR_UNSUPPORTED.rawValue)
        }
    }

    func testRawNibbleConfiguredAudibleBandRoundTrip() {
        let config = Config(
            role: .master,
            transportBackend: .inMemory,
            sampleRateHz: 44_100,
            bandStartHz: 1_200,
            bandEndHz: 2_200,
            txGainCap: 0.80
        )
        let payload = Data("hi".utf8)
        var txCodec = NibbleToneCodec(config: config, symbolSamples: 1_920)
        let waveform = txCodec.encode(payload: payload)
        var rxCodec = NibbleToneCodec(config: config, symbolSamples: 1_920)
        let burst = [Float](repeating: 0, count: 4_096) + waveform + [Float](repeating: 0, count: 4_096)
        let decoded = rxCodec.decodeWaveform(burst)

        XCTAssertEqual(decoded, [payload])
    }

    func testARCSelectGearTransitions() {
        var metrics = cyrinx_metrics_t()
        var policy = cyrinx_arc_policy_t()
        cyrinx_default_arc_policy(&policy)

        metrics.snr_db = 26.0
        metrics.evm_pct = 4.5
        metrics.per_2s = 0.002

        let up = cyrinx_arc_select_gear(
            CYRINX_GEAR_G3_QPSK,
            &metrics,
            &policy,
            3000,
            0,
            0,
            0
        )
        XCTAssertEqual(up, CYRINX_GEAR_G3_16QAM)

        metrics.snr_db = 12.0
        metrics.evm_pct = 18.0
        metrics.per_2s = 0.2

        let down = cyrinx_arc_select_gear(
            CYRINX_GEAR_G3_QPSK,
            &metrics,
            &policy,
            3000,
            0,
            2,
            0
        )
        XCTAssertEqual(down, CYRINX_GEAR_G2_ROBUST)

        let lost = cyrinx_arc_select_gear(
            CYRINX_GEAR_G3_16QAM,
            &metrics,
            &policy,
            3000,
            0,
            0,
            1
        )
        XCTAssertEqual(lost, CYRINX_GEAR_G1_DISCOVERY)
    }

    func testPHYUtilitiesZCAndCFOAndDynamicCP() {
        var zc = [cyrinx_complex_f32_t](repeating: cyrinx_complex_f32_t(re: 0, im: 0), count: 127)
        let zcRC = cyrinx_zc_generate(25, 127, &zc, zc.count)
        XCTAssertEqual(zcRC, CYRINX_OK.rawValue)

        let mag0 = sqrt((zc[0].re * zc[0].re) + (zc[0].im * zc[0].im))
        let mag10 = sqrt((zc[10].re * zc[10].re) + (zc[10].im * zc[10].im))
        XCTAssertEqual(mag0, 1.0, accuracy: 1e-5)
        XCTAssertEqual(mag10, 1.0, accuracy: 1e-5)

        let expectedCFO: Float = 58.0
        let deltaT = Float(127) / 48_000.0
        let phase = 2.0 * Float.pi * expectedCFO * deltaT
        var p1 = cyrinx_complex_f32_t(re: 1.0, im: 0.0)
        var p2 = cyrinx_complex_f32_t(re: cos(phase), im: sin(phase))

        let estimated = cyrinx_estimate_cfo_hz(&p1, &p2, 127, 48_000)
        XCTAssertEqual(estimated, expectedCFO, accuracy: 0.5)

        var config = cyrinx_config_t()
        cyrinx_default_config(&config)
        config.enable_dynamic_cp = 1
        config.enable_sfbc_static_mode = 1
        config.ofdm_cp_samples_default = 96
        config.ofdm_cp_samples_min = 10

        let cpQuietStatic = cyrinx_select_cp_samples(&config, 0.2, 1)
        let cpNoisy = cyrinx_select_cp_samples(&config, 2.5, 0)

        XCTAssertLessThan(cpQuietStatic, 96)
        XCTAssertGreaterThanOrEqual(cpQuietStatic, 10)
        XCTAssertEqual(cpNoisy, 96)
    }

    func testPHYStubOFDMQPSKGoldenVectorCAPI() {
        var config = cyrinx_phy_stub_config_t(
            mode: CYRINX_PHY_STUB_OFDM_QPSK, sample_rate_hz: 0, fft_size: 0, cp_samples: 0)
        cyrinx_phy_stub_default_config(CYRINX_PHY_STUB_OFDM_QPSK, &config)

        let symbols: [UInt8] = [0, 1, 2, 3]
        var samples = [cyrinx_complex_f32_t](
            repeating: cyrinx_complex_f32_t(re: 0, im: 0), count: symbols.count)
        var sampleCount = samples.count

        let rcMod = symbols.withUnsafeBufferPointer { ptr in
            cyrinx_phy_modulate_stub(&config, ptr.baseAddress, symbols.count, &samples, &sampleCount)
        }
        XCTAssertEqual(rcMod, CYRINX_OK.rawValue)
        XCTAssertEqual(sampleCount, symbols.count)

        let k: Float = 0.70710677
        XCTAssertEqual(samples[0].re, k, accuracy: 1e-5)
        XCTAssertEqual(samples[0].im, k, accuracy: 1e-5)
        XCTAssertEqual(samples[1].re, -k, accuracy: 1e-5)
        XCTAssertEqual(samples[1].im, k, accuracy: 1e-5)
        XCTAssertEqual(samples[2].re, k, accuracy: 1e-5)
        XCTAssertEqual(samples[2].im, -k, accuracy: 1e-5)
        XCTAssertEqual(samples[3].re, -k, accuracy: 1e-5)
        XCTAssertEqual(samples[3].im, -k, accuracy: 1e-5)

        var demod = [UInt8](repeating: 0, count: symbols.count)
        var demodCount = demod.count
        let rcDemod = cyrinx_phy_demodulate_stub(&config, &samples, sampleCount, &demod, &demodCount)
        XCTAssertEqual(rcDemod, CYRINX_OK.rawValue)
        XCTAssertEqual(demodCount, symbols.count)
        XCTAssertEqual(demod, symbols)
    }

    func testPHYStubSwiftDCSSRoundTrip() throws {
        let config = PHYStub.defaultConfig(for: .dcss)
        let symbols: [UInt8] = [0, 64, 128, 192]
        let samples = try PHYStub.modulate(symbols: symbols, config: config)
        XCTAssertEqual(samples.count, symbols.count)

        XCTAssertEqual(samples[0].re, 1.0, accuracy: 1e-5)
        XCTAssertEqual(samples[0].im, 0.0, accuracy: 1e-5)
        XCTAssertEqual(samples[1].re, 0.0, accuracy: 1e-4)
        XCTAssertEqual(samples[1].im, 1.0, accuracy: 1e-4)
        XCTAssertEqual(samples[2].re, -1.0, accuracy: 1e-4)
        XCTAssertEqual(samples[2].im, 0.0, accuracy: 1e-4)

        let decoded = try PHYStub.demodulate(samples: samples, config: config)
        XCTAssertEqual(decoded, symbols)
    }

    func testSimulationRunnerProducesDeterministicCoreMetrics() throws {
        let options = SimulationOptions(
            packetCount: 24,
            payloadBytes: 64,
            streamID: 33,
            priority: .normal,
            interPacketIntervalMS: 0,
            seed: 12345
        )

        let resultA = try SimulationRunner.run(profile: .quietDesktop, options: options)
        let resultB = try SimulationRunner.run(profile: .quietDesktop, options: options)

        XCTAssertEqual(resultA.packetCount, 24)
        XCTAssertEqual(resultA.packetsDelivered, 24)
        XCTAssertEqual(resultA.packetsFailed, 0)
        XCTAssertEqual(resultA.packetsDelivered, resultB.packetsDelivered)
        XCTAssertEqual(resultA.packetsFailed, resultB.packetsFailed)
        XCTAssertEqual(resultA.finalGear, resultB.finalGear)
        XCTAssertEqual(resultA.gearHistogram, resultB.gearHistogram)
        XCTAssertGreaterThan(resultA.goodputBps, 0)
    }

    func testSimulationJSONEncodingContainsProfileAndCounts() throws {
        let options = SimulationOptions(
            packetCount: 8, payloadBytes: 48, streamID: 5, interPacketIntervalMS: 0)
        let result = try SimulationRunner.run(profile: .officeBurst, options: options)
        let json = try SimulationRunner.makeJSON(result)

        XCTAssertTrue(json.contains("\"profile\""))
        XCTAssertTrue(json.contains("office-burst"))
        XCTAssertTrue(json.contains("\"packetsDelivered\""))
        XCTAssertTrue(json.contains("\"packetsFailed\""))
    }

    func testHandshakeCapacityExchange() throws {
        let a = try CyrinxSession(config: Config(role: .master, channels: 2))
        let b = try CyrinxSession(config: Config(role: .slave, channels: 1))

        try CyrinxSession.linkInMemory(a, b)
        try a.start()
        try b.start()

        // Initially we are in discovery gear, peer counts should be 0
        XCTAssertEqual(a.metrics.peerMicsCount, 0)
        XCTAssertEqual(a.metrics.peerSpeakersCount, 0)
        XCTAssertEqual(b.metrics.peerMicsCount, 0)
        XCTAssertEqual(b.metrics.peerSpeakersCount, 0)

        // Master sends a packet to trigger transition to Gear 2 Robust Mode
        try a.send(Data("hello".utf8), streamID: 1, qos: .bestEffort, priority: .normal, flags: [.fin])

        // Drain b
        _ = try b.receive(timeoutMS: 150)

        // Now verify both sessions have exchanged and saved the peer capacities
        XCTAssertEqual(a.metrics.peerMicsCount, 1)
        XCTAssertEqual(a.metrics.peerSpeakersCount, 1)
        XCTAssertEqual(b.metrics.peerMicsCount, 2)
        XCTAssertEqual(b.metrics.peerSpeakersCount, 2)
    }

    func testMultiVariableCapabilityHandshake() throws {
        // Master config with custom signature and buffer capacity
        let a = try CyrinxSession(
            config: Config(role: .master, channels: 2, deviceSignature: 0x01, maxBufferCapacity: 32768))
        // Slave config with custom signature and buffer capacity
        let b = try CyrinxSession(
            config: Config(role: .slave, channels: 1, deviceSignature: 0x02, maxBufferCapacity: 65536))

        try CyrinxSession.linkInMemory(a, b)
        try a.start()
        try b.start()

        // Master sends a packet to trigger handshake & gear transition
        try a.send(
            Data("cap_handshake".utf8), streamID: 1, qos: .bestEffort, priority: .normal, flags: [.fin])

        // Drain b
        _ = try b.receive(timeoutMS: 150)

        // Verify both sessions resolved signature and buffer capacity correctly
        XCTAssertEqual(a.metrics.peerDeviceSignature, 0x02)
        XCTAssertEqual(a.metrics.peerMaxBufferCapacity, 65536)
        XCTAssertEqual(b.metrics.peerDeviceSignature, 0x01)
        XCTAssertEqual(b.metrics.peerMaxBufferCapacity, 32768)
    }

    func testAmbientNoiseScannerPSD() {
        #if canImport(Accelerate)
            // Simulate a 48 kHz buffer with a strong spike at 19.2 kHz
            var samples = [Float](repeating: 0, count: 1024)
            let sampleRate: Float = 48_000.0
            let spikeFreq: Float = 19_200.0

            for i in 0..<1024 {
                let t = Float(i) / sampleRate
                // High-power tone at 19.2 kHz
                let tone = sin(2.0 * .pi * spikeFreq * t) * 15.0
                // Some lower-frequency ambient noise to set the baseline
                let noise = sin(2.0 * .pi * 1_000.0 * t) * 0.01
                samples[i] = tone + noise
            }

            let mask = AcousticNoiseScanner.generateNotchMask(
                samples: samples,
                sampleRateHz: 48_000,
                fftSize: 1024,
                bandStartHz: 18_500,
                bandEndHz: 23_500,
                thresholdDB: 8.0
            )

            XCTAssertEqual(mask.count, 14)

            // Find which subcarrier index corresponds to ~19.2 kHz
            let binWidth = 48_000.0 / 1024.0
            let startBin = Int(ceil(18_500.0 / binWidth))
            let targetBin = Int(round(19_200.0 / binWidth))
            let targetSubcarrierIdx = targetBin - startBin

            let byteIdx = targetSubcarrierIdx / 8
            let bitIdx = targetSubcarrierIdx % 8

            // The subcarrier at the spike frequency should be notched out (bit is 0)
            let bitVal = (mask[byteIdx] >> (7 - bitIdx)) & 1
            XCTAssertEqual(
                bitVal, 0, "Subcarrier near 19.2 kHz should be notched out due to the high-power spike")
        #endif
    }

    func testClosedLoopNotchMaskApplication() throws {
        #if canImport(Accelerate)
            // 1. Create a notch mask with a couple of notched-out subcarriers
            var customMask = [UInt8](repeating: 0xFF, count: 14)
            // Notch subcarriers at index 5 and 20
            customMask[0] &= ~(1 << (7 - 5))
            customMask[2] &= ~(1 << (7 - 4))  // index 20: 20/8 = 2, 20%8 = 4

            let config = VDSPOFDMConfig(
                sampleRateHz: 48_000,
                fftSize: 1024,
                cpSamples: 96,
                bandStartHz: 18_500,
                bandEndHz: 23_500,
                txGainCap: 0.12,
                peerNotchMask: customMask
            )

            let payload: [UInt8] = [42, 100, 200, 5, 9, 210]

            // Modulate with custom mask
            let modulated = try VDSPPHY.modulateOFDMQPSK(payload: payload, config: config)

            // Demodulate with the identical mask should succeed perfectly
            let demodulated = try VDSPPHY.demodulateOFDMQPSK(samples: modulated, config: config)
            XCTAssertEqual(demodulated, payload)

            // Demodulating with a different mask (e.g. default/no-notch) should fail or result in incorrect data
            let mismatchedConfig = VDSPOFDMConfig(
                sampleRateHz: 48_000,
                fftSize: 1024,
                cpSamples: 96,
                bandStartHz: 18_500,
                bandEndHz: 23_500,
                txGainCap: 0.12,
                peerNotchMask: [UInt8](repeating: 0xFF, count: 14)  // all enabled
            )

            do {
                let mismatchedDemodulated = try VDSPPHY.demodulateOFDMQPSK(
                    samples: modulated, config: mismatchedConfig)
                XCTAssertNotEqual(
                    mismatchedDemodulated, payload,
                    "Demodulating with a mismatched notch mask must yield incorrect data")
            } catch {
                // Throwing an error is also a completely correct failure path for a mismatched mask
            }
        #endif
    }

    func testECDHKeyAgreementAndSecureEnvelope() throws {
        // 1. Initialize two sessions with crypto enabled
        let a = try CyrinxSession(config: Config(role: .master, enableCrypto: true))
        let b = try CyrinxSession(config: Config(role: .slave, enableCrypto: true))

        try CyrinxSession.linkInMemory(a, b)
        try a.start()
        try b.start()

        // Before handshake, peer public key fields should be empty
        XCTAssertEqual(a.metrics.peerPublicKey, Data(repeating: 0, count: 32))
        XCTAssertEqual(b.metrics.peerPublicKey, Data(repeating: 0, count: 32))

        // 2. Trigger handshake by sending a best-effort packet
        try a.send(
            Data("ecdh_handshake".utf8), streamID: 1, qos: .bestEffort, priority: .normal, flags: [.fin])

        // Drain b
        _ = try b.receive(timeoutMS: 150)

        // 3. Verify public keys have been successfully exchanged
        let peerKeyAtA = a.metrics.peerPublicKey
        let peerKeyAtB = b.metrics.peerPublicKey

        XCTAssertEqual(peerKeyAtA.count, 32)
        XCTAssertEqual(peerKeyAtB.count, 32)
        XCTAssertNotEqual(peerKeyAtA, Data(repeating: 0, count: 32))
        XCTAssertNotEqual(peerKeyAtB, Data(repeating: 0, count: 32))

        // 4. Send encrypted payload from master to slave and verify it decodes successfully
        let testPayload = Data("SuperSecretEncryptedMessage".utf8)
        try a.send(testPayload, streamID: 3, qos: .bestEffort)

        let received = try b.receive(timeoutMS: 150)
        XCTAssertEqual(received?.data, testPayload)
        XCTAssertEqual(received?.streamID, 3)
    }

}
