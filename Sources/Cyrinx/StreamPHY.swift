import CCyrinx

/// A failure reported by a streaming C context. `code` is the `CYRINX_STATUS_*` value the C call
/// returned, unchanged; `call` names the C function.
public struct StreamStatusError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: Int32
    public let call: String

    public init(code: Int32, call: String) {
        self.code = code
        self.call = call
    }

    public var description: String { "\(call) returned \(code)" }

    static func check(_ status: Int32, _ call: String) throws(StreamStatusError) {
        if status != CYRINX_STATUS_OK { throw StreamStatusError(code: status, call: call) }
    }
}

/// Queues messages and renders them as continuous sound samples, for live output. Experimental.
/// Wraps the C transmitter `cyrinx_stream_tx.h`.
///
/// Call `enqueue`, then `prepare` until it reports `.nothingToPrepare` or `.slotsFull`. After
/// `.slotsFull`, let rendering move on before trying again; calling in a loop does not help. Read
/// `nextEvent` to follow each message: unread events keep queue slots occupied.
///
/// The object is not `Sendable`: it belongs to the one isolation domain that holds it, which
/// plays the C context's control role. The C render role, `render(into:)`, is the only other
/// entry point; an audio adapter calls the C function from its callback directly (see
/// docs/APPLE_AUDIO.md). The output is sample-identical to the batch encoder's frames with the
/// configured silences between them, however it is sliced.
public final class StreamTransmitter {
    /// `cyrinx_stream_tx_config_t`. The C context validates every value.
    public struct Configuration: Sendable, Equatable {
        /// Messages held at once, 1 to 64.
        public var maxQueueMessages: UInt32
        /// Frames encoded ahead of time, 1 to 16 and at most `maxQueueMessages`.
        public var preparedSlots: UInt32
        /// Total payload bytes held at once, 1 to 4,194,304.
        public var maxQueueBytes: UInt64
        /// Silence before a frame that starts when nothing was playing. Each silence here is a count of
        /// samples, 0 to 480,000.
        public var leadInSamples: UInt32
        /// Silence between frames of the same profile. It comes after the earlier frame's tail, so the
        /// two add up.
        public var gapSamples: UInt32
        /// The same between frames of different profiles; at least `gapSamples`.
        public var transitionGapSamples: UInt32
        /// Silence after every frame, before its message completes.
        public var tailSamples: UInt32

        /// The silence defaults are 100 ms at 48 kHz each.
        public init(
            maxQueueMessages: UInt32 = 8, preparedSlots: UInt32 = 2, maxQueueBytes: UInt64 = 1 << 20,
            leadInSamples: UInt32 = 4_800, gapSamples: UInt32 = 4_800, transitionGapSamples: UInt32 = 4_800,
            tailSamples: UInt32 = 4_800
        ) {
            self.maxQueueMessages = maxQueueMessages
            self.preparedSlots = preparedSlots
            self.maxQueueBytes = maxQueueBytes
            self.leadInSamples = leadInSamples
            self.gapSamples = gapSamples
            self.transitionGapSamples = transitionGapSamples
            self.tailSamples = tailSamples
        }

        var raw: cyrinx_stream_tx_config_t {
            var config = cyrinx_stream_tx_config_t()
            config.struct_size = CYRINX_STREAM_TX_CONFIG_V1_SIZE
            config.abi_version = CYRINX_STREAM_TX_CONFIG_ABI_VERSION
            config.max_queue_messages = maxQueueMessages
            config.prepared_slots = preparedSlots
            config.max_queue_bytes = maxQueueBytes
            config.lead_in_samples = leadInSamples
            config.gap_samples = gapSamples
            config.transition_gap_samples = transitionGapSamples
            config.tail_samples = tailSamples
            return config
        }
    }

