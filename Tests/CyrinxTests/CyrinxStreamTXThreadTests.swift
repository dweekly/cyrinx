import CCyrinx
import CRealtimeProbe
import Foundation
import Testing

/// A producer and a renderer on separate threads (C3-10). ./scripts/test-sanitizers.sh runs this
/// under ThreadSanitizer with the rest of the suite.
@Suite struct CyrinxStreamTXThreadTests {
    static let pads = StreamTX.Pads()

    /// Shared between the test's control thread and its render thread; the lock is in the
    /// harness only, never in the library.
    final class RenderThreadState: @unchecked Sendable {
        let lock = NSLock()
        private var stop = false
        /// nil: render freely. Otherwise the samples render may still produce before it waits.
        private var budget: Int?
        /// Samples granted, metered or not, whose render call has not returned yet.
        private var inFlight = 0
        var chunks: [(start: Int, samples: [Float])] = []
        var allocations: UInt64 = 0
        var probeFailures = 0
        var rendered = 0

        func requestStop() {
            lock.lock()
            stop = true
            lock.unlock()
        }

        var stopRequested: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stop
        }

        /// Limit render to `samples` more samples (nil lifts the limit).
        func setBudget(_ samples: Int?) {
            lock.lock()
            budget = samples
            lock.unlock()
        }

        /// How many of `wanted` samples render may produce now, taken from the budget.
        func take(_ wanted: Int) -> Int {
            lock.lock()
            defer { lock.unlock() }
            guard let left = budget else {
                inFlight += wanted
                return wanted
            }
            let granted = min(wanted, left)
            budget = left - granted
            inFlight += granted
            return granted
        }

        /// Called after the render call for a `take` returns.
        func rendered(_ samples: Int) {
            lock.lock()
            inFlight -= min(samples, inFlight)
            lock.unlock()
        }

        /// Start metering with an empty budget, then wait until every grant made before it,
        /// metered or not, has been rendered (its call has returned), or the stop is requested.
        func meterAndDrain() {
            setBudget(0)
            while !stopRequested {
                lock.lock()
                let drained = inFlight == 0
                lock.unlock()
                if drained { return }
                usleep(20)
            }
        }

