import CyrinxChatKit
import Foundation

#if os(macOS)
    import Cyrinx

    /// App-only launch arguments for the live link (not part of CONTRACT.md 5's registry; the
    /// registry's `chat.simulated false` selects live mode). Apps/Chat/LIVE.md lists them.
    @MainActor
    enum ChatLiveLaunchArgs {
        /// Set by the speaker menu; wins over the launch argument and the saved choice.
        static var chosenSpeakers: SpeakerRouting?

        /// `-chat.speakers left|right|both`, also the key the speaker menu saves under.
        static let speakersKey = "chat.speakers"
        static let sendText = "chat.live.sendText"
        static let result = "chat.live.result"
        static let seconds = "chat.live.seconds"

        struct Bench {
            var sendText: String?
            var resultPath: String?
            var seconds: Double
        }

        static func speakers(_ defaults: UserDefaults = .standard) -> SpeakerRouting {
            chosenSpeakers ?? defaults.string(forKey: speakersKey).flatMap(SpeakerRouting.init(rawValue:))
                ?? .both
        }

        /// The bench automation, when `-chat.live.sendText` or `-chat.live.result` is given. Read
        /// from the raw arguments, not UserDefaults, so a text that looks like a property list
        /// stays text.
        static func bench(_ arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> Bench? {
            var values: [String: String] = [:]
            var iterator = arguments.makeIterator()
            while let arg = iterator.next() {
                for key in [sendText, result, seconds] where arg == "-\(key)" {
                    if let value = iterator.next() { values[key] = value }
                }
            }
            guard values[sendText] != nil || values[result] != nil else { return nil }
            let duration = values[seconds].flatMap(Double.init).flatMap {
                $0.isFinite && $0 > 0 ? min($0, 3600) : nil
            }
            return Bench(sendText: values[sendText], resultPath: values[result], seconds: duration ?? 150)
        }
    }
#endif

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