    /// `CYRINX_STREAM_TX_EVENT_*`, passed through so a later C value survives.
    public struct EventKind: RawRepresentable, Sendable, Hashable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        /// The message was queued.
        public static let accepted = Self(rawValue: CYRINX_STREAM_TX_EVENT_ACCEPTED)
        /// Its first sample was handed to the output.
        public static let firstSample = Self(rawValue: CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE)
        /// Its last sample was handed to the output; the silence after it was not yet.
        public static let finalSample = Self(rawValue: CYRINX_STREAM_TX_EVENT_FINAL_SAMPLE)
        /// All of it, including the silence after it, was handed to the output.
        public static let completed = Self(rawValue: CYRINX_STREAM_TX_EVENT_COMPLETED)
        /// It ended early. The event says how much of it was handed to the output.
        public static let cancelled = Self(rawValue: CYRINX_STREAM_TX_EVENT_CANCELLED)
    }

    /// One `cyrinx_stream_tx_event_t`. Indices are positions on the transmitter's sample clock.
    public struct Event: Sendable, Equatable {
        public let kind: EventKind
        public let profileID: UInt32
        /// The handle `enqueue` returned.
        public let message: UInt64
        /// Event number, from 1, rising by one.
        public let sequence: UInt64
        /// Where it happened. What it marks depends on `kind`; see `cyrinx_stream_tx_event`.
        public let sampleIndex: UInt64
        /// First frame sample actually rendered; set for completed and cancelled messages.
        public let renderedFirst: UInt64
        /// Frame samples actually rendered; set for completed and cancelled messages.
        public let renderedCount: UInt64
        /// Length of one frame of the message's profile, in samples.
        public let frameSamples: UInt64
        /// `CYRINX_STREAM_TX_PRE_*`.
        public let preKind: UInt32
        /// Silence planned before the frame, in samples. Cancelling can cut it short.
        public let preSamples: UInt32
        /// Length of the sweep and the silence after it that open the frame. The symbols that follow
        /// include some for measuring the room, which are not counted here.
        public let preambleSamples: UInt32
        /// Silence planned after the frame, in samples.
        public let tailSamples: UInt32

        init(_ raw: cyrinx_stream_tx_event_t) {
            kind = EventKind(rawValue: raw.kind)
            profileID = raw.profile_id
            message = raw.message
            sequence = raw.sequence
            sampleIndex = raw.sample_index
            renderedFirst = raw.rendered_first
            renderedCount = raw.rendered_count
            frameSamples = raw.frame_samples
            preKind = raw.pre_kind
            preSamples = raw.pre_samples
            preambleSamples = raw.preamble_samples
            tailSamples = raw.tail_samples
        }
    }

    /// `cyrinx_stream_tx_snapshot_t`. Render-owned values may trail a render call in progress.
    public struct Snapshot: Sendable, Equatable {
        /// `CYRINX_STREAM_TX_RENDER_*`.
        public let renderState: UInt32
        /// Messages holding a queue slot, including finished ones whose events are unread.
        public let queuedMessages: UInt32
        /// Samples produced since the transmitter was created.
        public let samplesRendered: UInt64
        /// The message being rendered, including the silence before and after it, or 0.
        public let activeMessage: UInt64
        /// Payload bytes of unfinished messages.
        public let queuedBytes: UInt64
        public let messagesAccepted: UInt64
        public let messagesCompleted: UInt64
        public let messagesCancelled: UInt64
        /// Silence rendered because a waiting message had not been prepared in time.
        public let underrunSamples: UInt64
        /// Separate times that happened; calls that continue one count once.
        public let underrunEpisodes: UInt64
        /// Silence rendered with nothing queued.
        public let idleSamples: UInt64
        /// Memory allocated when the transmitter was created.
        public let contextBytes: UInt64
        /// Encoded frames held.
        public let preparedInUse: UInt32
        /// Events not yet read.
        public let eventsPending: UInt32
        public let eventCapacity: UInt32
        /// Length of the longest frame of any registered profile.
        public let maxFrameSamples: UInt32
        /// Largest payload one message can hold.
        public let maxPayloadBytes: UInt32

        init(_ raw: cyrinx_stream_tx_snapshot_t) {
            renderState = raw.render_state
            queuedMessages = raw.queued_messages
            samplesRendered = raw.samples_rendered
            activeMessage = raw.active_message
            queuedBytes = raw.queued_bytes
            messagesAccepted = raw.messages_accepted
            messagesCompleted = raw.messages_completed
            messagesCancelled = raw.messages_cancelled
            underrunSamples = raw.underrun_samples
            underrunEpisodes = raw.underrun_episodes
            idleSamples = raw.idle_samples
            contextBytes = raw.context_bytes
            preparedInUse = raw.prepared_in_use
            eventsPending = raw.events_pending
            eventCapacity = raw.event_capacity
            maxFrameSamples = raw.max_frame_samples
            maxPayloadBytes = raw.max_payload_bytes
        }
    }

    /// What `prepare()` did.
    public enum PrepareOutcome: Sendable, Equatable {
        /// A message's frame was encoded and handed to render.
        case prepared(message: UInt64)
        /// No accepted message awaits preparation (`CYRINX_STATUS_ERR_NOT_FOUND`).
        case nothingToPrepare
        /// Every prepared-frame slot is in use (`CYRINX_STATUS_ERR_BUSY`).
        case slotsFull
    }

    let context: OpaquePointer
    public let configuration: Configuration

    /// Creates the C transmitter. Throws when a configuration value is out of range or memory runs out.
    public init(configuration: Configuration = Configuration()) throws(StreamStatusError) {
        var raw = configuration.raw
        var created: OpaquePointer?
        try StreamStatusError.check(cyrinx_stream_tx_create(&raw, &created), "cyrinx_stream_tx_create")
        guard let created else {
            throw StreamStatusError(code: CYRINX_STATUS_ERR_INTERNAL, call: "cyrinx_stream_tx_create")
        }
        context = created
        self.configuration = configuration
    }

    deinit { cyrinx_stream_tx_destroy(context) }

    /// Accepts one message and returns its handle. The C context copies the payload; a payload
    /// shorter than the profile's capacity is zero-filled by the batch encoder, on any profile.
    /// A full queue throws code `CYRINX_STREAM_TX_STATUS_QUEUE_FULL` (`CYRINX_STATUS_ERR_BUSY`).
    public func enqueue(_ payload: [UInt8], profile: BatchPHY.Profile) throws(StreamStatusError) -> UInt64 {
        var raw = profile.raw
        var message: UInt64 = 0
        let status = payload.withUnsafeBufferPointer {
            cyrinx_stream_tx_enqueue(context, &raw, $0.baseAddress, $0.count, &message)
        }
        try StreamStatusError.check(status, "cyrinx_stream_tx_enqueue")
        return message
    }

    /// Encodes the oldest accepted message that is not yet prepared. Runs the batch encoder, so do not
    /// call it from an audio callback.
    public func prepare() throws(StreamStatusError) -> PrepareOutcome {
        var message: UInt64 = 0
        let status = cyrinx_stream_tx_prepare(context, &message)
        switch status {
        case CYRINX_STATUS_OK: return .prepared(message: message)
        case CYRINX_STATUS_ERR_NOT_FOUND: return .nothingToPrepare
        case CYRINX_STATUS_ERR_BUSY: return .slotsFull
        default: throw StreamStatusError(code: status, call: "cyrinx_stream_tx_prepare")
        }
    }

    /// Requests cancellation. A message that has not started is cancelled at once. One being rendered
    /// stops when the renderer next checks, and may finish first. The cancelled event says how many
    /// samples were handed to the output; sound the device already holds can still play. Throws for an
    /// unknown or finished message.
    public func cancel(_ message: UInt64) throws(StreamStatusError) {
        try StreamStatusError.check(cyrinx_stream_tx_cancel(context, message), "cyrinx_stream_tx_cancel")
    }

    /// Requests cancellation of every unfinished message; returns how many were affected.
    public func flush() throws(StreamStatusError) -> UInt32 {
        var cancelled: UInt32 = 0
        try StreamStatusError.check(cyrinx_stream_tx_flush(context, &cancelled), "cyrinx_stream_tx_flush")
        return cancelled
    }

    /// The oldest unread event, or nil when there is none.
    public func nextEvent() throws(StreamStatusError) -> Event? {
        var raw = cyrinx_stream_tx_event_t()
        raw.struct_size = CYRINX_STREAM_TX_EVENT_V1_SIZE
        raw.abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION
        let status = cyrinx_stream_tx_poll_event(context, &raw)
        if status == CYRINX_STATUS_ERR_NOT_FOUND { return nil }
        try StreamStatusError.check(status, "cyrinx_stream_tx_poll_event")
        return Event(raw)
    }

    /// Counters and sizes at this moment.
    public func snapshot() throws(StreamStatusError) -> Snapshot {
        var raw = cyrinx_stream_tx_snapshot_t()
        raw.struct_size = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE
        raw.abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION
        try StreamStatusError.check(cyrinx_stream_tx_snapshot(context, &raw), "cyrinx_stream_tx_snapshot")
        return Snapshot(raw)
    }

    /// Cancels everything at once. No render call may be in progress.
    public func reset() throws(StreamStatusError) {
        try StreamStatusError.check(cyrinx_stream_tx_reset(context), "cyrinx_stream_tx_reset")
    }

    /// The C render role: fills `buffer` with the next samples of the output stream. For offline
    /// use; a live adapter renders from its audio callback through the C function.
    public func render(into buffer: UnsafeMutableBufferPointer<Float>) throws(StreamStatusError) {
        guard let base = buffer.baseAddress else { return }
        try StreamStatusError.check(
            cyrinx_stream_tx_render(context, base, buffer.count), "cyrinx_stream_tx_render")
    }
}

