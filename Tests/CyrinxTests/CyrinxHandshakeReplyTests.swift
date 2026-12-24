import CCyrinx
import Testing

/// A frame-level session (`cyrinx_open`) that keeps every frame it sends.
private final class RecordingSession {
    private(set) var sent: [[UInt8]] = []
    private var session: OpaquePointer?

    init() throws {
        var config = cyrinx_config_t()
        cyrinx_default_config(&config)
        config.user_data = Unmanaged.passUnretained(self).toOpaque()
        config.tx_callback = { frame, length, context in
            guard let frame, let context else { return -1 }
            let owner = Unmanaged<RecordingSession>.fromOpaque(context).takeUnretainedValue()
            owner.sent.append(Array(UnsafeBufferPointer(start: frame, count: length)))
            return 0
        }
        session = try #require(cyrinx_open(&config))
        #expect(cyrinx_start(session) == 0)
    }

    deinit { cyrinx_close(session) }

    func ingest(_ frame: [UInt8]) -> Int32 {
        cyrinx_ingest_frame(session, frame, frame.count, nil)
    }

    func send(_ data: [UInt8]) -> Int32 {
        cyrinx_send_stream(session, data, data.count, CYRINX_QOS_BEST_EFFORT, 1, 0, 0)
    }
}

@Suite struct CyrinxHandshakeReplyTests {
    /// The once-a-second limit on handshake answers was one timer for the whole process, so a
    /// session that answered its peer kept every other session silent for the next second.
    @Test func eachSessionAnswersItsOwnPeersHandshake() throws {
        // Any valid frame moves a new session out of discovery, and it then sends its handshake.
        let sender = try RecordingSession()
        #expect(sender.send([1, 2, 3]) == 0)
        let data = try #require(sender.sent.first)
        let peer = try RecordingSession()
        #expect(peer.ingest(data) == 0)
        let handshake = try #require(peer.sent.first)
        #expect(handshake.count > data.count)

        for name in ["first", "second", "third"] {
            let session = try RecordingSession()
            #expect(session.ingest(handshake) == 0)
            // One handshake for leaving discovery and one in answer; the acknowledgement is shorter.
            #expect(session.sent.filter { $0.count == handshake.count }.count == 2, "\(name) session")
            // The limit still holds inside one session.
            #expect(session.ingest(handshake) == 0)
            #expect(session.sent.filter { $0.count == handshake.count }.count == 2, "\(name) session")
        }
    }
}
