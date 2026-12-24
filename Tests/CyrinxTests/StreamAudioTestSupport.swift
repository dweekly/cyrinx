import CCyrinx
import CCyrinxAudioBridge
import Foundation
import os

@testable import Cyrinx

/// Helpers for the Apple audio adapter suites (C3-14): fixture profiles, planar views of
/// generated captures, a fake audio device and a stand-in for the operating system's audio
/// threads. Nothing here touches audio hardware.
enum AudioFixture {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Profile 8 cut to four data symbols (`CyrinxStreamRXSoakTests.shortProfile`), so decodes
    /// stay cheap in debug and sanitizer builds.
    static func shortReceiveProfile() throws -> (raw: cyrinx_profile_v2_t, profile: BatchPHY.Profile) {
        guard let raw = CyrinxStreamRXSoakTests.shortProfile(symbols: 4) else {
            throw Failure(description: "short profile")
        }
        return (raw, try BatchPHY.Profile(validating: raw))
    }

    /// Planar channels of a generated capture.
    static func planar(_ capture: SRX.Capture) -> [[Float]] {
        (0..<capture.channels).map { capture.channel($0, 0..<capture.sampleFrames) }
    }

    /// The decision fields a delivered frame shares with the batch decoder.
    static func decision(_ frame: StreamReceiver.Frame) -> SRX.Decision {
        SRX.Decision(
            status: frame.status, payload: frame.payload, mask: frame.blockValidity,
            receiver: frame.selectedReceiver, reason: frame.selectionReason,
            blocksOk: frame.status == CYRINX_STATUS_OK ? frame.blocksOK : 0)
    }

    /// Calls `body` with one pointer per channel, each offset by `offset` frames.
    static func withPlanar<T>(
        _ channels: [[Float]], offset: Int, _ body: (UnsafeBufferPointer<UnsafePointer<Float>?>) throws -> T
    ) rethrows -> T {
        func nest(_ index: Int, _ pointers: [UnsafePointer<Float>?]) throws -> T {
            if index == channels.count { return try pointers.withUnsafeBufferPointer(body) }
            return try channels[index].withUnsafeBufferPointer {
                try nest(index + 1, pointers + [$0.baseAddress! + offset])
            }
        }
        return try nest(0, [])
    }

    /// Feeds `channels` to the C capture entry in `chunks`, with device times starting at
    /// `startTime` when given. Returns the device time after the last frame.
    @discardableResult
    static func capture(
        bridge: OpaquePointer, _ channels: [[Float]], chunks: [Int], startTime: Double? = nil
    ) -> Double {
        var offset = 0
        for chunk in chunks {
            let time = (startTime ?? 0) + Double(offset)
            withPlanar(channels, offset: offset) { pointers in
                _ = cyrinx_audio_bridge_capture(
                    bridge, pointers.baseAddress, UInt32(pointers.count), chunk, time,
                    startTime == nil ? 0 : 1)
            }
            offset += chunk
        }
        return (startTime ?? 0) + Double(offset)
    }

    /// Renders `total` frames through the C render entry in `chunks` into `outputs` channels.
    static func render(bridge: OpaquePointer, outputs: Int, chunks: [Int]) -> [[Float]] {
        let largest = max(chunks.max() ?? 1, 1)
        let buffers = (0..<outputs).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: largest) }
        defer { buffers.forEach { $0.deallocate() } }
        var result = [[Float]](repeating: [], count: outputs)
        let pointers: [UnsafeMutablePointer<Float>?] = buffers
        for chunk in chunks {
            pointers.withUnsafeBufferPointer {
                _ = cyrinx_audio_bridge_render(bridge, $0.baseAddress, UInt32(outputs), chunk)
            }
            for channel in 0..<outputs {
                result[channel] += UnsafeBufferPointer(start: buffers[channel], count: chunk)
            }
        }
        return result
    }

    /// Runs `work` on a new thread, standing in for an operating-system audio thread, and
    /// resumes when it returns. The bridge crosses as an address, as it crosses a Core Audio
    /// refCon.
    static func onAudioThread(_ work: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let thread = Thread {
                work()
                done.resume()
            }
            thread.start()
        }
    }

    static func description(rate: Double = 48_000, channels: Int, name: String = "fake")
        -> AudioDeviceDescription
    {
        AudioDeviceDescription(
            name: name, uid: name, sampleRate: rate, channelCount: channels,
            stereoChannels: channels >= 2 ? [0, 1] : [], transport: "virtual")
    }
}