/// Finds and decodes frames of one profile in a continuous stream of microphone samples. Experimental.
/// Wraps the C receiver `cyrinx_stream_rx.h`.
///
/// Push samples as they arrive, call `process`, then `drain` until it returns nil. `process` stops
/// early when the event queue is full; drain, then call it again.
///
/// The object is not `Sendable`. It plays the C context's worker role (process, drain,
/// snapshot) and, for offline use, the producer role (push, declare gap) on the same isolation
/// domain. A live audio adapter pushes from its callback through the C producer functions
/// directly. Every frame it delivers carries the payload, ordered block validity, selected
/// receiver and selection reason that `BatchPHY.decode` gives for that frame (docs/STREAM_RX.md).
public final class StreamReceiver {
    /// `cyrinx_stream_rx_config_t`. Zero selects the C default where the header says so.
    public struct Configuration: Sendable, Equatable {
        /// 1, or 2 interleaved with the primary channel first.
        public var channelCount: UInt32
        /// Undrained events held before `process` stops.
        public var maxQueuedEvents: UInt32
        /// Pushed sample frames held until `process` runs. What does not fit in the free part is lost
        /// and reported as a gap.
        public var ingressCapacityFrames: UInt64
        /// Sample frames kept for finding and decoding a frame.
        public var historyCapacityFrames: UInt64
        /// How closely the sound must match the start-of-frame sweep, above 0 and up to 1; 0 means
        /// 0.12. Lower accepts poorer matches and tries more false ones.
        public var detectionThreshold: Double

