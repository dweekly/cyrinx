import CCyrinx
import Foundation
import Testing

/// The control receiver beside other audio (C3-12): how often it detects a preamble, and whether it
/// ever delivers a message, on noise and on bulk OFDM frames; and control frames sent back to back
/// with bulk frames. Prints `control-false:` lines, the source of docs/CONTROL_BEARER.md's table.
@Suite(.serialized) struct CyrinxControlCoexistenceTests {
    /// Run mono samples through a default receiver in 0.1 s pushes; returns (detections, messages).
    static func scan(_ samples: [Float], geometry: UInt32 = 1) throws -> (UInt64, [cyrinx_control_rx_event_t])
    {
        let receiver = try ControlReceiver(ControlReceiver.config(geometry: geometry))
        let events = Control.run(receiver, [Control.Piece(samples: samples)], chunk: { _, _ in 4_800 })
        return (receiver.snapshot().detections, events.filter { $0.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE })
    }

    /// Pink-ish noise: white noise through Paul Kellet's economy pinking filter.
    static func pink(_ count: Int, seed: UInt64) -> [Float] {
        let white = Control.noise(count, rms: 0.1, seed: seed)
        var (b0, b1, b2) = (0.0, 0.0, 0.0)
        return white.map { x in
            let w = Double(x)
            b0 = 0.99765 * b0 + w * 0.0990460
            b1 = 0.96300 * b1 + w * 0.2965164
            b2 = 0.57000 * b2 + w * 1.0526913
            return Float((b0 + b1 + b2 + w * 0.1848) * 0.25)
        }
    }

    /// Five minutes each of white and pink noise: no message is ever delivered.
    @Test func noiseDeliversNothing() throws {
        let minutes = 5
        let white = Control.noise(minutes * 60 * 48_000, rms: 0.1, seed: 11)
        let pink = Self.pink(minutes * 60 * 48_000, seed: 12)
        for (name, samples) in [("white", white), ("pink", pink)] {
            for geometry in [CYRINX_CONTROL_GEOMETRY_S120_K45, CYRINX_CONTROL_GEOMETRY_S360_K285] {
                let (detections, messages) = try Self.scan(samples, geometry: geometry)
                let counts = "detections=\(detections) deliveries=\(messages.count)"
                print("control-false: \(name) noise \(minutes) min geometry=\(geometry) \(counts)")
                #expect(messages.isEmpty)
            }
        }
    }

    /// Every registered bulk profile's frame, back to back and repeated to about a minute.
    static func bulkStream(seconds: Int) throws -> [Float] {
        var stream: [Float] = []
        var seed: UInt32 = 1
        while stream.count < seconds * 48_000 {
            for index in 0..<cyrinx_profile_v2_get_count() {
                var profile = C3V2.emptyProfile()
                guard cyrinx_profile_v2_get_by_index(index, &profile) == CYRINX_STATUS_OK,
                    let sizes = C3V2.sizes(profile),
                    let frame = C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: seed))
                else { throw Control.Failure(description: "bulk profile \(index)") }
                stream += frame
                seed += 1
            }
        }
        return stream
    }

    /// Bulk OFDM audio (whose own preamble is a 2 to 16 kHz chirp) delivers no control message.
    @Test func bulkFramesDeliverNothing() throws {
        let stream = try Self.bulkStream(seconds: 60)
        for geometry in Control.geometries {
            let (detections, messages) = try Self.scan(stream, geometry: geometry)
            print(
                "control-false: bulk OFDM \(stream.count / 48_000) s geometry=\(geometry) "
                    + "detections=\(detections) deliveries=\(messages.count)")
            #expect(messages.isEmpty)
        }
    }

    /// Control, bulk, control, bulk with no silence between them: both control messages are
    /// delivered with exact boundaries, and the samples between them are exactly the bulk frame,
    /// which the batch decoder decodes.
    @Test func controlAndBulkBackToBackKeepEveryBoundarySample() throws {
        let profile = try #require(C3V2.registryProfile(id: 8))
        let sizes = try #require(C3V2.sizes(profile))
        let bulkPayload = C3V2.varied(sizes.payloadBytes, seed: 99)
        let bulk = try #require(C3V2.encode(profile, payload: bulkPayload))
        for geometry in Control.geometries {
            let ack = try #require(
                Control.encode(geometry, CYRINX_CONTROL_CLASS_ACK, [1, 2, 3, 4, 5, 6, 7, 8]))
            let beacon = try #require(Control.encode(geometry, CYRINX_CONTROL_CLASS_BEACON, Array(0..<16)))
            let lead = 3_000
            let stream = [Float](repeating: 0, count: lead) + ack + bulk + beacon + bulk
            let samples = stream + [Float](repeating: 0, count: 2_000)
            let receiver = try ControlReceiver(ControlReceiver.config(geometry: geometry))
            let events = Control.run(receiver, [Control.Piece(samples: samples)], chunk: { _, _ in 1_024 })
            #expect(events.count == 2, "geometry \(geometry)")
            guard events.count == 2 else { continue }
            #expect(events[0].message_class == CYRINX_CONTROL_CLASS_ACK)
            #expect(events[1].message_class == CYRINX_CONTROL_CLASS_BEACON)
            #expect(events[0].frame_start_sample == UInt64(lead))
            #expect(events[0].frame_end_sample == UInt64(lead + ack.count))
            #expect(events[1].frame_start_sample == UInt64(lead + ack.count + bulk.count))
            #expect(events[1].frame_end_sample == UInt64(lead + ack.count + bulk.count + beacon.count))
            let between = Array(samples[Int(events[0].frame_end_sample)..<Int(events[1].frame_start_sample)])
            #expect(between.count == bulk.count)
            #expect(between == bulk)
            let decoded = try #require(C3V2.decode(profile, samples: between))
            #expect(decoded.status == CYRINX_STATUS_OK && decoded.payload == bulkPayload)
            #expect(receiver.snapshot().consumer_position == UInt64(samples.count))
        }
    }
}
