#if os(macOS)
    import CCyrinx
    import Cyrinx
    import CyrinxChatLive
    import Foundation

    /// The Mac end of a live chat: a C link on the default input and output devices, with the same
    /// profiles as `cyrinx-air-link` (transmit 12, receive 14; the phone uses the reverse). Plays and
    /// records sound once created.
    public enum MacLiveLink {
        public struct Options: Sendable, Equatable {
            public var speakers: SpeakerRouting
            public var capture: CaptureLayout
            public var seed: UInt64?

            public init(
                speakers: SpeakerRouting = .both, capture: CaptureLayout = .automatic, seed: UInt64? = nil
            ) {
                self.speakers = speakers
                self.capture = capture
                self.seed = seed
            }
        }

        public enum Failure: Error, CustomStringConvertible {
            case route(String)
            case link(CLinkPortError)
            case audio(String)

            public var description: String {
                switch self {
                case .route(let why): return "audio route refused: \(why)"
                case .link(let error): return "link create failed: \(error)"
                case .audio(let why): return "audio start failed: \(why)"
                }
            }
        }

        public static let txProfile: UInt32 = 12
        public static let rxProfile: UInt32 = 14

        /// Plans the route, creates the link and starts the audio. The returned port stops the
        /// audio before destroying the link.
        public static func makePort(_ options: Options) throws(Failure) -> CLinkPort {
            let route: StreamAudioRoute
            do {
                route = try LiveLinkAudioIO.plan(speakers: options.speakers, capture: options.capture)
            } catch { throw .route("\(error)") }
            var generator = SystemRandomNumberGenerator()
            let seed = options.seed ?? (generator.next() | 1)
            let config = CLinkPort.chatConfig(
                txProfile: txProfile, rxProfile: rxProfile, channels: route.captureChannels.count, seed: seed)
            let port: CLinkPort
            do { port = try CLinkPort(config: config) } catch { throw .link(error) }
            let audio: LiveLinkAudioIO
            do {
                audio = try LiveLinkAudioIO(link: port.link, route: route)
                try audio.start()
            } catch {
                port.shutdown()
                throw .audio("\(error)")
            }
            port.onShutdown { audio.stop() }
            return port
        }
    }
#endif