        public init(
            channelCount: UInt32 = 1, maxQueuedEvents: UInt32 = 0, ingressCapacityFrames: UInt64 = 0,
            historyCapacityFrames: UInt64 = 0, detectionThreshold: Double = 0
        ) {
            self.channelCount = channelCount
            self.maxQueuedEvents = maxQueuedEvents
            self.ingressCapacityFrames = ingressCapacityFrames
            self.historyCapacityFrames = historyCapacityFrames
            self.detectionThreshold = detectionThreshold
        }

        var raw: cyrinx_stream_rx_config_t {
            var config = cyrinx_stream_rx_config_t()
            config.struct_size = CYRINX_STREAM_RX_CONFIG_V1_SIZE
            config.abi_version = CYRINX_STREAM_RX_CONFIG_ABI_VERSION
            config.channel_count = channelCount
            config.max_queued_events = maxQueuedEvents
            config.ingress_capacity_frames = ingressCapacityFrames
            config.history_capacity_frames = historyCapacityFrames
            config.detection_threshold = detectionThreshold
            return config
        }
    }

    /// A frame that was found, decoded or not: check `status` (`CYRINX_STREAM_RX_EVENT_FRAME`). Sample
    /// indices are absolute.
    public struct Frame: Sendable, Equatable {
        /// `CYRINX_STATUS_OK`, or `CYRINX_STATUS_ERR_DECODE` when decoding failed. Even when OK, there
        /// may be no valid block.
        public let status: Int32
        public let profileID: UInt32
        /// Which microphones decoding used: 0 the first alone, 1 both combined
        /// (`CYRINX_BULK_DIVERSITY_*`).
        public let selectedReceiver: UInt32
        /// Why (`CYRINX_BULK_AUTO_REASON_*`).
        public let selectionReason: UInt32
        public let blocksTotal: UInt32
        /// Blocks whose checksum matched.
        public let blocksOK: UInt32
        /// How many times the receiver had been reset.
        public let generation: UInt32
        /// Event number within that generation, from 0.
        public let sequence: UInt64
        /// Where the frame began, estimated from its opening sweep.
        public let frameStartSample: UInt64
        /// One past where it ended, or where the sound was cut off.
        public let frameEndSample: UInt64
        /// The samples handed to the decoder. They include some around the frame when those were
        /// available.
        public let windowStartSample: UInt64
        /// One past the last sample handed to the decoder.
        public let windowEndSample: UInt64
        /// The whole frame's bytes, damaged blocks included: use only the blocks whose `blockValidity`
        /// is 1. Empty when decoding failed.
        public let payload: [UInt8]
        /// One byte per payload block in wire order; 1 is valid.
        public let blockValidity: [UInt8]
        /// Samples at or above 0.999 in magnitude in that window.
        public let clippingEvidence: UInt32
        /// Samples in that window that were not finite numbers.
        public let nonfiniteEvidence: UInt32
        /// Error vector magnitude as a fraction: the error on the pilot tones, whose values are known.
        /// Lower is cleaner, but after a failed decode it can be 0 and means nothing.
        public let evmRMS: Double
        /// Error on the pilot tones set aside for choosing between microphones, with the first microphone
        /// alone. It is infinite when they
        /// were not compared, as with one microphone.
        public let primaryHoldoutPilotRMS: Double
        /// Error on the same pilot tones with both microphones combined; also infinite when not compared.
        public let mrcHoldoutPilotRMS: Double
        /// SHA-256 digest of the settings of the profile used, 32 bytes.
        public let profileIdentitySHA256: [UInt8]
    }

