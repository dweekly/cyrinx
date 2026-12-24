import Foundation

extension SoundMessenger {
    public struct Configuration: Sendable, Equatable {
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
        /// The other device confirmed that it holds the whole message. That does not say its app has read
        /// it, and a confirmation can be faked.
        case delivered
        /// The other device does not have the whole message.
        case notDelivered(Reason)
        /// Nobody can tell. **It may have arrived, so sending it again can deliver it twice.**
        case unconfirmed
        /// It was given up, by `cancel` or `stop`, before any of it was played.
        case cancelled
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
}

extension SoundMessenger.Configuration {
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

extension SoundMessenger.Outcome {
    public enum Reason: Sendable, Equatable {
        case connectionEnded
        /// The other device refused it. It may have too many messages waiting to be read, or it gave up on
        /// putting this one together.
        case refused
        /// Parts of it were still missing when the retries ran out.
        case incomplete
        /// Anything else, with the number the C library gave (`CYRINX_LINK_REASON_*`).
        case other(UInt32)
    }
}
