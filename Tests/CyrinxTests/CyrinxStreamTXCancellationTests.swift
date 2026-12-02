import CCyrinx
import Testing

/// Cancellation before preparation, before the first rendered sample, during render and after
/// completion; flush and reset after a partial render; underrun; and destruction with queued
/// work (C3-10, gate spec "Queue, cancellation, and underrun semantics").
@Suite struct CyrinxStreamTXCancellationTests {
    static let pads = StreamTX.Pads()

    static func message(seed: UInt32 = 1, length: Int = 257, id: UInt32 = 8) throws -> StreamTX.Message {
        try CyrinxStreamTXQueueTests.message(seed: seed, length: length, id: id)
    }

    @Test func cancellationBeforePrepareAndBeforeFirstRender() throws {
        let context = try StreamTX.Context(StreamTX.config(messages: 4, prepared: 2))
        _ = try context.render(100) { 100 }
        let unprepared = try context.enqueueOrThrow(try Self.message(seed: 1))
        #expect(cyrinx_stream_tx_cancel(context.tx, unprepared) == CYRINX_STATUS_OK)
        var prepared: UInt64 = 0
        #expect(cyrinx_stream_tx_prepare(context.tx, &prepared) == CYRINX_STATUS_ERR_NOT_FOUND)

        let ready = try context.enqueueOrThrow(try Self.message(seed: 2))
        #expect(cyrinx_stream_tx_prepare(context.tx, &prepared) == CYRINX_STATUS_OK && prepared == ready)
        #expect(context.snapshot().prepared_in_use == 1)
        #expect(cyrinx_stream_tx_cancel(context.tx, ready) == CYRINX_STATUS_OK)
        #expect(context.snapshot().prepared_in_use == 0)
        #expect(cyrinx_stream_tx_cancel(context.tx, ready) == CYRINX_STATUS_ERR_STATE)

        let output = try context.render(5_000) { 512 }
        #expect(output.allSatisfy { $0 == 0 })
        let events = context.events()
        for handle in [unprepared, ready] {
            let cancelled = try #require(
                StreamTX.byKind(events, message: handle)[CYRINX_STREAM_TX_EVENT_CANCELLED])
            #expect(cancelled.sample_index == 100 && cancelled.rendered_count == 0)
            #expect(cancelled.pre_kind == CYRINX_STREAM_TX_PRE_NONE)
            #expect(StreamTX.byKind(events, message: handle)[CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE] == nil)
        }
        let snapshot = context.snapshot()
        #expect(
            snapshot.messages_cancelled == 2 && snapshot.queued_messages == 0 && snapshot.queued_bytes == 0)
        #expect(snapshot.idle_samples == 5_100 && snapshot.underrun_samples == 0)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }

    @Test func cancellationAfterCompletionIsRefusedAndUnknownHandlesAreNotFound() throws {
        let context = try StreamTX.Context(StreamTX.config())
        let message = try Self.message()
        let handle = try context.enqueueOrThrow(message)
        let frame = try StreamTX.FrameCache().frame(message).count
        _ = try context.render(Self.pads.lead + frame + Self.pads.tail) { 3_000 }
        #expect(cyrinx_stream_tx_cancel(context.tx, handle) == CYRINX_STATUS_ERR_STATE)
        let events = StreamTX.byKind(context.events(), message: handle)
        #expect(
            events[CYRINX_STREAM_TX_EVENT_COMPLETED] != nil && events[CYRINX_STREAM_TX_EVENT_CANCELLED] == nil
        )
        #expect(cyrinx_stream_tx_cancel(context.tx, handle) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_stream_tx_cancel(context.tx, 0) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_stream_tx_cancel(context.tx, 999) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }

    /// Positions to stop at, relative to a lead-in of 480, a frame and a tail: inside the lead-in,
    /// at the first frame sample, inside the chirp, mid-frame, at the final frame sample, inside
    /// the tail.
    static let stops = ["lead", "first", "chirp", "middle", "final", "tail"]

    static func stopPosition(_ name: String, frame: Int) -> Int {
        switch name {
        case "lead": return 200
        case "first": return pads.lead + 1
        case "chirp": return pads.lead + 1_000
        case "middle": return pads.lead + frame / 2
        case "final": return pads.lead + frame
        default: return pads.lead + frame + 100
        }
    }

    /// The exact frame samples rendered by position `stop`.
    static func renderedFrame(stop: Int, frame: Int) -> Int {
        min(max(stop - pads.lead, 0), frame)
    }

    /// Cancel the active message after `stop` samples; the cut takes effect at the next render
    /// call, keeps every sample already rendered and reports exactly those.
    @Test(arguments: stops)
    func cancellationDuringRenderReportsTheExactRenderedRange(stopName: String) throws {
        let cache = StreamTX.FrameCache()
        let first = try Self.message(seed: 1)
        let second = try Self.message(seed: 2, length: 300, id: 9)
        let frame = try cache.frame(first).count
        let stop = Self.stopPosition(stopName, frame: frame)
        let context = try StreamTX.Context(StreamTX.config())
        let handle = try context.enqueueOrThrow(first)
        var output = try context.render(stop) { 777 }
        #expect(cyrinx_stream_tx_cancel(context.tx, handle) == CYRINX_STATUS_OK)
        #expect(cyrinx_stream_tx_cancel(context.tx, handle) == CYRINX_STATUS_OK)
        _ = try context.enqueueOrThrow(second)
        let after = Self.pads.lead + (try cache.frame(second).count) + Self.pads.tail
        output += try context.render(after + 50) { 333 }

        let reference = try StreamTX.reference([first], pads: Self.pads, cache: cache)
        let next = try StreamTX.reference([second], pads: Self.pads, cache: cache)
        let expected = Array(reference[0..<stop]) + next + [Float](repeating: 0, count: 50)
        #expect(StreamTX.firstDifference(output, expected) == nil)

        let events = context.events()
        let mine = StreamTX.byKind(events, message: handle)
        let cancelled = try #require(mine[CYRINX_STREAM_TX_EVENT_CANCELLED])
        let rendered = Self.renderedFrame(stop: stop, frame: frame)
        #expect(cancelled.sample_index == UInt64(stop))
        #expect(cancelled.rendered_count == UInt64(rendered))
        #expect(cancelled.rendered_first == (rendered > 0 ? UInt64(Self.pads.lead) : 0))
        #expect((mine[CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE] != nil) == (rendered > 0))
        #expect((mine[CYRINX_STREAM_TX_EVENT_FINAL_SAMPLE] != nil) == (rendered == frame))
        #expect(mine[CYRINX_STREAM_TX_EVENT_COMPLETED] == nil)
        #expect(events.filter { $0.kind == CYRINX_STREAM_TX_EVENT_CANCELLED }.count == 1)
        let follower = StreamTX.byKind(events, message: handle + 1)[CYRINX_STREAM_TX_EVENT_COMPLETED]
        #expect(follower?.pre_kind == CYRINX_STREAM_TX_PRE_LEAD_IN)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }

    /// A cancellation restarts the stream even after an earlier frame completed: a profile-8
    /// frame completes, the next profile-8 frame is cut mid-render, and the profile-9 follower,
    /// rendered with no idle sample in between, gets the lead-in, not a transition gap.
    @Test func cancellationAfterACompletedFrameRestartsWithALeadIn() throws {
        let cache = StreamTX.FrameCache()
        let done = try Self.message(seed: 1)
        let cut = try Self.message(seed: 2)
        let follower = try Self.message(seed: 3, length: 300, id: 9)
        let doneFrame = try cache.frame(done).count
        let cutStart = Self.pads.lead + doneFrame + Self.pads.tail + Self.pads.gap
        let stop = cutStart + (try cache.frame(cut).count) / 2
        let context = try StreamTX.Context(StreamTX.config())
        _ = try context.enqueueOrThrow(done)
        let handle = try context.enqueueOrThrow(cut)
        var output = try context.render(stop) { 777 }
        #expect(cyrinx_stream_tx_cancel(context.tx, handle) == CYRINX_STATUS_OK)
        let followerHandle = try context.enqueueOrThrow(follower)
        let next = try StreamTX.reference([follower], pads: Self.pads, cache: cache)
        output += try context.render(next.count) { 333 }

        let reference = try StreamTX.reference([done, cut], pads: Self.pads, cache: cache)
        #expect(StreamTX.firstDifference(output, Array(reference[0..<stop]) + next) == nil)
        let events = context.events()
        let cancelled = try #require(
            StreamTX.byKind(events, message: handle)[CYRINX_STREAM_TX_EVENT_CANCELLED])
        #expect(cancelled.rendered_first == UInt64(cutStart) && cancelled.sample_index == UInt64(stop))
        let completed = try #require(
            StreamTX.byKind(events, message: followerHandle)[CYRINX_STREAM_TX_EVENT_COMPLETED])
        #expect(
            completed.pre_kind == CYRINX_STREAM_TX_PRE_LEAD_IN
                && completed.pre_samples == UInt32(Self.pads.lead))
        #expect(context.snapshot().underrun_samples == 0)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }

    /// Flush or reset after a partial render: what was rendered stays, the rest is silence, and
    /// the next message starts from idle with its lead-in.
    @Test(arguments: stops, ["flush", "reset"])
    func flushAndResetAfterPartialRender(stopName: String, operation: String) throws {
        let cache = StreamTX.FrameCache()
        let first = try Self.message(seed: 1)
        let queued = try Self.message(seed: 2)
        let later = try Self.message(seed: 3, length: 1, id: 6)
        let frame = try cache.frame(first).count
        let stop = Self.stopPosition(stopName, frame: frame)
        let context = try StreamTX.Context(StreamTX.config())
        let handle = try context.enqueueOrThrow(first)
        let queuedHandle = try context.enqueueOrThrow(queued)
        var output = try context.render(stop) { 1_001 }
        if operation == "flush" {
            var count: UInt32 = 0
            #expect(cyrinx_stream_tx_flush(context.tx, &count) == CYRINX_STATUS_OK)
            #expect(count == 2)
        } else {
            #expect(cyrinx_stream_tx_reset(context.tx) == CYRINX_STATUS_OK)
            // Reset finishes its work before it returns; flush may leave it to the next render.
            let reset = context.snapshot()
            #expect(reset.render_state == CYRINX_STREAM_TX_RENDER_IDLE && reset.active_message == 0)
            #expect(reset.prepared_in_use == 0 && reset.messages_cancelled == 2)
        }
        output += try context.render(5_000) { 64 }
        _ = try context.enqueueOrThrow(later)
        let next = try StreamTX.reference([later], pads: Self.pads, cache: cache)
        output += try context.render(next.count) { 2_000 }

        let reference = try StreamTX.reference([first], pads: Self.pads, cache: cache)
        let expected = Array(reference[0..<stop]) + [Float](repeating: 0, count: 5_000) + next
        #expect(StreamTX.firstDifference(output, expected) == nil)

        let events = context.events()
        let cancelled = try #require(
            StreamTX.byKind(events, message: handle)[CYRINX_STREAM_TX_EVENT_CANCELLED])
        #expect(cancelled.sample_index == UInt64(stop))
        #expect(cancelled.rendered_count == UInt64(Self.renderedFrame(stop: stop, frame: frame)))
        let other = try #require(
            StreamTX.byKind(events, message: queuedHandle)[CYRINX_STREAM_TX_EVENT_CANCELLED])
        #expect(other.rendered_count == 0 && other.sample_index == UInt64(stop))
        let snapshot = context.snapshot()
        #expect(snapshot.messages_cancelled == 2 && snapshot.messages_completed == 1)
        #expect(snapshot.queued_messages == 0 && snapshot.prepared_in_use == 0 && snapshot.queued_bytes == 0)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }

    /// An accepted message that is not yet prepared when render reaches it: silence, counted as
    /// underrun, then the message's full pre-frame silence; nothing stale is replayed.
    @Test func underrunRendersCountedSilence() throws {
        let cache = StreamTX.FrameCache()
        let first = try Self.message(seed: 1)
        let second = try Self.message(seed: 2, length: 40, id: 10)
        let context = try StreamTX.Context(StreamTX.config())
        _ = try context.enqueueOrThrow(first)
        var prepared: UInt64 = 0
        #expect(cyrinx_stream_tx_prepare(context.tx, &prepared) == CYRINX_STATUS_OK)
        _ = try context.enqueueOrThrow(second)
        let firstSpan = Self.pads.lead + (try cache.frame(first).count) + Self.pads.tail
        var output = [Float](repeating: .nan, count: firstSpan + 1_234)
        var statuses: [cyrinx_abi_status_t] = []
        output.withUnsafeMutableBufferPointer { buffer in
            var done = 0
            while done < buffer.count {
                let size = min(500, buffer.count - done)
                statuses.append(context.render(into: buffer.baseAddress! + done, count: size))
                done += size
            }
        }
        #expect(statuses.allSatisfy { $0 == CYRINX_STATUS_OK }, "render statuses \(statuses)")
        var snapshot = context.snapshot()
        #expect(snapshot.underrun_samples == 1_234 && snapshot.underrun_episodes == 1)
        #expect(snapshot.render_state == CYRINX_STREAM_TX_RENDER_UNDERRUN)
        let secondSpan = Self.pads.transition + (try cache.frame(second).count) + Self.pads.tail
        output += try context.render(secondSpan) { 4_096 }
        let reference = try StreamTX.reference([first, second], pads: Self.pads, cache: cache)
        let expected =
            Array(reference[0..<firstSpan]) + [Float](repeating: 0, count: 1_234)
            + Array(reference[firstSpan...])
        #expect(StreamTX.firstDifference(output, expected) == nil)
        snapshot = context.snapshot()
        #expect(snapshot.underrun_samples == 1_234 && snapshot.idle_samples == 0)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }

    @Test func destroyWithQueuedAndActiveWork() throws {
        var config = StreamTX.config(messages: 4, prepared: 2)
        var created: OpaquePointer?
        #expect(cyrinx_stream_tx_create(&config, &created) == CYRINX_STATUS_OK)
        let tx = try #require(created)
        var profile = try StreamTX.profile(7)
        let payload = C3V2.varied(500, seed: 5)
        var handle: UInt64 = 0
        for _ in 0..<4 {
            #expect(
                cyrinx_stream_tx_enqueue(tx, &profile, payload, payload.count, &handle) == CYRINX_STATUS_OK)
        }
        #expect(cyrinx_stream_tx_prepare(tx, nil) == CYRINX_STATUS_OK)
        #expect(cyrinx_stream_tx_prepare(tx, nil) == CYRINX_STATUS_OK)
        #expect(cyrinx_stream_tx_prepare(tx, nil) == CYRINX_STATUS_ERR_BUSY)
        var buffer = [Float](repeating: 0, count: 10_000)
        #expect(cyrinx_stream_tx_render(tx, &buffer, buffer.count) == CYRINX_STATUS_OK)
        cyrinx_stream_tx_destroy(tx)
    }
}