    /// A discontinuity (`CYRINX_STREAM_RX_EVENT_GAP`): samples `[startSample, endSample)` are
    /// missing or invalid.
    public struct Gap: Sendable, Equatable {
        /// How many times the receiver had been reset.
        public let generation: UInt32
        /// Event number within that generation, from 0. Frames and gaps share the numbering.
        public let sequence: UInt64
        public let startSample: UInt64
        public let endSample: UInt64
        /// `CYRINX_STREAM_RX_GAP_*` bits.
        public let causes: UInt32
    }

    /// What `drain` returns.
    public enum Event: Sendable, Equatable {
        case frame(Frame)
        case gap(Gap)
    }

    /// `cyrinx_stream_rx_snapshot_t`.
    public struct Snapshot: Sendable, Equatable {
        /// `CYRINX_STREAM_RX_STATE_*`.
        public let acquisitionState: UInt32
        /// True from a gap until a frame that began after it is reported, even one that failed to
        /// decode.
        public let reacquiring: Bool
        public let channelCount: UInt32
        public let generation: UInt32
        /// Events not yet drained.
        public let queuedEvents: UInt32
        /// Forbidden work, such as allocation, seen in the calls an audio callback makes. Should be 0.
        public let realtimeViolations: UInt32
        /// Sample frames pushed so far, gaps included.
        public let producerPosition: UInt64
        /// Sample frames processed so far, gaps included.
        public let consumerPosition: UInt64
        /// Pushes that lost samples because the space for waiting samples was full.
        public let overflowEvents: UInt64
        /// Sample frames those pushes lost.
        public let overflowDroppedSamples: UInt64
        /// Calls to `declareGap` since the last reset, those with 0 missing frames included.
        public let declaredGaps: UInt64
        /// Sample frames those calls declared missing.
        public let declaredGapSamples: UInt64
        /// Frame events queued since the last reset, including frames that failed to decode.
        public let framesDelivered: UInt64
        /// Possible frames given up before they could be decoded, usually because of a gap.
        public let framesAbandoned: UInt64
        public let ingressCapacityFrames: UInt64
        /// Most sample frames ever waiting for `process`.
        public let ingressHighWaterFrames: UInt64
        public let historyCapacityFrames: UInt64
        /// Most sample frames kept at once since the last reset, for finding and decoding a frame.
        public let historyHighWaterFrames: UInt64
        /// Most events waiting for `drain` at once since the last reset.
        public let eventQueueHighWater: UInt64
        /// Memory allocated when the receiver was created.
        public let contextBytes: UInt64
        public let detectionThreshold: Double
        /// Calls to `process` that stopped because the event queue was full.
        public let processBlocked: UInt64
        /// Chirps inside a just-delivered frame that were not delivered because a trial decode
        /// found no valid block.
        public let suppressedCandidates: UInt64

