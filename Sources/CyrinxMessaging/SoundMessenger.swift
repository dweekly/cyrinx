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
/// - **It has hardly been tried.** This one, for the Mac, has only run in simulation. The one for Android ran 14
///   times between two phones in one garage: every message arrived and was confirmed.
/// - People hear it. It plays at the volume the person has set and never changes or checks that. The two
///   devices have to hear each other, so if nothing connects, look at the volume first.
/// - It takes time. SIMULATED: a Mac and a phone needed 3 to 13 seconds to connect.
///   With real sound, the layer below this typically confirmed 40 bytes about 3 seconds
///   after sending, 700 bytes after 4 to 5 and 5,000 bytes after about 12, when nothing else was being
///   sent, between two phones lying still in one garage. Another room can be slower: show people that your
///   app is still trying.
/// - It connects by itself to a device in earshot that runs a compatible Cyrinx, one at a time. That may be a
///   stranger's, or run a different app. Begin your messages with a mark of your own, and ignore those
///   without it.
/// - It needs macOS 13. Live sound on an iPhone does not exist yet: `start` throws there.
/// - Add `NSMicrophoneUsageDescription` to your Info.plist, and tick Xcode's Audio Input box: the entitlement
///   `com.apple.security.device.microphone` for the App Sandbox, `com.apple.security.device.audio-input` for
///   the Hardened Runtime.
///
/// Read `events` for as long as the messenger runs. Received messages wait for you, but only 30: after that,
/// further ones are refused, and the other device may learn that but not why. If about a thousand other
/// events pile up, the messenger fails with `Failure.eventsNotRead`. What had arrived by the end can still be
/// read afterwards.
///
/// Call `stop` when you are done. Letting go of the last reference stops the sound at once, and the other
/// device may then never learn that its last message arrived. On a Mac the messenger goes on in the
/// background until you do either.
///
/// A messenger runs once. After `stop`, or after it failed, make a new one.
///
/// `docs/MESSAGING.md` says more, and `docs/ADD_TO_YOUR_APP.md` shows how to build it into an app and has
/// all the times.
public actor SoundMessenger {
    /// What happens, in order. Read it from one task only: a second one at the same time would take events
    /// from the first, or end at once. Events from before you began to read are kept. It ends after
    /// `stopped`.
    public nonisolated let events: AsyncStream<Event>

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
    static let maxUnreadEvents = 1024
    private static let drainMilliseconds: UInt64 = 10_000

    private let configuration: Configuration
    private let sound: any MessengerSound
    private var record: MessengerRecord
    private var phase = Phase.idle
    private var link: MessengerLink?
    private var disconnectQueued = false
    private var stopQueued = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastClock: UInt64 = 0
    private var lastClockChange = SuspendingClock.now  // stands still while the Mac sleeps, as the sound does

    /// Opens nothing and asks for nothing yet: `start` does, and it also checks the configuration.
    public init(configuration: Configuration = .init()) {
        self.init(configuration: configuration, sound: platformSound(speakers: configuration.speakers))
    }

    /// `maxUnread` is how many received messages wait to be read here before the rest stay in the link.
    init(
        configuration: Configuration, sound: any MessengerSound, maxUnread: Int = 16,
        queue: EventQueue = EventQueue()
    ) {
        self.configuration = configuration
        self.sound = sound
        record = MessengerRecord(queue: queue, maxUnread: maxUnread)
        events = AsyncStream(unfolding: { await queue.next() }, onCancel: nil)
    }

    deinit { record.end(nil, link) }

    /// Two messengers in one program that hear each other perfectly and silently, one a computer and one a
    /// phone: for a first try and for tests. No microphone and no speaker is used. Once both are started,
    /// time runs as fast as the processor allows, so stop both when you are done. Success here says nothing
    /// about real rooms, and how long it takes says nothing about real times.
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

    /// Opens the microphone and speaker and begins to look for a device. It returns once the sound runs, not
    /// once a device is found: that is the event `connected`, which never comes if nobody is in earshot.
    ///
    /// On a Mac it asks the person for the microphone if the app has not yet, so call it after they chose to
    /// use sound. It uses the microphone and speaker that are the Mac's default at that moment.
    ///
    /// Throws `StartError`, or `CancellationError` if the calling task was cancelled. After anything but
    /// `StartError.alreadyStarted` you may try again. If you call `stop` while the person is being asked, the
    /// sound never opens; this then returns without an error, or throws if the person refused.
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
            try Task.checkCancellation()
            let link = try MessengerLink(configuration: configuration, channels: sound.prepare())
            do { try sound.attach(link) } catch {
                link.close()
                throw error
            }
            link.onClose { [sound] in sound.detach() }
            self.link = link
            try Task.checkCancellation()
            guard let command = link.start() else { throw StartError.soundUnavailable("the link is busy") }
            record.startCommand = command
        } catch {
            link?.close()
            link = nil
            if phase == .starting { phase = .idle }
            throw error
        }
        phase = .running
        lastClockChange = .now
        if sound.needsPump { pump() }
    }

    /// Queues a message for the device of `connection`, and returns at once, before any of it is played. If
    /// that connection has ended, the message is not sent, even when another device has taken its place.
    ///
    /// Messages go out one at a time, in the order you queued them, so a short one waits for a long one
    /// before it. At most 7 can be on their way. Up to 238 bytes travel in one sound of about a second. A
    /// longer message is announced first. Up to 744 bytes then normally take one sound of 1.4 seconds, and up
    /// to 1,488 can take two. Anything longer, and sometimes a repeat, needs sounds of about 4 seconds.
    ///
    /// What became of it arrives as one `sent` event with the same `id`. That usually takes seconds, but it
    /// can take minutes when the other device has gone. To be sure that you know the number before that
    /// event, make the `SendID` yourself and note it first.
    ///
    /// Throws `SendError`. A message that was refused in this way was not sent and gets no event.
    @discardableResult
    public func send(_ message: Data, on connection: Connection, id: SendID = SendID()) throws -> SendID {
        guard phase == .running, let link, record.connection == connection else {
            throw SendError.notConnected
        }
        guard !message.isEmpty else { throw SendError.empty }
        guard message.count <= configuration.maxMessageBytes else {
            throw SendError.tooLong(limit: configuration.maxMessageBytes)
        }
        guard !record.isSending(id) else { throw SendError.duplicateID }
        guard record.sends.count < Self.maxWaiting, let command = link.send(message, on: connection.id) else {
            throw SendError.tooManyWaiting
        }
        record.sends[command] = .init(id: id)
        return id
    }

    /// Asks to give up a message. This cannot call it back: what was played may have been heard, and then
    /// its outcome is `unconfirmed` or even `delivered`. Its `sent` event still comes. Does nothing for a
    /// message that has ended.
    public func cancel(_ id: SendID) {
        record.cancel(id)
        if let link { record.queueCancels(link) }
    }

    /// Says goodbye, stops the sound and ends `events`. Returns when that is done. Also ends a messenger that
    /// was never started.
    ///
    /// While connected, it first tries to tell the other device, and to deliver a receipt this device still
    /// owes. It may have to wait for its turn, so that can take a while: at most `seconds` of sound, up to
    /// 600, and then up to 10 seconds more for the last sound to play out. With 0 the goodbye is
    /// skipped, and the other device can take up to two and a half minutes to notice. Messages of
    /// your own that are not finished are given up, and each still gets its `sent` event.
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
            if let failure = record.handle(event, link) {
                finish(failure)
                return false
            }
        }
        // Once stopping, everything is taken: what stays in the link is lost with it.
        record.takeMessages(link, all: phase != .running)
        record.queueCancels(link)
        if let problem = sound.problem() ?? stalled(link) {
            finish(.soundStopped(problem))
        } else if link.hasFailed || !healthy && link.isStopped && phase == .running {
            finish(.link("the link failed"))
        } else if record.queue.count > Self.maxUnreadEvents {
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
            lastClockChange = .now
            return nil
        }
        return lastClockChange.duration(to: .now) > .seconds(5)
            ? "the microphone and speaker went silent" : nil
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
        record.end(failure, link)
        link = nil
        for waiter in stopWaiters { waiter.resume() }
        stopWaiters = []
    }
}
