import Foundation

extension SoundMessenger {
    /// What you can choose. The defaults suit a first try.
    public struct Configuration: Sendable, Equatable {
        /// What this device is. The default goes by the system the app runs on.
        public var device: Device
        /// The largest message to send or accept, from 1 to 65,536 bytes; 32,768 unless you change it. A
        /// message has to fit the limits of both devices, so raise it on both. Two devices with different
        /// limits still connect.
        public var maxMessageBytes: Int
        /// The speakers to play from. One can carry better than two, because two reach the other device at
        /// slightly different times. Which one is better depends on where the devices stand. With `both`,
        /// both play the same sound.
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
        /// The messenger it belongs to: the numbers of two messengers can be the same.
        let owner: UUID
    }

    /// Names one message you send, so that its `Outcome` can be matched to it.
    public struct SendID: Sendable, Hashable {
        private let id = UUID()
        public init() {}
    }

    /// How a message you sent ended.
    public enum Outcome: Sendable, Equatable {
        /// The other device confirmed that it accepted the whole message after checking it for errors. That
        /// does not say that its app has read it, and a confirmation can be faked.
        case delivered
        /// Delivery failed, as far as this device can tell, and normally the other app gets nothing. That
        /// rests on what the other device sent back, which can be faked. If getting a message twice would
        /// matter, put an identifier in it.
        case notDelivered(Reason)
        /// Nobody can tell. **It may have arrived, so sending it again can deliver it twice.**
        case unconfirmed
        /// It was given up, by `cancel` or `stop`, before any of it was played, so nobody heard it.
        case cancelled
    }

    /// Why a messenger ended by itself. The texts are for a log, not for the person. To go on, make a new
    /// messenger.
    public enum Failure: Error, Sendable, Equatable {
        /// The microphone or speaker stopped working, for example because it was unplugged, its sample rate
        /// was changed, or the system stopped running it. A quiet room is not a failure.
        case soundStopped(String)
        /// More than 1,024 events were waiting to be read.
        case eventsNotRead
        /// The C library failed or refused to start.
        case link(String)
    }

    /// One thing that happened, as `events` gives it to you. An app needs at least `connected`, `received`,
    /// `sent` and `failed`.
    public enum Event: Sendable, Equatable {
        /// A device was heard. You may show it in a list, or ignore this: the messenger connects by itself.
        case peerFound(Peer)
        /// That device has not been heard for about 90 seconds, too many others were heard since, or the
        /// messenger is stopping. A connection with it can still be open: only `disconnected` tells you that
        /// one ended.
        case peerLost(Peer)
        /// Now you can send. There is one connection at a time.
        case connected(Connection)
        /// The connection ended: a device said goodbye, or nothing was heard for two and a half minutes,
        /// sometimes less. The messenger goes on looking for a device, which may be a different one, unless
        /// it is stopping.
        case disconnected(Connection)
        /// A whole message arrived and passed the error checks. Anyone could have sent it, so check what it
        /// says before you use it. It can come shortly after its connection ended.
        case received(Data, from: Connection)
        /// Comes exactly once for every message that `send` accepted.
        case sent(SendID, Outcome)
        /// The messenger ended by itself. `stopped` follows.
        case failed(Failure)
        /// The last event.
        case stopped
    }

    /// Why `start` did not work. `localizedDescription` says it in English.
    public enum StartError: Error, Sendable, Equatable, LocalizedError {
        /// This messenger was started before. Make a new one.
        case alreadyStarted
        /// The person, or a rule on this Mac, does not let the app use the microphone. The system asks only
        /// once; after that it can be changed only in its privacy settings.
        case microphoneRefused
        /// The microphone or speaker can't be opened as needed, for example at 48,000 samples a second. The
        /// text says why.
        case soundUnavailable(String)
        /// Live sound works only on a Mac for now, not on an iPhone.
        case notSupportedHere
        /// `maxMessageBytes` is out of range.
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

    /// Why `send` refused a message. Nothing of it was sent. `localizedDescription` says it in English.
    public enum SendError: Error, Sendable, Equatable, LocalizedError {
        /// That connection has ended, the messenger is not running, or the connection is another messenger's.
        /// Nothing was sent, also not to a device that has connected since. While the messenger runs, wait
        /// for the next `connected`.
        case notConnected
        /// A message needs at least one byte.
        case empty
        /// Longer than this messenger's `maxMessageBytes`, which is `limit`.
        case tooLong(limit: Int)
        /// Too many messages are still on their way: 7, as a rule. Wait for a `sent` event.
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
}

extension SoundMessenger.Configuration {
    /// What this device is. It decides which kind of sound carries long messages; every device
    /// listens for both kinds.
    public enum Device: Sendable, Equatable {
        /// Speakers that can play very high notes, as in a Mac.
        case computer
        /// The smaller speaker of a phone.
        case phone
    }

    /// Which of the Mac's speakers play.
    public enum Speakers: Sendable, Equatable {
        case both
        case left
        case right
    }
}

extension SoundMessenger.Configuration.Device {
    /// What this device is, by its system: a phone on iOS, otherwise a computer.
    public static var platform: Self {
        #if os(iOS)
            .phone
        #else
            .computer
        #endif
    }
}

extension SoundMessenger.Outcome {
    /// Why a message was not delivered.
    public enum Reason: Sendable, Equatable {
        /// The connection ended before delivery was complete. The next connection may be with somebody else,
        /// so make sure of that before you send this again.
        case connectionEnded
        /// The other device refused it. It may have too many messages waiting to be read, or it could not
        /// finish or verify this one. Which it was is not known here. A message longer than the other device
        /// accepts is not refused but ignored, and can end as `unconfirmed`.
        case refused
        /// Parts of it were still missing when the retries ran out.
        case incomplete
        /// Anything else, with the number the C library gave (`CYRINX_LINK_REASON_*`).
        case other(UInt32)
    }
}