        init(_ raw: cyrinx_stream_rx_snapshot_t) {
            acquisitionState = raw.acquisition_state
            reacquiring = raw.reacquiring != 0
            channelCount = raw.channel_count
            generation = raw.generation
            queuedEvents = raw.queued_events
            realtimeViolations = raw.realtime_violations
            producerPosition = raw.producer_position
            consumerPosition = raw.consumer_position
            overflowEvents = raw.overflow_events
            overflowDroppedSamples = raw.overflow_dropped_samples
            declaredGaps = raw.declared_gaps
            declaredGapSamples = raw.declared_gap_samples
            framesDelivered = raw.frames_delivered
            framesAbandoned = raw.frames_abandoned
            ingressCapacityFrames = raw.ingress_capacity_frames
            ingressHighWaterFrames = raw.ingress_high_water_frames
            historyCapacityFrames = raw.history_capacity_frames
            historyHighWaterFrames = raw.history_high_water_frames
            eventQueueHighWater = raw.event_queue_high_water
            contextBytes = raw.context_bytes
            detectionThreshold = raw.detection_threshold
            processBlocked = raw.process_blocked
            suppressedCandidates = raw.suppressed_candidates
        }
    }

    /// Whether a producer call stored everything it was given.
    public enum PushOutcome: Sendable, Equatable {
        case stored
        /// `CYRINX_STATUS_ERR_BUSY`: the ring was full (push) or the gap merged into a pending
        /// one (declare gap). The receiver records the exact range.
        case overflowed
    }

    /// What `process()` did.
    public enum ProcessOutcome: Sendable, Equatable {
        /// Everything available was processed. Samples that earlier pushes lost are reported as gaps.
        case consumedAll
        /// `CYRINX_STATUS_ERR_BUSY`: the event queue is full; drain, then process again.
        case eventQueueFull
    }

    let context: OpaquePointer
    public let profile: BatchPHY.Profile
    public let configuration: Configuration
    private var payloadBuffer: [UInt8]
    private var validityBuffer: [UInt8]

    /// Creates a receiver for one profile. Throws when a value is out of range or memory runs out.
    public init(profile: BatchPHY.Profile, configuration: Configuration = Configuration())
        throws(StreamStatusError)
    {
        var raw = profile.raw
        var config = configuration.raw
        var created: OpaquePointer?
        try StreamStatusError.check(
            cyrinx_stream_rx_create(&raw, &config, nil, &created), "cyrinx_stream_rx_create")
        guard let created else {
            throw StreamStatusError(code: CYRINX_STATUS_ERR_INTERNAL, call: "cyrinx_stream_rx_create")
        }
        context = created
        self.profile = profile
        self.configuration = configuration
        payloadBuffer = [UInt8](repeating: 0, count: profile.payloadByteCount)
        validityBuffer = [UInt8](repeating: 0, count: Int(profile.blockCount))
    }

    deinit { cyrinx_stream_rx_destroy(context) }

    /// Bytes the C context allocates for this profile and configuration.
    public static func requiredBytes(profile: BatchPHY.Profile, configuration: Configuration)
        throws(StreamStatusError) -> UInt64
    {
        var raw = profile.raw
        var config = configuration.raw
        var bytes: UInt64 = 0
        try StreamStatusError.check(
            cyrinx_stream_rx_required_bytes(&raw, &config, &bytes), "cyrinx_stream_rx_required_bytes")
        return bytes
    }

    /// Producer role: copies interleaved sample frames (`channelCount` floats each).
    public func push(interleaved samples: UnsafeBufferPointer<Float>) throws(StreamStatusError) -> PushOutcome
    {
        let channels = Int(configuration.channelCount)
        precondition(samples.count % channels == 0, "push needs whole sample frames")
        let status = cyrinx_stream_rx_push(context, samples.baseAddress, samples.count / channels)
        if status == CYRINX_STATUS_ERR_BUSY { return .overflowed }
        try StreamStatusError.check(status, "cyrinx_stream_rx_push")
        return .stored
    }

