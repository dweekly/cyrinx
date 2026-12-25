import Foundation

#if os(macOS)
    import AVFoundation
    import Cyrinx
#endif

/// What carries a messenger's sound: a Mac's microphone and speaker, or the joined pair.
protocol MessengerSound: Sendable {
    /// Whether the messenger has to serve its link by itself, against the real clock.
    var needsPump: Bool { get }
    func askPermission() async throws
    /// Chooses the devices and says how many microphones there are.
    func prepare() throws -> Int
    /// Starts the sound. The link must stay until `detach`.
    func attach(_ link: MessengerLink) throws
    /// Stops the sound. When it returns, nothing uses the link any more.
    func detach()
    /// Why the sound can't go on, or nil.
    func problem() -> String?
}

func platformSound(speakers: SoundMessenger.Configuration.Speakers) -> any MessengerSound {
    #if os(macOS)
        MacSound(speakers: speakers)
    #else
        NoSound()
    #endif
}

#if os(macOS)
    /// The Mac's default microphone and speaker. Called by one messenger, one call at a time.
    final class MacSound: MessengerSound, @unchecked Sendable {
        let needsPump = true
        private let speakers: SpeakerRouting
        private var route: StreamAudioRoute?
        private var audio: LiveLinkAudioIO?

        init(speakers: SoundMessenger.Configuration.Speakers) {
            switch speakers {
            case .both: self.speakers = .both
            case .left: self.speakers = .left
            case .right: self.speakers = .right
            }
        }

        func askPermission() async throws {
            let granted =
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: true
                case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
                default: false
                }
            if !granted { throw SoundMessenger.StartError.microphoneRefused }
        }

        func prepare() throws -> Int {
            do {
                let route = try LiveLinkAudioIO.plan(speakers: speakers, capture: .automatic)
                self.route = route
                return route.captureChannels.count
            } catch { throw SoundMessenger.StartError.soundUnavailable("\(error)") }
        }

        func attach(_ link: MessengerLink) throws {
            guard let route else { throw SoundMessenger.StartError.soundUnavailable("no route was chosen") }
            do {
                let audio = try LiveLinkAudioIO(link: link.pointer, route: route)
                try audio.start()
                self.audio = audio
            } catch { throw SoundMessenger.StartError.soundUnavailable("\(error)") }
        }

        func detach() {
            audio?.stop()
            audio = nil
        }

        func problem() -> String? {
            guard let notices = audio?.takeNotices() else { return nil }
            // CYRINX_AUDIO_BRIDGE_NOTICE_RATE and _DEVICE_LOST. Overload costs a few samples, and a new
            // default device leaves the one in use running.
            if notices & 16 != 0 { return "the microphone or speaker was unplugged" }
            if notices & 2 != 0 { return "the sample rate of the microphone or speaker changed" }
            return nil
        }
    }
#endif

/// Systems without a sound adapter: `start` throws.
struct NoSound: MessengerSound {
    let needsPump = true
    func askPermission() async throws { throw SoundMessenger.StartError.notSupportedHere }
    func prepare() throws -> Int { throw SoundMessenger.StartError.notSupportedHere }
    func attach(_ link: MessengerLink) throws { throw SoundMessenger.StartError.notSupportedHere }
    func detach() {}
    func problem() -> String? { nil }
}

/// The perfect, silent air of `SoundMessenger.pair`: each end hears exactly what the other plays, without
/// delay, in steps of 10 ms. One task carries the sound and serves both messengers in turn, so how fast the
/// machine is does not matter. It ends when both have stopped or were let go.
final class JoinedAir: @unchecked Sendable {
    private static let step = 480  // 10 ms

    private let lock = NSLock()
    private var links: [MessengerLink?] = [nil, nil]
    private var started = [false, false]
    private var ended = [false, false]
    private var running = false  // cleared under the same lock as the last link, so no start is missed
    private weak var a: SoundMessenger?
    private weak var b: SoundMessenger?

    struct End: MessengerSound {
        let air: JoinedAir
        let side: Int
        let needsPump = false
        func askPermission() async throws {}
        func prepare() throws -> Int { 1 }
        func attach(_ link: MessengerLink) throws { air.attach(link, side) }
        func detach() { air.detach(side) }
        func problem() -> String? { nil }
    }

    func end(_ side: Int) -> End { End(air: self, side: side) }

    func connect(_ a: SoundMessenger, _ b: SoundMessenger) {
        self.a = a
        self.b = b
    }

    private func attach(_ link: MessengerLink, _ side: Int) {
        let begin: Bool = lock.withLock {
            links[side] = link
            started[side] = true
            defer { running = true }
            return !running
        }
        if begin { Task.detached { await self.run() } }
    }

    private func detach(_ side: Int) {
        lock.withLock {
            links[side] = nil
            ended[side] = true
        }
    }

    private func run() async {
        var played = [[Float]](repeating: [Float](repeating: 0, count: Self.step), count: 2)
        while true {
            let (links, bothStarted) = lock.withLock {
                running = self.links.contains { $0 != nil }
                // A new array: `attach` may write into the shared one while this one is still read.
                return ([self.links[0], self.links[1]], started[0] && started[1])
            }
            if links.allSatisfy({ $0 == nil }) { return }
            for side in 0..<2 {
                if let link = links[side] {
                    link.render(&played[side])
                } else {
                    played[side] = [Float](repeating: 0, count: Self.step)
                }
            }
            for side in 0..<2 { links[side]?.hear(played[1 - side]) }
            await a?.update()
            await b?.update()
            // Alone, one end would only race through its waiting time.
            if !bothStarted {
                try? await Task.sleep(nanoseconds: 10_000_000)
            } else {
                // Without this, a few pairs at once would keep every thread and starve their readers.
                await Task.yield()
            }
        }
    }
}
