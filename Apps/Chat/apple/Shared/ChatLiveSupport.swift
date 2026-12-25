import Cyrinx
import CyrinxChatApp
import CyrinxChatKit
import CyrinxChatLive
import Foundation

/// App-only launch arguments for the live link (not part of CONTRACT.md 5's registry; the
/// registry's `chat.simulated false` selects live mode). Apps/Chat/LIVE.md lists them.
@MainActor
enum ChatLiveLaunchArgs {
    /// Set by the Mac's speaker menu; wins over the launch argument and the saved choice.
    static var chosenSpeakers: SpeakerRouting?

    /// `-chat.speakers left|right|both`, also the key the speaker menu saves under.
    static let speakersKey = "chat.speakers"
    /// The Android app's names (`LiveChatBench.kt`).
    static let sendText = "chat.live.sendText"
    static let result = "chat.live.result"
    static let seconds = "chat.live.seconds"
    static let sendCard = "chat.live.sendCard"
    static let sendPicture = "chat.live.sendPicture"
    static let pictureSize = "chat.live.pictureSize"
    static let pause = "chat.live.pause"
    static let expect = "chat.live.expect"

    struct Bench {
        var options: LiveChatBenchDriver.Options
        /// A result was asked for under a name that is not a plain file name (iOS): the run cannot pass.
        var resultRefused = false
    }

    static func speakers(_ defaults: UserDefaults = .standard) -> SpeakerRouting {
        chosenSpeakers ?? defaults.string(forKey: speakersKey).flatMap(SpeakerRouting.init(rawValue:))
            ?? .both
    }

    /// The bench automation, when `-chat.live.sendText` or `-chat.live.result` is given. Read
    /// from the raw arguments, not UserDefaults, so a text that looks like a property list
    /// stays text.
    static func bench(_ arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> Bench? {
        let keys = [sendText, result, seconds, sendCard, sendPicture, pictureSize, pause, expect]
        var values: [String: String] = [:]
        var iterator = arguments.makeIterator()
        while let arg = iterator.next() {
            for key in keys where arg == "-\(key)" {
                if let value = iterator.next() { values[key] = value }
            }
        }
        guard values[sendText] != nil || values[result] != nil else { return nil }
        let duration = values[seconds].flatMap(Double.init).flatMap {
            $0.isFinite && $0 > 0 ? min($0, 3600) : nil
        }
        let path = values[result].flatMap(file)
        var options = LiveChatBenchDriver.Options(
            sendText: values[sendText], resultPath: path, seconds: duration ?? 150)
        options.sendCard = values[sendCard] == "1"
        // A picture that cannot be read is refused when its turn comes, and the run fails.
        options.sendPicture = values[sendPicture].map { name in
            file(name).flatMap { FileManager.default.contents(atPath: $0) } ?? Data()
        }
        switch values[pictureSize] {
        case "large": options.pictureSize = .large
        case "medium": options.pictureSize = .medium
        default: options.pictureSize = .small
        }
        options.pauseSeconds = Double(min(max(values[pause].flatMap(Int.init) ?? 0, 0), 60_000)) / 1_000
        options.expect = min(max(values[expect].flatMap(Int.init) ?? 1, 0), 100)
        // Stays to answer when the sender of a picture asks again, which it does after 60 s.
        if options.sendPicture != nil || options.expect > 1 { options.lingerSeconds = 90 }
        return Bench(options: options, resultRefused: values[result] != nil && path == nil)
    }

    /// A Mac takes paths. An iPhone takes plain names in the app's Documents, where a computer can put and
    /// fetch files (`xcrun devicectl device copy`).
    private static func file(_ name: String) -> String? {
        #if os(macOS)
            return name
        #else
            guard name.range(of: "^[A-Za-z0-9_-][A-Za-z0-9._-]{0,95}$", options: .regularExpression) != nil
            else { return nil }
            return URL.documentsDirectory.appending(path: name).path
        #endif
    }
}

/// Stands in for the live transport when it could not be created (no audio route, for example):
/// reports why through `clientFailed` and refuses everything else.
final class UnavailableTransport: ChatTransportClient, @unchecked Sendable {
    let events: AsyncStream<ChatEvent>
    private let continuation: AsyncStream<ChatEvent>.Continuation
    private let reason: String

    init(reason: String) {
        self.reason = reason
        var captured: AsyncStream<ChatEvent>.Continuation?
        events = AsyncStream(bufferingPolicy: .bufferingNewest(512)) { captured = $0 }
        continuation = captured!
        continuation.yield(ChatEvent(eventSeq: 0, kind: .clientFailed(reason: reason)))
    }

    func start() async throws {}

    func stop() async { continuation.finish() }
    func connect(toPeer idHex: String) async throws { throw ChatSimulatedTransportError.unknownPeer }
    func disconnect() async {}
    func send(content: ChatContent) async throws -> String { throw ChatSimulatedTransportError.notConnected }
    func cancelSend(messageIdHex: String) async {}
}