    /// Producer role: declares `missingFrames` lost sample frames before the next push.
    public func declareGap(missingFrames: UInt64) throws(StreamStatusError) -> PushOutcome {
        let status = cyrinx_stream_rx_declare_gap(context, missingFrames)
        if status == CYRINX_STATUS_ERR_BUSY { return .overflowed }
        try StreamStatusError.check(status, "cyrinx_stream_rx_declare_gap")
        return .stored
    }

    /// Worker role: consumes pushed samples, decodes complete frames, and queues events.
    public func process() throws(StreamStatusError) -> ProcessOutcome {
        let status = cyrinx_stream_rx_process(context)
        if status == CYRINX_STATUS_ERR_BUSY { return .eventQueueFull }
        try StreamStatusError.check(status, "cyrinx_stream_rx_process")
        return .consumedAll
    }

    /// Worker role: the oldest queued event, or nil when the queue is empty.
    public func drain() throws(StreamStatusError) -> Event? {
        var raw = cyrinx_stream_rx_event_t()
        while true {
            raw = cyrinx_stream_rx_event_t()
            raw.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE
            raw.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION
            let status = payloadBuffer.withUnsafeMutableBufferPointer { payload in
                validityBuffer.withUnsafeMutableBufferPointer { mask in
                    cyrinx_stream_rx_drain(
                        context, &raw, payload.baseAddress, payload.count, mask.baseAddress, mask.count)
                }
            }
            if status == CYRINX_STATUS_ERR_NOT_FOUND { return nil }
            if status == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL {
                // The event stays queued and reports the sizes it needs.
                let needPayload = Int(raw.payload_bytes)
                let needMask = Int(raw.blocks_total)
                guard needPayload > payloadBuffer.count || needMask > validityBuffer.count else {
                    throw StreamStatusError(code: status, call: "cyrinx_stream_rx_drain")
                }
                payloadBuffer = [UInt8](repeating: 0, count: max(needPayload, payloadBuffer.count))
                validityBuffer = [UInt8](repeating: 0, count: max(needMask, validityBuffer.count))
                continue
            }
            try StreamStatusError.check(status, "cyrinx_stream_rx_drain")
            break
        }
        if raw.kind == CYRINX_STREAM_RX_EVENT_GAP {
            return .gap(
                Gap(
                    generation: raw.generation, sequence: raw.sequence, startSample: raw.gap_start_sample,
                    endSample: raw.gap_end_sample, causes: raw.gap_causes))
        }
        return .frame(
            Frame(
                status: raw.status, profileID: raw.profile_id, selectedReceiver: raw.selected_receiver,
                selectionReason: raw.selection_reason, blocksTotal: raw.blocks_total, blocksOK: raw.blocks_ok,
                generation: raw.generation, sequence: raw.sequence, frameStartSample: raw.frame_start_sample,
                frameEndSample: raw.frame_end_sample, windowStartSample: raw.window_start_sample,
                windowEndSample: raw.window_end_sample,
                payload: Array(payloadBuffer.prefix(Int(raw.payload_bytes))),
                blockValidity: Array(validityBuffer.prefix(Int(raw.blocks_total))),
                clippingEvidence: raw.clipping_evidence, nonfiniteEvidence: raw.nonfinite_evidence,
                evmRMS: raw.evm_rms, primaryHoldoutPilotRMS: raw.primary_holdout_pilot_rms,
                mrcHoldoutPilotRMS: raw.mrc_holdout_pilot_rms,
                profileIdentitySHA256: withUnsafeBytes(of: raw.profile_identity_sha256) { Array($0) }))
    }

    /// Counters and sizes at this moment.
    public func snapshot() throws(StreamStatusError) -> Snapshot {
        var raw = cyrinx_stream_rx_snapshot_t()
        raw.struct_size = CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE
        raw.abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION
        try StreamStatusError.check(cyrinx_stream_rx_snapshot(context, &raw), "cyrinx_stream_rx_snapshot")
        return Snapshot(raw)
    }

    /// Back to the post-create state with the generation incremented. Exclusive: no producer
    /// call may be in progress.
    public func reset() throws(StreamStatusError) {
        try StreamStatusError.check(cyrinx_stream_rx_reset(context), "cyrinx_stream_rx_reset")
    }
}
