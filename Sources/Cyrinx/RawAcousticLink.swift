#if os(macOS)
    import AVFoundation
    import Foundation

    /// What a ``RawAcousticMacLink`` has done so far. The values are read one by one while the audio
    /// code changes them, mostly without a lock, so they are for display, not for decisions.
    public struct RawAcousticDiagnostics: Sendable {
        /// Samples per second of the microphone, or 0 before the link has started.
        public let observedInputSampleRateHz: UInt32
        /// Samples per second of the speaker, or 0 before the link has started.
        public let observedOutputSampleRateHz: UInt32
        /// Calls to `send`, whether or not the sound has been played.
        public let txFrameCount: UInt64
        /// Nonempty frames decoded and handed to the receive closure.
        public let rxFrameCount: UInt64
        /// Samples waiting to be played, at the configured rate.
        public let pendingOutputSampleCount: UInt64
        /// Loudness (root mean square) of the latest microphone buffer, where full scale is 1.
        public let recentInputRms: Float
    }

    /// Plays and records single frames with one of the simple tone codes in ``RawAcousticCodec``. Used by
    /// the Mac test programs to check that sound gets through at all. It is slow, has no
    /// acknowledgements or automatic resends, and is not part of the fast codec or the live link.
    public final class RawAcousticMacLink: @unchecked Sendable {
        private let config: Config
        private let codecKind: RawAcousticCodec
        private let engine = AVAudioEngine()
        private let txLock = NSLock()
        private let codecLock = NSLock()
        private let captureLock = NSLock()
        private let gateLock = NSLock()
        private let decodeQueue = DispatchQueue(label: "cyrinx.raw.decode")
        private var txSampleQueue: [Float] = []
        private var txSampleReadIndex = 0
        private var capturedInputSamples: [Float] = []
        private var captureInputEnabled = false
        private var sourceNode: AVAudioSourceNode?
        private var receiveHandler: ((Data) -> Void)?
        private var observedInputSampleRateHz: UInt32 = 0
        private var observedOutputSampleRateHz: UInt32 = 0
        private var txFrameCount: UInt64 = 0
        private var rxFrameCount: UInt64 = 0
        private var recentInputRms: Float = 0
        private let activityThreshold: Float
        private let preRollSamples: Int
        private let decodeOnBurstClose: Bool
        private let maxBurstSamples: Int
        private let postRollBuffers = 3
        private var rxPreRoll: [Float] = []
        private var rxBurstSamples: [Float] = []
        private var rxBurstOpen = false
        private var rxHangoverBuffers = 0
        private var basicCodec: BasicToneCodec?
        private var reverseBurstCodec: ReverseBurstCodec?
        private var ookCodec: OOKToneCodec?
        private var morseCodec: MorseToneCodec?
        private var dtmfCodec: DTMFCodec?
        private var nibbleCodec: NibbleToneCodec?
        private lazy var sourceFormat: AVAudioFormat? = {
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(config.sampleRateHz),
                channels: 1,
                interleaved: false
            )
        }()

        /// Sets up the codec; nothing is played or recorded until `start`.
        ///
        /// - Parameters:
        ///   - config: Supplies the sample rate, among other settings. The microphone must run at that rate:
        ///     its samples are decoded as they arrive, without converting them.
        ///   - rawCodec: The tone code. Both ends must use the same one; `.auto` can choose differently
        ///     for different roles.
        ///   - dcssSymbolSamples: Length of one symbol or timing unit of the tone code, in samples; nil
        ///     asks for 960. Each code holds it to a range of its own: `.morse` uses at least 1,200.
        ///     Both ends must end up with the same value.
        ///   - preambleSyncThreshold: Has no effect.
        public init(
            config: Config,
            rawCodec: RawAcousticCodec = .auto,
            dcssSymbolSamples: Int? = nil,
            preambleSyncThreshold: Float? = nil
        ) {
            self.config = config
            codecKind = RawAcousticCodec.resolved(rawCodec, config: config)
            decodeOnBurstClose = codecKind == .nibble
            switch codecKind {
            case .nibble:
                activityThreshold = 0.0030
            case .dtmf, .ook, .morse:
                activityThreshold = 0.0020
            case .reverseBurst:
                activityThreshold = 0.0018
            case .basic, .auto:
                activityThreshold = 0.0015
            }
            preRollSamples = max(4096, min(32_768, (dcssSymbolSamples ?? 960) * 12))
            maxBurstSamples = Int(config.sampleRateHz) * 8
            if codecKind == .ook {
                ookCodec = OOKToneCodec(config: config, symbolSamples: dcssSymbolSamples ?? 960)
            } else if codecKind == .morse {
                morseCodec = MorseToneCodec(config: config, symbolSamples: dcssSymbolSamples ?? 960)
            } else if codecKind == .reverseBurst {
                reverseBurstCodec = ReverseBurstCodec(config: config, symbolSamples: dcssSymbolSamples ?? 960)
            } else if codecKind == .dtmf {
                dtmfCodec = DTMFCodec(config: config, symbolSamples: dcssSymbolSamples ?? 960)
            } else if codecKind == .nibble {
                nibbleCodec = NibbleToneCodec(config: config, symbolSamples: dcssSymbolSamples ?? 960)
            } else {
                basicCodec = BasicToneCodec(config: config, symbolSamples: dcssSymbolSamples ?? 960)
            }
        }

        /// Starts the speaker and the microphone. `onReceive` gets each nonempty decoded frame, normally on a
        /// private queue, not the main thread. With `.nibble`, `stop` can also call it, on the thread that
        /// called `stop`.
        public func start(onReceive: @escaping (Data) -> Void) throws {
            guard let sourceFormat else {
                throw NSError(
                    domain: "cyrinx.raw",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "failed to create source format"]
                )
            }

            receiveHandler = onReceive
            if sourceNode == nil {
                sourceNode = AVAudioSourceNode(format: sourceFormat) { [weak self] _, _, frameCount, ioData in
                    self?.renderOutbound(ioData: ioData, frameCount: Int(frameCount))
                    return noErr
                }
            }

            if let sourceNode, sourceNode.engine == nil {
                engine.attach(sourceNode)
                engine.connect(sourceNode, to: engine.mainMixerNode, format: sourceFormat)
            }

            engine.inputNode.removeTap(onBus: 0)
            engine.inputNode.installTap(
                onBus: 0,
                bufferSize: 1024,
                format: engine.inputNode.inputFormat(forBus: 0)
            ) { [weak self] buffer, _ in
                self?.ingestInboundBuffer(buffer)
            }

            engine.mainMixerNode.outputVolume = 1.0
            engine.prepare()
            try engine.start()

            observedInputSampleRateHz = UInt32(engine.inputNode.inputFormat(forBus: 0).sampleRate.rounded())
            observedOutputSampleRateHz = UInt32(
                engine.outputNode.outputFormat(forBus: 0).sampleRate.rounded())
        }

        /// Stops both. Sound that has not been played yet is dropped. With `.nibble`, a
        /// burst still being collected is decoded first, and can still reach the receive closure.
        public func stop() {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            decodeQueue.sync {}
            if let pendingBurst = takePendingDecodeBurst() {
                decodeInboundSamples(pendingBurst)
            }
            decodeQueue.sync {}
            clearTxQueue()
            receiveHandler = nil
        }

        /// Turns `frame` into sound and queues it, then returns without waiting for it to play. Frames
        /// queued before `start` play once it is called. A frame longer than the tone code carries is
        /// cut without an error; see
        /// ``RawAcousticDebug/encodeWaveform(config:payload:symbolSamples:rawCodec:)`` for the limits.
        /// It never throws in the current version.
        public func send(frame: Data) throws {
            codecLock.lock()
            let waveform: [Float]
            if var codec = basicCodec {
                waveform = codec.encode(payload: frame)
                basicCodec = codec
            } else if var codec = morseCodec {
                waveform = codec.encode(payload: frame)
                morseCodec = codec
            } else if var codec = reverseBurstCodec {
                waveform = codec.encode(payload: frame)
                reverseBurstCodec = codec
            } else if var codec = dtmfCodec {
                waveform = codec.encode(payload: frame)
                dtmfCodec = codec
            } else if var codec = nibbleCodec {
                waveform = codec.encode(payload: frame)
                nibbleCodec = codec
            } else if var codec = ookCodec {
                waveform = codec.encode(payload: frame)
                ookCodec = codec
            } else {
                waveform = []
            }
            codecLock.unlock()
            txFrameCount += 1
            enqueueTxSamples(waveform)
        }

        /// The counters and rates at this moment.
        public var diagnostics: RawAcousticDiagnostics {
            RawAcousticDiagnostics(
                observedInputSampleRateHz: observedInputSampleRateHz,
                observedOutputSampleRateHz: observedOutputSampleRateHz,
                txFrameCount: txFrameCount,
                rxFrameCount: rxFrameCount,
                pendingOutputSampleCount: pendingTxSamples(),
                recentInputRms: recentInputRms
            )
        }

        /// Starts or stops keeping the samples of the first microphone channel, for saving a recording.
        /// It grows without limit while this is on. Turning it off discards what was kept, so take the
        /// snapshot first.
        public func setInputCaptureEnabled(_ enabled: Bool) {
            captureLock.lock()
            captureInputEnabled = enabled
            if !enabled {
                capturedInputSamples.removeAll(keepingCapacity: false)
            }
            captureLock.unlock()
        }

        /// A copy of the microphone samples kept since capture was turned on, at the microphone's own rate.
        public func snapshotCapturedInput() -> [Float] {
            captureLock.lock()
            let snapshot = capturedInputSamples
            captureLock.unlock()
            return snapshot
        }

        private func renderOutbound(
            ioData: UnsafeMutablePointer<AudioBufferList>,
            frameCount: Int
        ) {
            guard frameCount > 0 else {
                return
            }

            let buffers = UnsafeMutableAudioBufferListPointer(ioData)
            guard !buffers.isEmpty else {
                return
            }

            if buffers.count == 1 {
                renderSingleOutputBuffer(buffers[0], frameCount: frameCount)
                return
            }

            var mono = [Float](repeating: 0, count: frameCount)
            _ = mono.withUnsafeMutableBufferPointer { ptr in
                dequeueTxSamples(into: ptr.baseAddress!, sampleCount: frameCount)
            }
            for buffer in buffers {
                guard let data = buffer.mData else {
                    continue
                }
                let out = data.assumingMemoryBound(to: Float.self)
                let sampleCount = min(frameCount, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
                for idx in 0..<sampleCount {
                    out[idx] = mono[idx]
                }
            }
        }

        private func renderSingleOutputBuffer(_ buffer: AudioBuffer, frameCount: Int) {
            let sampleCount = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            guard sampleCount > 0, let data = buffer.mData else {
                return
            }

            let out = data.assumingMemoryBound(to: Float.self)
            let toFill = min(sampleCount, frameCount)
            let copied = dequeueTxSamples(into: out, sampleCount: toFill)
            if copied < toFill {
                (out + copied).initialize(repeating: 0, count: toFill - copied)
            }
            if toFill < sampleCount {
                (out + toFill).initialize(repeating: 0, count: sampleCount - toFill)
            }
        }

        private func enqueueTxSamples(_ samples: [Float]) {
            guard !samples.isEmpty else {
                return
            }
            txLock.lock()
            txSampleQueue.append(contentsOf: samples)
            txLock.unlock()
        }

        private func dequeueTxSamples(into out: UnsafeMutablePointer<Float>, sampleCount: Int) -> Int {
            txLock.lock()
            let available = max(0, txSampleQueue.count - txSampleReadIndex)
            let copied = min(sampleCount, available)
            if copied > 0 {
                for idx in 0..<copied {
                    out[idx] = txSampleQueue[txSampleReadIndex + idx]
                }
                txSampleReadIndex += copied
            }
            if txSampleReadIndex > 4096, txSampleReadIndex * 2 > txSampleQueue.count {
                txSampleQueue.removeFirst(txSampleReadIndex)
                txSampleReadIndex = 0
            }
            txLock.unlock()
            return copied
        }

        private func ingestInboundBuffer(_ buffer: AVAudioPCMBuffer) {
            guard let channel = buffer.floatChannelData?.pointee else {
                return
            }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else {
                return
            }

            let samples = UnsafeBufferPointer(start: channel, count: frameLength)
            var energy: Float = 0
            for sample in samples {
                energy += sample * sample
            }
            recentInputRms = sqrt(energy / Float(frameLength))
            captureLock.lock()
            if captureInputEnabled {
                capturedInputSamples.append(contentsOf: samples)
            }
            captureLock.unlock()
            guard let copiedSamples = prepareDecodeSamples(Array(samples), rms: recentInputRms) else {
                return
            }
            decodeQueue.async { [weak self] in
                self?.decodeInboundSamples(copiedSamples)
            }
        }

        private func prepareDecodeSamples(_ samples: [Float], rms: Float) -> [Float]? {
            gateLock.lock()
            defer { gateLock.unlock() }

            if decodeOnBurstClose {
                return prepareBurstDecodeSamplesLocked(samples, rms: rms)
            }

            if rms >= activityThreshold {
                let combined = (!rxBurstOpen && !rxPreRoll.isEmpty) ? (rxPreRoll + samples) : samples
                rxBurstOpen = true
                rxHangoverBuffers = postRollBuffers
                rxPreRoll.removeAll(keepingCapacity: false)
                return combined
            }

            if rxBurstOpen, rxHangoverBuffers > 0 {
                rxHangoverBuffers -= 1
                if rxHangoverBuffers == 0 {
                    rxBurstOpen = false
                }
                return samples
            }

            rxBurstOpen = false
            rxHangoverBuffers = 0
            if samples.count > preRollSamples {
                rxPreRoll = Array(samples.suffix(preRollSamples))
            } else {
                rxPreRoll = samples
            }
            return nil
        }

        private func prepareBurstDecodeSamplesLocked(_ samples: [Float], rms: Float) -> [Float]? {
            if rms >= activityThreshold {
                if !rxBurstOpen, !rxPreRoll.isEmpty {
                    appendBurstSamplesLocked(rxPreRoll)
                }
                appendBurstSamplesLocked(samples)
                rxBurstOpen = true
                rxHangoverBuffers = postRollBuffers
                rxPreRoll.removeAll(keepingCapacity: false)
                return nil
            }

            if rxBurstOpen {
                appendBurstSamplesLocked(samples)
                rxHangoverBuffers -= 1
                if rxHangoverBuffers <= 0 {
                    rxBurstOpen = false
                    rxHangoverBuffers = 0
                    return flushDecodeBurstLocked()
                }
                return nil
            }

            rxBurstOpen = false
            rxHangoverBuffers = 0
            if samples.count > preRollSamples {
                rxPreRoll = Array(samples.suffix(preRollSamples))
            } else {
                rxPreRoll = samples
            }
            return nil
        }

        private func appendBurstSamplesLocked(_ samples: [Float]) {
            guard !samples.isEmpty else {
                return
            }
            if samples.count >= maxBurstSamples {
                rxBurstSamples = Array(samples.suffix(maxBurstSamples))
                return
            }
            let overflow = (rxBurstSamples.count + samples.count) - maxBurstSamples
            if overflow > 0 {
                rxBurstSamples.removeFirst(min(overflow, rxBurstSamples.count))
            }
            rxBurstSamples.append(contentsOf: samples)
        }

        private func takePendingDecodeBurst() -> [Float]? {
            gateLock.lock()
            defer { gateLock.unlock() }
            return flushDecodeBurstLocked()
        }

        private func flushDecodeBurstLocked() -> [Float]? {
            guard decodeOnBurstClose, !rxBurstSamples.isEmpty else {
                return nil
            }
            let samples = rxBurstSamples
            rxBurstSamples.removeAll(keepingCapacity: false)
            return samples
        }

        private func decodeInboundSamples(_ samples: [Float]) {
            codecLock.lock()
            let decodedFrames: [Data]
            if var codec = basicCodec {
                decodedFrames = samples.withUnsafeBufferPointer { codec.ingest(samples: $0) }
                basicCodec = codec
            } else if var codec = morseCodec {
                decodedFrames = samples.withUnsafeBufferPointer { codec.ingest(samples: $0) }
                morseCodec = codec
            } else if var codec = reverseBurstCodec {
                decodedFrames = samples.withUnsafeBufferPointer { codec.ingest(samples: $0) }
                reverseBurstCodec = codec
            } else if var codec = dtmfCodec {
                decodedFrames = samples.withUnsafeBufferPointer { codec.ingest(samples: $0) }
                dtmfCodec = codec
            } else if var codec = nibbleCodec {
                decodedFrames = samples.withUnsafeBufferPointer { codec.ingest(samples: $0) }
                nibbleCodec = codec
            } else if var codec = ookCodec {
                decodedFrames = samples.withUnsafeBufferPointer { codec.ingest(samples: $0) }
                ookCodec = codec
            } else {
                decodedFrames = []
            }
            codecLock.unlock()

            for decoded in decodedFrames where !decoded.isEmpty {
                rxFrameCount += 1
                receiveHandler?(decoded)
            }
        }

        private func pendingTxSamples() -> UInt64 {
            txLock.lock()
            let available = max(0, txSampleQueue.count - txSampleReadIndex)
            txLock.unlock()
            return UInt64(available)
        }

        private func clearTxQueue() {
            txLock.lock()
            txSampleQueue.removeAll(keepingCapacity: false)
            txSampleReadIndex = 0
            txLock.unlock()
        }
    }
#endif
