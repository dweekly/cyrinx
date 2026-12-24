import Foundation

/// **Experimental, and not published as a package.** Sends and receives messages by sound: it opens the
/// microphone and the speaker, finds a nearby device that also runs Cyrinx, connects by itself, and
/// carries your bytes both ways.
///
/// ```swift
/// let messenger = SoundMessenger()
/// try await messenger.start()
/// for await event in messenger.events {
///     switch event {
///     case .connected(let connection): try await messenger.send(Data("Hello".utf8), on: connection)
///     case .received(let message, let connection): show(message, from: connection.peer)
///     default: break
///     }
/// }
/// ```
///
/// Before you use it:
/// - **Anyone in earshot can receive what you send, and nothing proves who sent what you receive.**
///   Nothing is encrypted. Check what arrives, and ask the person before you save or open it.
/// - People hear it, and it is slow: expect a minute or so to connect, and 30 seconds or more for a
///   message.
/// - It needs macOS 13. Live sound on an iPhone does not exist yet: `start` throws there.
/// - Add `NSMicrophoneUsageDescription` to your Info.plist, and in a sandboxed app the
///   `com.apple.security.device.audio-input` entitlement.
///
/// Read `events` for as long as the messenger runs. Received messages wait for you, but only a few: after
/// that the other device is told that this one is full. If about a thousand other events pile up, the
/// messenger fails with `Failure.eventsNotRead`. Call `stop` when you are done. Letting go of the last
/// reference stops the sound at once, and the other device may then never learn that its last message
/// arrived. On a Mac the messenger goes on in the background until you stop it.
///
/// A messenger runs once. After `stop`, or after it failed, make a new one.
public actor SoundMessenger {
    public struct Configuration: Sendable, Equatable {
        /// What this device is. It decides the kind of sound sent; every device listens for both kinds.
        public enum Device: Sendable, Equatable {
            /// Speakers that can play very high notes, as in a Mac.
            case computer
            /// The smaller speaker of a phone.
            case phone
        }

        public enum Speakers: Sendable, Equatable {
            case both
            case left
            case right
        }

        public var device: Device
        /// The largest message to send or accept, from 1 to 65,536 bytes. A message has to fit the limits
        /// of both devices.
        public var maxMessageBytes: Int
        /// The speakers to play from. One can carry better than two, because two reach the other device at
        /// slightly different times.
        public var speakers: Speakers

        public init(device: Device = .platform, maxMessageBytes: Int = 32_768, speakers: Speakers = .both) {
            self.device = device
            self.maxMessageBytes = maxMessageBytes
            self.speakers = speakers
        }
    }

    /// Another device. The number is one it drew when its session started, so it says nothing about who is
    /// using the device, and it changes the next time.
    public struct Peer: Sendable, Hashable, CustomStringConvertible {
        public let id: UInt32
        public var description: String {
            let hex = String(id, radix: 16)
            return String(repeating: "0", count: 8 - hex.count) + hex
        }
    }

    /// One connection with one device. When a device comes back, that is a new connection.
    public struct Connection: Sendable, Hashable {
        let id: UInt64
        public let peer: Peer
    }

    /// Names one message you send, so that its `Outcome` can be matched to it.
    public struct SendID: Sendable, Hashable {
        private let id = UUID()
        public init() {}
    }

    /// How a message you sent ended.
    public enum Outcome: Sendable, Equatable {
        /// The other device confirmed that it holds the whole message. That does not say its app has read
        /// it, and a confirmation can be faked.
        case delivered
        /// The other device does not have the whole message.
        case notDelivered(Reason)
        /// Nobody can tell. **It may have arrived, so sending it again can deliver it twice.**
        case unconfirmed
        /// It was given up, by `cancel` or `stop`, before any of it was played.
        case cancelled

        public enum Reason: Sendable, Equatable {
            case connectionEnded
            /// The other device has too many messages waiting to be read.
            case otherDeviceFull
            /// Parts of it were still missing when the retries ran out.
            case incomplete
            /// Anything else, with the number the C library gave (`CYRINX_LINK_REASON_*`).
            case other(UInt32)
        }
    }

    /// Why a messenger ended by itself.
    public enum Failure: Error, Sendable, Equatable {
        /// The microphone or speaker stopped working, for example because it was unplugged.
        case soundStopped(String)
        /// `events` was not read for a long time.
        case eventsNotRead
        /// The C library failed or refused to start.
        case link(String)
    }

    public enum Event: Sendable, Equatable {
        /// A device was heard. You may show it in a list, or ignore this: the messenger connects by itself.
        case peerFound(Peer)
        case peerLost(Peer)
        /// Now you can send.
        case connected(Connection)
        /// The connection ended. The messenger goes on looking for a device, which may be a different one.
        case disconnected(Connection)
        /// A whole message arrived. It can come shortly after its connection ended.
        case received(Data, from: Connection)
        /// Comes exactly once for every message that `send` accepted.
        case sent(SendID, Outcome)
        /// The messenger ended by itself. `stopped` follows.
        case failed(Failure)
        /// The last event.
        case stopped
    }

    public enum StartError: Error, Sendable, Equatable, LocalizedError {
        case alreadyStarted
        case microphoneRefused
        case soundUnavailable(String)
        case notSupportedHere
        case invalidConfiguration(String)

        public var errorDescription: String? {
            switch self {
            case .alreadyStarted: "This messenger was started before. Make a new one."
            case .microphoneRefused:
                "The app may not use the microphone. Allow it in the system's privacy settings."
            case .soundUnavailable(let why): "The microphone or speaker can't be used: \(why)"
            case .notSupportedHere: "Live sound works only on a Mac for now."
            case .invalidConfiguration(let why): why
            }
        }
    }

    public enum SendError: Error, Sendable, Equatable, LocalizedError {
        /// That connection has ended. Nothing was sent, also not to a device that has connected since.
        case notConnected
        case empty
        case tooLong(limit: Int)
        /// Too many messages are still on their way. Wait for a `sent` event.
        case tooManyWaiting
        /// This `SendID` is in use for a message still on its way.
        case duplicateID

        public var errorDescription: String? {
            switch self {
            case .notConnected: "That device is no longer connected."
            case .empty: "The message is empty."
            case .tooLong(let limit): "The message is longer than \(limit) bytes."
            case .tooManyWaiting: "Too many messages are still being sent."
            case .duplicateID: "That number is in use for another message."
            }
        }
    }

    /// What happens, in order. Read it from one task only. It ends after `stopped`.
    public nonisolated let events: AsyncStream<Event>

    private struct Send {
        let id: SendID
        var transfer: UInt64 = 0
        /// Some of it may have been played.
        var maybeHeard = false
        var cancelRequested = false
        var cancelQueued = false
    }

    private enum Phase: Equatable {
        case idle
        case starting
        case running
        /// Saying goodbye, with a receipt still owed perhaps, until this tick of the link's clock.
        case closing(until: UInt64)
        /// The link was told to stop, and may play out its last sound until this tick.
        case draining(until: UInt64)
        case stopped
    }

    /// The most messages on their way at once: what the session engine holds.
    static let maxWaiting = 7
    /// Received messages waiting to be read here before the rest stay in the link.
    static let maxUnreadMessages = 16
    static let maxUnreadEvents = 1024
    private static let drainMilliseconds: UInt64 = 10_000

    private let configuration: Configuration
    private let sound: any MessengerSound
    private let queue: EventQueue
    private var phase = Phase.idle
    private var link: MessengerLink?
    private var peers: Set<Peer> = []
    private var connection: Connection?
    private var sends: [UInt64: Send] = [:]  // by the link's command number
    private var startCommand: UInt64 = 0
    private var disconnectQueued = false
    private var stopQueued = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastClock: UInt64 = 0
    private var lastClockChange = Date.distantPast

    /// Opens nothing and asks for nothing yet.
    public init(configuration: Configuration = .init()) {
        self.init(configuration: configuration, sound: platformSound(speakers: configuration.speakers))
    }

    init(configuration: Configuration, sound: any MessengerSound) {
        self.configuration = configuration
        self.sound = sound
        let queue = EventQueue()
        self.queue = queue
        events = AsyncStream(unfolding: { await queue.next() }, onCancel: nil)
    }

    deinit { queue.finish() }

    /// Two messengers in one program that hear each other perfectly and silently, one a computer and one a
    /// phone: for a first try and for tests. No microphone and no speaker is used. Once both are started,
    /// time runs as fast as the processor allows, so stop both when you are done. Success here says nothing
    /// about real rooms.
    public static func pair(maxMessageBytes: Int = 32_768) -> (SoundMessenger, SoundMessenger) {
        let air = JoinedAir()
        let a = SoundMessenger(
            configuration: .init(device: .computer, maxMessageBytes: maxMessageBytes), sound: air.end(0))
        let b = SoundMessenger(
            configuration: .init(device: .phone, maxMessageBytes: maxMessageBytes), sound: air.end(1))
        air.connect(a, b)
        return (a, b)
    }

    // MARK: - Commands

    /// Opens the microphone and speaker and begins to look for a device. On a Mac it asks the person for the
    /// microphone if the app has not yet, so call it after they chose to use sound.
    public func start() async throws {
        guard phase == .idle else { throw StartError.alreadyStarted }
        guard (1...MessengerLink.largestMessage).contains(configuration.maxMessageBytes) else {
            throw StartError.invalidConfiguration(
                "maxMessageBytes must be from 1 to \(MessengerLink.largestMessage).")
        }
        phase = .starting
        do {
            try await sound.askPermission()
            guard phase == .starting else { return }  // stopped while the person was asked
            let link = try MessengerLink(configuration: configuration, channels: sound.prepare())
            do { try sound.attach(link) } catch {
                link.close()
                throw error
            }
            link.onClose { [sound] in sound.detach() }
            self.link = link
            guard let command = link.start() else { throw StartError.soundUnavailable("the link is busy") }
            startCommand = command
        } catch {
            link?.close()
            link = nil
            if phase == .starting { phase = .idle }
            throw error
        }
        phase = .running
        lastClockChange = Date()
        if sound.needsPump { pump() }
    }

    /// Queues a message for the device of `connection`. If that connection has ended, the message is not
    /// sent, even when another device has taken its place.
    ///
    /// What became of it arrives as one `sent` event with the same `id`. To be sure that you know the
    /// number before that event, make the `SendID` yourself and note it first.
    @discardableResult
    public func send(_ message: Data, on connection: Connection, id: SendID = SendID()) throws -> SendID {
        guard phase == .running, let link, self.connection == connection else { throw SendError.notConnected }
        guard !message.isEmpty else { throw SendError.empty }
        guard message.count <= configuration.maxMessageBytes else {
            throw SendError.tooLong(limit: configuration.maxMessageBytes)
        }
        guard !sends.values.contains(where: { $0.id == id }) else { throw SendError.duplicateID }
        guard sends.count < Self.maxWaiting, let command = link.send(message, on: connection.id) else {
            throw SendError.tooManyWaiting
        }
        sends[command] = Send(id: id)
        return id
    }

    /// Asks to give up a message. This cannot call it back: what was played may have been heard, and then
    /// its outcome is `unconfirmed` or even `delivered`. Does nothing for a message that has ended.
    public func cancel(_ id: SendID) {
        guard let command = sends.first(where: { $0.value.id == id })?.key else { return }
        sends[command]?.cancelRequested = true
        queueCancels()
    }

    /// Says goodbye, stops the sound and ends `events`. Returns when that is done.
    ///
    /// While connected, it first tells the other device, which also delivers a receipt this device still
    /// owes. That needs a turn to speak and so can take a while, at most `seconds` of sound. With 0 it is
    /// skipped, and the other device waits in vain for a few minutes. Messages of your own that are not
    /// finished are given up.
    public func stop(goodbyeWithin seconds: Double = 30) async {
        switch phase {
        case .stopped: return
        case .idle, .starting: return finish(nil)
        case .running:
            let limit = UInt64(max(0, min(seconds, 600)) * 1_000)
            phase = .closing(until: (link?.tick ?? 0) + limit)
        case .closing, .draining: break
        }
        await withCheckedContinuation { stopWaiters.append($0) }
    }

    // MARK: - The work

    /// Serves the link about 100 times a second until the messenger has stopped or is let go.
    private func pump() {
        Task.detached { [weak self] in
            while await self?.update() == true {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }

    /// Does the work that is due. False once the messenger has stopped.
    @discardableResult
    func update() -> Bool {
        guard let link, phase != .stopped else { return phase != .stopped && phase != .idle }
        let healthy = link.service()
        // First what happened and arrived, then what went wrong.
        while let event = link.nextEvent() {
            handle(event, link)
            if phase == .stopped { return false }
        }
        takeMessages(link)
        queueCancels()
        if let problem = sound.problem() ?? stalled(link) {
            finish(.soundStopped(problem))
        } else if link.hasFailed || !healthy && link.isStopped && phase == .running {
            finish(.link("the link failed"))
        } else if queue.count > Self.maxUnreadEvents {
            finish(.eventsNotRead)
        } else {
            goOnStopping(link)
        }
        return phase != .stopped
    }

    /// The sound clock moves only while audio runs. With real sound, five seconds without it is a failure.
    private func stalled(_ link: MessengerLink) -> String? {
        guard sound.needsPump else { return nil }
        let clock = link.tick
        if clock != lastClock {
            lastClock = clock
            lastClockChange = Date()
            return nil
        }
        return Date().timeIntervalSince(lastClockChange) > 5 ? "the microphone and speaker went silent" : nil
    }

    private func goOnStopping(_ link: MessengerLink) {
        if case .closing(let end) = phase {
            if link.isConnectionOpen && link.tick < end {
                if !disconnectQueued { disconnectQueued = link.disconnect() }
                return
            }
            phase = .draining(until: link.tick + Self.drainMilliseconds)
        }
        if case .draining(let end) = phase {
            if !stopQueued {
                stopQueued = link.stop()  // carried out in the next update
            } else if link.isStopped || link.tick >= end {
                finish(nil)
            }
        }
    }

    private func finish(_ failure: Failure?) {
        phase = .stopped
        link?.close()
        link = nil
        let unheard: Outcome = failure == nil ? .cancelled : .notDelivered(.connectionEnded)
        for (command, send) in sends.sorted(by: { $0.key < $1.key }) {
            sends[command] = nil
            queue.add(.sent(send.id, send.maybeHeard ? .unconfirmed : unheard))
        }
        endConnection()
        if let failure { queue.add(.failed(failure)) }
        queue.add(.stopped)
        queue.finish()
        for waiter in stopWaiters { waiter.resume() }
        stopWaiters = []
    }

    private func endConnection() {
        guard let ended = connection else { return }
        connection = nil
        queue.add(.disconnected(ended))
    }

    private func queueCancels() {
        guard let link else { return }
        for (command, send) in sends
        where send.cancelRequested && !send.cancelQueued && send.transfer != 0 {
            sends[command]?.cancelQueued = link.cancel(send.transfer)
        }
    }

    /// Messages are read from the link's own store, so a lost event cannot lose one. While too many wait to
    /// be read, the rest stay there, and the link tells the other device when it is full.
    private func takeMessages(_ link: MessengerLink) {
        while queue.messages < Self.maxUnreadMessages, let message = link.nextMessage() {
            queue.add(
                .received(
                    message.bytes, from: Connection(id: message.connection, peer: Peer(id: message.peer))))
        }
    }

    private func handle(_ event: MessengerLink.Event, _ link: MessengerLink) {
        switch event {
        case .peerFound(let id):
            if peers.insert(Peer(id: id)).inserted { queue.add(.peerFound(Peer(id: id))) }
        case .peerLost(let id):
            if peers.remove(Peer(id: id)) != nil { queue.add(.peerLost(Peer(id: id))) }
        case .connected(let id, let peer):
            let new = Connection(id: id, peer: Peer(id: peer))
            guard new != connection else { return }
            endConnection()
            connection = new
            if peers.insert(new.peer).inserted { queue.add(.peerFound(new.peer)) }
            queue.add(.connected(new))
        case .disconnected(let id):
            takeMessages(link)  // what it brought comes before its end
            if connection?.id == id { endConnection() }
        case .sending(let command, let transfer, let started):
            sends[command]?.transfer = transfer
            if started { sends[command]?.maybeHeard = true }
        case .sent(let command, let outcome):
            guard let send = sends.removeValue(forKey: command) else { return }
            queue.add(.sent(send.id, outcome))
        case .refused(let command, let reason):
            if let send = sends.removeValue(forKey: command) {
                queue.add(.sent(send.id, .notDelivered(MessengerLink.reason(reason))))
            } else if command == startCommand {
                finish(.link("it refused to start"))
            }
        case .eventsLost:
            // What was lost could be a connection's end or a message's outcome, which never come again.
            finish(.link("it lost events"))
        }
    }
}

extension SoundMessenger.Configuration.Device {
    /// What this device is, by its system.
    public static var platform: Self {
        #if os(iOS)
            .phone
        #else
            .computer
        #endif
    }
}
