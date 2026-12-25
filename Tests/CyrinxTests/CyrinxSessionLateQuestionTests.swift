import CCyrinx
import Testing

/// When a peer's question is heard, when a new device is first heard and when another device asks to connect
/// to that one, which ends the doubt.
struct LateQuestion {
    let at: UInt64
    var beacon: UInt64 = 0
    var request: UInt64?

    static let afterTheBeacon = [1_000, 4_000, 6_000, 9_000].map { LateQuestion(at: $0) }
    static let others =
        [LateQuestion(at: 4_300, request: 1_000), LateQuestion(at: 6_000, request: 4_000)]
        + [2_000, 4_000].map { LateQuestion(at: 0, beacon: $0) }
}

/// What counts as a question left unanswered, and what a live peer's own question changes
/// (docs/SESSION_ENGINE.md, "Asking a doubted peer").
@Suite("A live peer is not given up for a new device")
struct CyrinxSessionLateQuestionTests {
    private typealias Doubted = CyrinxSessionDoubtedPeerTests

    /// They may have been lost by chance, and were no reason for doubt when they were lent.
    @Test("Turns lent before the new device was heard are not questions", arguments: [1, 2])
    func turnsBeforeTheDoubt(turns: Int) throws {
        let (link, node) = try Doubted.idle(initiator: true, seed: 1, poll: 12_000)
        link.air.dropFrame = { sender, _, _ in sender != node }
        let from = link.air.now
        func lent() -> [VirtualAir.Frame] { Doubted.questions(link, node, since: from) }
        link.run(until: from + 60_000) { lent().count == turns && lent()[turns - 1].end < link.air.now }
        try #require(lent().count == turns)
        let heard = link.air.now
        Doubted.beacons(link, to: node, count: 10)
        link.run(until: heard + 100_000) { link.nodes[node].snapshot().connection.state != Doubted.active }
        let asked = Doubted.questions(link, node, since: heard).count
        #expect(asked == 3, "asked \(asked) times")
    }

    /// The peer did not read the last grants, so it asks under the number of an earlier one. The initiator
    /// threw that away before, and gave up a peer that it had heard.
    @Test("A question under an old number is answered", arguments: (4..<24).map { UInt64($0) * 1_000 })
    func anOldNumber(delay: UInt64) throws {
        let (link, node) = try Doubted.idle(initiator: true, seed: 1)
        var question = try #require(link.air.frames.last).bytes  // the return of the last grant it read
        question[1] = 1  // it asks for a turn
        link.air.dropFrame = { sender, _, _ in sender != node }  // nothing else of it is heard
        let asked = link.air.now + delay
        Doubted.beacons(link, to: node, count: 8)
        let epoch = link.nodes[node].snapshot().epoch
        link.air.schedule(
            at: asked, node: node, event: .deliver(question.recrc(), epoch: epoch, airtime: 1_130))
        link.run(until: asked + 1_000)
        let own = link.air.frames.filter { $0.sender == node }
        // Not when a grant is on the air or ended so late that the peer may not have read it before it asked.
        if !own.contains(where: { $0.start < asked && $0.end + 2_000 >= asked }) {
            #expect(own.last?.start == asked)
        }
        // Three questions without an answer would have ended it by now.
        link.run(until: asked - delay + 28_000)
        #expect(link.nodes[node].snapshot().connection.state == Doubted.active)
    }

