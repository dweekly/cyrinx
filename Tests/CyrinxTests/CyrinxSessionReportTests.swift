import CCyrinx
import Testing

/// Measurements too large for the integer that carries them: the channel report in the acknowledgements
/// of the first session engine (`cyrinx_open`), and the guard lengths chosen from a delay spread.
@Suite struct CyrinxSessionReportTests {
    private final class Sent {
        var frames: [[UInt8]] = []
    }

    /// A started session, not joined to another, whose frames are kept in `sent`.
    private static func open(_ sent: Sent) throws -> OpaquePointer {
        var config = cyrinx_config_t()
        cyrinx_default_config(&config)
        config.user_data = Unmanaged.passUnretained(sent).toOpaque()
        config.tx_callback = { frame, length, context in
            guard let frame, let context else { return -1 }
            let sent = Unmanaged<Sent>.fromOpaque(context).takeUnretainedValue()
            sent.frames.append(Array(UnsafeBufferPointer(start: frame, count: length)))
            return 0
        }
        let session = try #require(cyrinx_open(&config))
        #expect(cyrinx_start(session) == 0)
        return session
    }

    /// The report the other end reads when this one acknowledges a message under `report`.
    private static func delivered(_ report: cyrinx_channel_report_t) throws -> cyrinx_metrics_t {
        let toPeer = Sent()
        let fromPeer = Sent()
        let session = try open(toPeer)
        let peer = try open(fromPeer)
        defer {
            cyrinx_close(session)
            cyrinx_close(peer)
        }
        fromPeer.frames = []
        #expect(cyrinx_send_stream(peer, [1, 2, 3], 3, CYRINX_QOS_BEST_EFFORT, 5, 0, 0) == 0)
        toPeer.frames = []
        var report = report
        for frame in fromPeer.frames {
            #expect(cyrinx_ingest_frame(session, frame, frame.count, &report) == 0)
        }
        for frame in toPeer.frames {
            #expect(cyrinx_ingest_frame(peer, frame, frame.count, nil) == 0)
        }
        var metrics = cyrinx_metrics_t()
        cyrinx_get_metrics(peer, &metrics)
        return metrics
    }

    @Test func aReportInRangeArrivesUnchanged() throws {
        let metrics = try Self.delivered(
            cyrinx_channel_report_t(snr_db: 18.5, evm_pct: 7.5, cfo_hz: -12.5, per_2s: 0.25, crc_fail: 0))
        #expect(metrics.snr_db == 18.5)
        #expect(metrics.evm_pct == 7.5)
        #expect(metrics.cfo_hz == -12.5)
        #expect(metrics.per_2s == 0.25)
    }

    /// Each field travels as a 16-bit integer. One too large for it must arrive as the largest, not
    /// wrapped to an unrelated value: 4000 Hz used to arrive as -2553.6 Hz.
    @Test func aReportOutOfRangeArrivesAsTheNearestLimit() throws {
        let high = try Self.delivered(
            cyrinx_channel_report_t(snr_db: .infinity, evm_pct: 1e9, cfo_hz: 4000, per_2s: 70, crc_fail: 0))
        #expect(high.snr_db == 3276.7)
        #expect(high.evm_pct == 3276.7)
        #expect(high.cfo_hz == 3276.7)
        #expect(high.per_2s == 65.535)
        let low = try Self.delivered(
            cyrinx_channel_report_t(snr_db: -.infinity, evm_pct: .nan, cfo_hz: -4000, per_2s: -1, crc_fail: 0)
        )
        #expect(low.snr_db == -3276.8)
        #expect(low.evm_pct == 0)
        #expect(low.cfo_hz == -3276.8)
        #expect(low.per_2s == 0)
    }

    @Test(arguments: [(Float(0.2), 12), (2, 96), (1100, 96), (1e30, 96), (.infinity, 96), (.nan, 96)])
    func aLongEchoGetsTheLongestGuard(delayMS: Float, samples: Int) {
        var config = cyrinx_config_t()
        cyrinx_default_config(&config)
        config.sample_rate_hz = 48_000
        config.enable_dynamic_cp = 1
        config.ofdm_cp_samples_default = 96
        config.ofdm_cp_samples_min = 10
        // 1100 ms needs 66,000 samples, which used to wrap to 464; 1093 ms wrapped to 44.
        #expect(cyrinx_select_cp_samples(&config, delayMS, 0) == samples)
        #expect(cyrinx_select_cp_samples(&config, 1093, 0) == 96)
    }

    @Test func anUnknownDelaySpreadGetsTheLongestGuard() {
        let advice = cyrinx_sounder_recommend(20, .nan, 48_000)
        #expect(advice.noncoherent != 0)
        #expect(advice.cp_ms == CYRINX_SOUNDER_CP_CAP_MS)
        #expect(advice.cp == 1536)
    }
}
