import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue
private let received = CYRINX_SESSION_OUTCOME_RECEIVED
private let complete = CYRINX_SESSION_OUTCOME_BEST_EFFORT_COMPLETE

/// Best-effort messages over a lossless virtual air (C3-19).
@Suite struct CyrinxSessionMessageDeliveryTests {
    /// Sizes that cross every segmentation boundary: one byte, exactly one
    /// block, one block plus one byte, exactly one frame, several frames,
    /// and the 65,536-byte maximum.
    static let small: [(Int, BulkGeometry)] = [(1, .desk14), (248, .desk14), (249, .desk14)]
    static let frames: [(Int, BulkGeometry)] = [(11 * 248, .desk14), (11 * 248 + 1, .desk14)]
    static let large: [(Int, BulkGeometry)] = [(3 * 42 * 248 + 17, .desk12), (65536, .desk12)]
    static let sizes = small + frames + large

    @Test(arguments: [0, 1])
    func everySizeArrivesIntactInEitherDirection(sender: Int) throws {
        let link = try MessageLink(seed: 11)
        #expect(link.establish())
        let receiver = 1 - sender
        for (index, (size, geometry)) in Self.sizes.enumerated() {
            let bytes = messageBytes(size, seed: UInt64(index + 1))
            let accepted = link.send(sender, bytes, geometry: geometry)
            #expect(accepted.status == CYRINX_STATUS_OK)
            link.run(until: link.air.now + 400_000) { link.claimed[receiver].count == index + 1 }
            let view = try #require(link.transfer(sender, accepted.handle))
            #expect(view.state == terminal && view.outcome == complete)
            #expect(view.segments_done == view.segments_total)
            #expect(view.segments_total == UInt32((size + geometry.segmentBytes - 1) / geometry.segmentBytes))
        }
        #expect(link.claimed[receiver] == link.sent[sender].map(\.bytes))
        #expect(link.falseDeliveries(to: receiver).isEmpty)
    }

    @Test func bothEndpointsSendingAtOnceInterleaveWithoutMixingMessages() throws {
        let link = try MessageLink(seed: 12)
        #expect(link.establish())
        for round in 0..<3 {
            for node in 0..<2 {
                let size = [1, 2900, 11_000][round] + node
                let sent = link.send(
                    node, messageBytes(size, seed: UInt64(round * 2 + node + 100)), geometry: .desk12)
                #expect(sent.status == CYRINX_STATUS_OK)
            }
        }
        link.run(until: link.air.now + 600_000) { link.claimed[0].count == 3 && link.claimed[1].count == 3 }
        #expect(link.claimed[1] == link.sent[0].map(\.bytes))
        #expect(link.claimed[0] == link.sent[1].map(\.bytes))
        #expect(link.air.overlappingFrames(from: link.establishedAt).isEmpty)
    }
}
