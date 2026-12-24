import Foundation

/// What a messenger knows of its devices and of the messages on their way, and the events it makes of that.
/// Apart from the actor, so that an actor that is let go can still end every message.
struct MessengerRecord {
    struct Send {
        let id: SoundMessenger.SendID
        var transfer: UInt64 = 0
        /// Some of it may have been played.
        var maybeHeard = false
        var cancelRequested = false
        var cancelQueued = false
    }

    let queue: EventQueue
    var sends: [UInt64: Send] = [:]  // by the link's command number
    var startCommand: UInt64 = 0
    private(set) var connection: SoundMessenger.Connection?
    private var peers: Set<SoundMessenger.Peer> = []
    private let maxUnread: Int
    private let owner = UUID()
    private var ended = false

    init(queue: EventQueue, maxUnread: Int) {
        self.queue = queue
        self.maxUnread = maxUnread
    }

    func isSending(_ id: SoundMessenger.SendID) -> Bool { sends.values.contains { $0.id == id } }

    mutating func cancel(_ id: SoundMessenger.SendID) {
        guard let command = sends.first(where: { $0.value.id == id })?.key else { return }
        sends[command]?.cancelRequested = true
    }

    /// Passes on what was asked by `cancel`, once the link has a number for the message and room to ask.
    mutating func queueCancels(_ link: MessengerLink) {
        for (command, send) in sends
        where send.cancelRequested && !send.cancelQueued && send.transfer != 0 {
            sends[command]?.cancelQueued = link.cancel(send.transfer)
        }
    }

    /// Messages are read from the link's own store, so a lost event cannot lose one. While too many wait to
    /// be read, the rest stay there, and the link tells the other device when it is full.
    func takeMessages(_ link: MessengerLink, all: Bool = false, through last: UInt64 = .max) {
        while all || queue.messages < maxUnread,
            let message = link.nextMessage(through: last)
        {
            queue.add(.received(message.bytes, from: made(message.connection, message.peer)))
        }
    }

    /// Notes one event of the link. Returns why the messenger can't go on, if it can't.
    mutating func handle(_ event: MessengerLink.Event, _ link: MessengerLink) -> SoundMessenger.Failure? {
        switch event {
        case .peerFound(let id): found(.init(id: id))
        case .peerLost(let id): lost(.init(id: id))
        case .connected(let id, let peer): connected(made(id, peer))
        case .disconnected(let id):
            takeMessages(link, through: id)  // what it brought comes before its end
            if connection?.id == id { endConnection() }
        case .send(let command, let progress): note(progress, of: command)
        case .refused(let command, let reason):
            if let send = sends.removeValue(forKey: command) {
                queue.add(.sent(send.id, .notDelivered(MessengerLink.reason(reason))))
            } else if command == startCommand {
                return .link("it refused to start")
            }
        case .eventsLost:
            assumeAllHeard()
            return .link("it lost events")
        }
        return nil
    }

    /// Closes the link and ends everything, once. What had arrived is still handed over: its sender may
    /// have been told that it was delivered.
    mutating func end(_ failure: SoundMessenger.Failure?, _ link: MessengerLink?) {
        guard !ended else { return }
        ended = true
        if let link {
            takeMessages(link, all: true)
            // Brings the ones that waited for room in the link's store, and perhaps a last receipt.
            _ = link.service()
            while let event = link.nextEvent() { _ = handle(event, link) }
            takeMessages(link, all: true)
            link.close()
        }
        let unheard: SoundMessenger.Outcome =
            failure == nil ? .cancelled : .notDelivered(.connectionEnded)
        for (_, send) in sends.sorted(by: { $0.key < $1.key }) {
            queue.add(.sent(send.id, send.maybeHeard ? .unconfirmed : unheard))
        }
        sends = [:]
        endConnection()
        if let failure { queue.add(.failed(failure)) }
        queue.add(.stopped)
        queue.finish()
    }

    private func made(_ id: UInt64, _ peer: UInt32) -> SoundMessenger.Connection {
        .init(id: id, peer: .init(id: peer), owner: owner)
    }

    private mutating func found(_ peer: SoundMessenger.Peer) {
        if peers.insert(peer).inserted { queue.add(.peerFound(peer)) }
    }

    private mutating func lost(_ peer: SoundMessenger.Peer) {
        if peers.remove(peer) != nil { queue.add(.peerLost(peer)) }
    }

    private mutating func connected(_ new: SoundMessenger.Connection) {
        guard new != connection else { return }
        endConnection()
        connection = new
        found(new.peer)
        queue.add(.connected(new))
    }

    private mutating func endConnection() {
        guard let ended = connection else { return }
        connection = nil
        queue.add(.disconnected(ended))
    }

    /// After lost events. What was lost could be a connection's end or a message's outcome, which never come
    /// again, or the news that a message is being played.
    private mutating func assumeAllHeard() {
        for command in sends.keys { sends[command]?.maybeHeard = true }
    }

    private mutating func note(_ progress: MessengerLink.Progress, of command: UInt64) {
        switch progress {
        case .accepted(let transfer): sends[command]?.transfer = transfer
        case .started(let transfer):
            sends[command]?.transfer = transfer
            sends[command]?.maybeHeard = true
        case .ended(let outcome):
            if let send = sends.removeValue(forKey: command) { queue.add(.sent(send.id, outcome)) }
        }
    }
}