        /// Grant `samples` and wait until render has rendered them (the calls have returned), or
        /// the stop is requested.
        func grantAndWait(_ samples: Int) {
            setBudget(samples)
            while !stopRequested {
                lock.lock()
                let used = budget == 0 && inFlight == 0
                lock.unlock()
                if used { return }
                usleep(20)
            }
        }
    }

    /// The render thread: irregular buffer sizes, each call inside a probe window, keeping only
    /// chunks that are not entirely silent.
    static func renderLoop(_ box: ContextBox, _ state: RenderThreadState, seed: UInt64) {
        let sizes = StreamTX.randomSizes(seed: seed, maximum: 1_024)
        var buffer = [Float](repeating: 0, count: 1_024)
        var position = 0
        while !state.stopRequested {
            let size = state.take(sizes())
            buffer.withUnsafeMutableBufferPointer { pointer in
                if cyrinx_rt_probe_begin() != 0 { state.probeFailures += 1 }
                _ = cyrinx_stream_tx_render(box.tx, pointer.baseAddress!, size)
                var allocations: UInt64 = 0
                var deallocations: UInt64 = 0
                if cyrinx_rt_probe_end(&allocations, &deallocations) != 0 { state.probeFailures += 1 }
                state.allocations += allocations + deallocations
            }
            state.rendered(size)
            // Bit patterns, not values: a frame can hold -0.0, which a value test would call silence.
            if buffer[0..<size].contains(where: { $0.bitPattern != 0 }) {
                state.chunks.append((position, Array(buffer[0..<size])))
            }
            position += size
            if size == 0 { usleep(10) }
            // Pace the thread a little, as an audio callback would be, so cancellations land
            // while frames are being rendered.
            usleep(20)
        }
        state.rendered = position
    }

    /// The rendered samples in `range`, with silent chunks filled in.
    static func extract(_ chunks: [(start: Int, samples: [Float])], _ range: Range<Int>) -> [Float] {
        var result = [Float](repeating: 0, count: range.count)
        var low = 0
        var high = chunks.count
        while low < high {
            let mid = (low + high) / 2
            if chunks[mid].start + chunks[mid].samples.count <= range.lowerBound {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var index = low
        while index < chunks.count, chunks[index].start < range.upperBound {
            let chunk = chunks[index]
            for (offset, sample) in chunk.samples.enumerated() where range.contains(chunk.start + offset) {
                result[chunk.start + offset - range.lowerBound] = sample
            }
            index += 1
        }
        return result
    }

    struct ProducerRun {
        var events: [cyrinx_stream_tx_event_t] = []
        var handles: [UInt64: Int] = [:]
        var terminal = 0
        var targetCancelled = false
        /// Handles the producer asked to cancel.
        var cancelRequested: Set<UInt64> = []
        /// The status the target's cancellation request returned.
        var targetCancelStatus: cyrinx_abi_status_t?
    }

    /// The message cancelled part-way through its frame on purpose.
    static let target = 5

    static func threadMessages(_ count: Int) throws -> [StreamTX.Message] {
        try (0..<count).map { index in
            let id = UInt32(index % 10 + 1)
            let profile = try StreamTX.profile(id)
            let length = id <= 5 ? try StreamTX.capacity(profile) : 1 + index * 37
            return StreamTX.Message(profile: profile, payload: C3V2.varied(length, seed: UInt32(index)))
        }
    }

    static func isTerminal(_ kind: UInt32) -> Bool {
        kind == CYRINX_STREAM_TX_EVENT_COMPLETED || kind == CYRINX_STREAM_TX_EVENT_CANCELLED
    }

    /// The control thread: enqueue when there is room, prepare, read events, and cancel every
    /// sixth message as soon as its first sample is reported. For the target message, render
    /// is held to 1,024 samples at a time from its acceptance on, so the cancellation sent on
    /// its first-sample event lands with at most 1,024 frame samples rendered: always part-way
    /// through its frame, which is far longer.
    static func produce(
        _ messages: [StreamTX.Message], _ context: StreamTX.Context, _ state: RenderThreadState
    ) throws -> ProducerRun {
        var run = ProducerRun()
        var next = 0
        let deadline = Date().addingTimeInterval(300)
        while run.terminal < messages.count, Date() < deadline {
            if next < messages.count, case let result = context.enqueue(messages[next]),
                result.status == CYRINX_STATUS_OK
            {
                run.handles[result.handle] = next
                // Meter render from here on, and let any unmetered call already under way
                // return before the target can be prepared.
                if next == target { state.meterAndDrain() }
                next += 1
            }
            try context.prepareAvailable()
            if next > target, !run.targetCancelled { state.grantAndWait(1_024) }
            for event in context.events() {
                run.events.append(event)
                let index = run.handles[event.message] ?? 0
                if event.kind == CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE, index % 6 == 5 {
                    // Only an accepted request may account for a cancellation.
                    let status = cyrinx_stream_tx_cancel(context.tx, event.message)
                    if status == CYRINX_STATUS_OK { run.cancelRequested.insert(event.message) }
                    if index == target {
                        run.targetCancelStatus = status
                        run.targetCancelled = true
                        state.setBudget(nil)
                    }
                }
                run.terminal += isTerminal(event.kind) ? 1 : 0
            }
        }
        return run
    }

    /// Check each terminal event's frame range against the batch frame; returns the ranges.
    static func checkFrames(
        _ run: ProducerRun, _ messages: [StreamTX.Message], _ state: RenderThreadState
    ) throws -> [Range<Int>] {
        let cache = StreamTX.FrameCache()
        var frames: [Range<Int>] = []
        for event in run.events where isTerminal(event.kind) {
            let frame = try cache.frame(messages[try #require(run.handles[event.message])])
            let first = Int(event.rendered_first)
            let rendered = Int(event.rendered_count)
            if event.kind == CYRINX_STREAM_TX_EVENT_COMPLETED {
                #expect(rendered == frame.count)
                #expect(Int(event.sample_index) == first + frame.count + Self.pads.tail)
            }
            #expect(Int(event.sample_index) <= state.rendered)
            guard rendered > 0 else { continue }
            frames.append(first..<(first + rendered))
            let got = Self.extract(state.chunks, first..<(first + rendered))
            #expect(
                StreamTX.firstDifference(got, Array(frame[0..<rendered])) == nil, "message \(event.message)")
            let pre = Int(event.pre_samples)
            #expect(Self.extract(state.chunks, (first - pre)..<first).allSatisfy { $0.bitPattern == 0 })
        }
        return frames.sorted { $0.lowerBound < $1.lowerBound }
    }

    /// Nonzero rendered samples that lie outside every reported frame.
    static func samplesOutside(_ frames: [Range<Int>], _ state: RenderThreadState) -> Int {
        var outside = 0
        for chunk in state.chunks {
            for (offset, sample) in chunk.samples.enumerated() where sample.bitPattern != 0 {
                let position = chunk.start + offset
                if !frames.contains(where: { $0.contains(position) }) { outside += 1 }
            }
        }
        return outside
    }

    /// A producer and a renderer on separate threads, with mid-render cancellations. Timing
    /// decides where each frame lands, so the check is against the events: each reported frame
    /// range holds exactly the batch frame (or its exact rendered prefix when cancelled), and
    /// every sample outside the reported frames is silence.
    @Test func producerAndRendererOnTwoThreads() throws {
        let messages = try Self.threadMessages(24)
        let context = try StreamTX.Context(StreamTX.config(messages: 4, prepared: 2, bytes: 1 << 20))
        let box = ContextBox(context.tx)
        let state = RenderThreadState()
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            Self.renderLoop(box, state, seed: 0x2_7EAD)
            finished.signal()
        }
        thread.start()
        // Stop and join the render thread before anything can end the test, so it never
        // outlives the context it renders from.
        let outcome = Result { try Self.produce(messages, context, state) }
        state.requestStop()
        finished.wait()
        let run = try outcome.get()
        #expect(run.terminal == messages.count, "only \(run.terminal) of \(messages.count) messages finished")
        #expect(state.allocations == 0 && state.probeFailures == 0)
        // Every message ends once; only the ones the producer cancelled may end cancelled.
        for (handle, index) in run.handles {
            let ends = run.events.filter { $0.message == handle && Self.isTerminal($0.kind) }
            #expect(ends.count == 1, "message \(index) ended \(ends.count) times")
            if !run.cancelRequested.contains(handle) {
                #expect(
                    ends.first?.kind == CYRINX_STREAM_TX_EVENT_COMPLETED,
                    "message \(index) ended without completing and was not cancelled")
            }
        }

        let frames = try Self.checkFrames(run, messages, state)
        for (earlier, later) in zip(frames, frames.dropFirst()) {
            #expect(earlier.upperBound <= later.lowerBound)
        }
        let outside = Self.samplesOutside(frames, state)
        #expect(outside == 0, "\(outside) nonzero samples outside every reported frame")
        let cut = run.events.filter { $0.kind == CYRINX_STREAM_TX_EVENT_CANCELLED && $0.rendered_count > 0 }
        let targetHandle = try #require(run.handles.first { $0.value == Self.target }?.key)
        let targetEnd = try #require(
            run.events.first { $0.message == targetHandle && Self.isTerminal($0.kind) })
        #expect(
            run.targetCancelStatus == CYRINX_STATUS_OK && targetEnd.kind == CYRINX_STREAM_TX_EVENT_CANCELLED)
        #expect(targetEnd.rendered_count > 0 && targetEnd.rendered_count < targetEnd.frame_samples)
        #expect(targetEnd.rendered_count <= 1_024)
        print(
            "two-thread run: \(messages.count) messages, \(cut.count) cut mid-render, "
                + "\(state.rendered) samples"
        )
        let accepted = run.events.filter { $0.kind == CYRINX_STREAM_TX_EVENT_ACCEPTED }
        #expect(accepted.count == messages.count)
        for event in run.events where event.kind == CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE {
            let acceptance = try #require(accepted.first { $0.message == event.message })
            #expect(acceptance.sample_index < event.sample_index)
        }
    }
}

extension CyrinxStreamTXThreadTests {
    /// The transmitter handle, passed to the render thread.
    final class ContextBox: @unchecked Sendable {
        let tx: OpaquePointer
        init(_ tx: OpaquePointer) { self.tx = tx }
    }
}