/// State shared between a test and its fake device. The device belongs to the link's actor;
/// the test reaches it only through this lock-protected wire.
final class FakeWire: Sendable {
    struct State {
        var input: AudioDeviceDescription?
        var output: AudioDeviceDescription?
        var interruption = StreamAudioInterruption.none
        var failStart = false
        /// The bridge while IO runs; nil when stopped.
        var bridgeAddress: Int?
        /// The bridge notices go to; kept while stopped, as a session observer outlives IO.
        var noticeAddress: Int?
        var starts = 0
        /// Starts tried, refused ones included.
        var attempts = 0
        var stops = 0
        var relinquishes = 0
        /// Notice bits the device posts from inside `stop()`, as a session observer might while
        /// the link shuts down.
        var postOnStop: UInt32 = 0
        var lastRoute: StreamAudioRoute?
        var latency: StreamAudioLatency?
    }

    let state: OSAllocatedUnfairLock<State>

    init(input: AudioDeviceDescription?, output: AudioDeviceDescription?) {
        state = OSAllocatedUnfairLock(initialState: State(input: input, output: output))
    }

    var bridge: OpaquePointer? {
        let address = state.withLock { $0.bridgeAddress }
        return address.flatMap { OpaquePointer(bitPattern: $0) }
    }

    /// Posts notice bits as a Core Audio listener or session observer would.
    func post(_ bits: UInt32) {
        let address = state.withLock { $0.noticeAddress }
        guard let bridge = address.flatMap({ OpaquePointer(bitPattern: $0) }) else { return }
        cyrinx_audio_bridge_post_notice(bridge, bits)
    }
}

/// A device double: IO is whatever the test drives through the wire's bridge address.
final class FakeAudioDevice: StreamAudioDevice {
    let wire: FakeWire

    init(_ wire: FakeWire) { self.wire = wire }

    func defaultInput() throws(StreamAudioError) -> AudioDeviceDescription? {
        wire.state.withLock { $0.input }
    }
    func defaultOutput() throws(StreamAudioError) -> AudioDeviceDescription? {
        wire.state.withLock { $0.output }
    }
    var interruption: StreamAudioInterruption { wire.state.withLock { $0.interruption } }
    func latency() -> StreamAudioLatency? { wire.state.withLock { $0.latency } }
    func relinquish() { wire.state.withLock { $0.relinquishes += 1 } }

    func start(bridge: OpaquePointer, route: StreamAudioRoute, input: Bool, output: Bool)
        throws(StreamAudioError)
    {
        let address = Int(bitPattern: bridge)
        let refuse = wire.state.withLock { state -> Bool in
            state.attempts += 1
            if state.failStart { return true }
            state.bridgeAddress = address
            state.noticeAddress = address
            state.starts += 1
            state.interruption = .none
            state.lastRoute = route
            return false
        }
        if refuse { throw .coreAudio(call: "fake start", status: -50) }
    }

    func stop() {
        let bits = wire.state.withLock { state -> UInt32 in
            state.stops += 1
            state.bridgeAddress = nil
            return state.postOnStop
        }
        if bits != 0 { wire.post(bits) }
    }
}

/// Reads a link's events until `done` holds, or until a watchdog closes the link.
struct EventReader {
    var iterator: AsyncStream<StreamAudioEvent>.Iterator
    var seen: [StreamAudioEvent] = []

    init(_ link: StreamAudioLink) { iterator = link.events.makeAsyncIterator() }

    /// Returns the events read in this call; stops early if the stream ends.
    mutating func read(until done: ([StreamAudioEvent]) -> Bool) async -> [StreamAudioEvent] {
        var batch: [StreamAudioEvent] = []
        while !done(batch), let event = await iterator.next() {
            batch.append(event)
            seen.append(event)
        }
        return batch
    }
}

extension Array where Element == StreamAudioEvent {
    var frames: [StreamReceiver.Frame] {
        compactMap { if case .frame(let frame) = $0 { return frame } else { return nil } }
    }
    var gaps: [StreamReceiver.Gap] {
        compactMap { if case .gap(let gap) = $0 { return gap } else { return nil } }
    }
    var transmits: [StreamTransmitter.Event] {
        compactMap { if case .transmit(let event) = $0 { return event } else { return nil } }
    }
    var states: [StreamAudioState] {
        compactMap { if case .state(let state) = $0 { return state } else { return nil } }
    }
}

/// Rendered output handed back from the render thread.
final class OutputBox: Sendable {
    private let lock = OSAllocatedUnfairLock<[[Float]]>(initialState: [])
    func set(_ value: [[Float]]) { lock.withLock { $0 = value } }
    func get() -> [[Float]] { lock.withLock { $0 } }
}

/// A count one thread updates and another polls.
final class LatestCount: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: UInt64(0))
    func set(_ value: UInt64) { count.withLock { $0 = value } }
    func get() -> UInt64 { count.withLock { $0 } }
}

/// A flag one thread sets once and another polls.
final class Atomicish: Sendable {
    private let flag = OSAllocatedUnfairLock(initialState: false)
    func set() { flag.withLock { $0 = true } }
    func get() -> Bool { flag.withLock { $0 } }
}