    /// So long after the last sound of the peer that one more turn without an answer would end the
    /// connection, even without further questions. The question's own turn must not be that one.
    @Test(
        "A question late in a long silence saves the connection",
        arguments: LateQuestion.afterTheBeacon + LateQuestion.others)
    func aLateQuestion(late: LateQuestion) throws {
        let (link, node) = try Doubted.idle(initiator: true, seed: 1)
        var question = try #require(link.air.frames.last).bytes
        question[1] = 1
        link.air.dropFrame = { sender, _, _ in sender != node }
        link.run(until: link.air.now + 64_000)  // past lease, answer, poll and airtime
        #expect(link.nodes[node].snapshot().connection.state == Doubted.active)
        let from = link.air.now
        let epoch = link.nodes[node].snapshot().epoch
        func hear(_ bytes: [UInt8], at tick: UInt64) {
            link.air.schedule(
                at: from + 1 + tick, node: node, event: .deliver(bytes, epoch: epoch, airtime: 1_100))
        }
        hear(question.recrc(), at: late.at)
        for index in 0..<3 {
            hear(
                makeBeacon(sender: Doubted.stranger, nonce: 9, flags: 1),
                at: late.beacon + UInt64(index) * 5_000
            )
        }
        if let request = late.request {
            hear(makeAssociation(request: true, sender: 0x55, target: Doubted.stranger, tag: 9), at: request)
        }
        link.run(until: from + late.at + 14_000)
        #expect(link.nodes[node].snapshot().connection.state == Doubted.active)
        #expect(Doubted.questions(link, node, since: from + late.at).count >= 1)
    }

    /// It listens to a sound until after it took the turn back. The sound turns out to be the answer to that
    /// turn, which asks for another.
    @Test("An answer read after its turn was taken back starts the count again")
    func anAnswerReadLate() throws {
        let (link, node) = try Doubted.idle(initiator: true, seed: 1)
        var answer = try #require(link.air.frames.last).bytes
        link.air.dropFrame = { sender, _, _ in sender != node }
        let from = link.air.now
        Doubted.beacons(link, to: node, count: 10)
        func asked() -> [VirtualAir.Frame] { Doubted.questions(link, node, since: from) }
        link.run(until: from + 60_000) { asked().count == 2 && asked()[1].end < link.air.now }
        try #require(asked().count == 2)
        answer[1] = 1
        answer[13] = asked()[1].bytes[13]
        let reclaimed = link.nodes[node].snapshot().turns_reclaimed
        let epoch = link.nodes[node].snapshot().epoch
        for index in 0..<40 {  // one sound after the other, none read
            link.air.schedule(
                at: link.air.now + 1 + UInt64(index) * 900, node: node,
                event: .deliver([], epoch: epoch, airtime: 1_000))
        }
        link.run(until: link.air.now + 36_000) {
            link.nodes[node].snapshot().turns_reclaimed > reclaimed
        }
        #expect(asked().count == 2)
        let heard = link.air.now
        link.air.schedule(
            at: heard + 1, node: node, event: .deliver(answer.recrc(), epoch: epoch, airtime: 1_130))
        link.run(until: heard + 100_000) { link.nodes[node].snapshot().connection.state != Doubted.active }
        #expect(asked().count >= 5, "asked \(asked().count) times")
    }

    @Test("A turn lent before two others connected is not a question about the next device")
    func aTurnLentBeforeTheNextDevice() throws {
        let (link, node) = try Doubted.idle(initiator: true, seed: 1)
        link.air.dropFrame = { sender, _, _ in sender != node }
        let from = link.air.now
        Doubted.beacons(link, to: node)
        func asked() -> [VirtualAir.Frame] { Doubted.questions(link, node, since: from) }
        link.run(until: from + 60_000) { asked().count == 1 && asked()[0].end < link.air.now }
        try #require(asked().count == 1)
        let request = makeAssociation(request: true, sender: 0x55, target: Doubted.stranger, tag: 9)
        let epoch = link.nodes[node].snapshot().epoch
        link.air.schedule(
            at: link.air.now + 1, node: node, event: .deliver(request, epoch: epoch, airtime: 1_100))
        link.run(until: link.air.now + 100)
        Doubted.beacons(link, to: node, from: 0x6666_6666, count: 10)
        link.run(until: from + 100_000) { link.nodes[node].snapshot().connection.state != Doubted.active }
        #expect(asked().count == 4, "asked \(asked().count) times")
    }
}
