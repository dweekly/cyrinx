#if os(macOS) || os(iOS)
    import CCyrinx
    import Cyrinx
    import CyrinxChatLive
    import Foundation

    /// This device's end of a live chat: a C link on the Mac's default input and output devices, or on an
    /// iPhone's built-in microphone and speaker. Plays and records sound once created. On an iPhone it takes
    /// over the app's audio session and needs the microphone permission first.
    public enum DeviceLiveLink {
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

        /// What this kind of device sends and listens for.
        static var profiles: ChatLinkProfiles {
            #if os(macOS)
                return .mac
            #else
                return .phone
            #endif
        }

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
                profiles: profiles, channels: route.captureChannels.count, seed: seed)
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
            #if os(iOS)
                port.watchAudio { audioProblem(notices: audio.takeNotices()) }
                port.audioReport = audio.sessionReport()?.summary
            #endif
            return port
        }

        /// Why a session on an iPhone cannot go on, from what its audio session announced; nil when it can.
        /// Nothing here restarts the audio: the link's clock stood still meanwhile, so the person starts again.
        static func audioProblem(notices: UInt32) -> String? {
            // CYRINX_AUDIO_BRIDGE_NOTICE_*: route 1, rate 2, overload 4, interruption 8, device lost 16.
            if notices & 24 != 0 { return "A call, an alarm or another app took over the sound." }
            if notices & 3 != 0 { return "The microphone or speaker changed. Disconnect headphones." }
            return nil
        }
    }
#endif
