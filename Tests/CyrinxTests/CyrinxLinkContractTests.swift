import CCyrinx
import Foundation
import Testing

/// Counts allocator calls; used to show the link allocates only in create.
final class CountingAllocator: @unchecked Sendable {
    var allocations = 0
    var releases = 0
    var table = cyrinx_link_allocator_t()

    init() {
        table.allocate = { context, size in
            Unmanaged<CountingAllocator>.fromOpaque(context!).takeUnretainedValue().allocations += 1
            return malloc(size)
        }
        table.release = { context, pointer in
            Unmanaged<CountingAllocator>.fromOpaque(context!).takeUnretainedValue().releases += 1
            free(pointer)
        }
        table.context = Unmanaged.passUnretained(self).toOpaque()
    }
}

private func validConfig() -> cyrinx_link_config_t {
    var config = cyrinx_link_config_t.defaults
    config.random_seed = 9
    config.tx_profile_id = 12
    config.rx_profile_id = 14
    return config
}

private func createStatus(_ edit: (inout cyrinx_link_config_t) -> Void) -> Int32 {
    var config = validConfig()
    edit(&config)
    var link: OpaquePointer?
    let status = cyrinx_link_create(&config, &link)
    cyrinx_link_destroy(link)
    return status
}

@Suite("Live link: API contract")
struct CyrinxLinkContractTests {
    @Test("Layouts are the declared sizes")
    func layouts() {
        #expect(MemoryLayout<cyrinx_link_config_t>.size == Int(CYRINX_LINK_CONFIG_V1_SIZE))
        #expect(MemoryLayout<cyrinx_link_event_t>.size == Int(CYRINX_LINK_EVENT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_link_mailbox_entry_t>.size == Int(CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE))
        #expect(MemoryLayout<cyrinx_link_snapshot_t>.size == Int(CYRINX_LINK_SNAPSHOT_V1_SIZE))
    }

    @Test("Create refuses every invalid configuration")
    func createValidation() {
        #expect(createStatus { _ in } == CYRINX_STATUS_OK)
        // swiftlint:disable trailing_comma
        let invalid: [(String, (inout cyrinx_link_config_t) -> Void)] = [
            ("zero seed", { $0.random_seed = 0 }),
            ("small struct", { $0.struct_size = 8 }),
            ("abi version", { $0.abi_version = 9 }),
            ("bearer", { $0.bearer = 7 }),
            ("channels", { $0.channel_count = 3 }),
            ("service id", { $0.service_id = 0x10000 }),
            ("message size zero", { $0.max_message_bytes = 0 }),
            ("message size", { $0.max_message_bytes = CYRINX_LINK_MAX_MESSAGE_BYTES + 1 }),
            ("outbound", { $0.outbound_capacity = CYRINX_LINK_MAX_OUTBOUND + 1 }),
            ("mailbox", { $0.mailbox_capacity = 0 }),
            ("events", { $0.event_capacity = CYRINX_LINK_MAX_EVENTS + 1 }),
            ("commands", { $0.command_capacity = 0 }),
            ("attempts", { $0.connect_attempts = 0 }),
            ("duration zero", { $0.receipt_timeout_ticks = 0 }),
            ("duration huge", { $0.turn_guard_ticks = .max }),
            ("pad", { $0.lead_in_samples = CYRINX_STREAM_TX_MAX_PAD_SAMPLES + 1 }),
            ("reserved", { $0.reserved1 = 1 }),
        ]
        // swiftlint:enable trailing_comma
        for (name, edit) in invalid {
            #expect(createStatus(edit) == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "\(name)")
        }
        #expect(createStatus { $0.tx_profile_id = 999 } == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(createStatus { $0.rx_profile_id = 0 } == CYRINX_STATUS_ERR_NOT_FOUND)
        // The largest message fits 32 frames of either desk profile (profile 14: 32 x 2778 bytes).
        #expect(
            createStatus {
                $0.tx_profile_id = 14
                $0.max_message_bytes = CYRINX_LINK_MAX_MESSAGE_BYTES
            } == CYRINX_STATUS_OK)
        var link: OpaquePointer?
        #expect(cyrinx_link_create(nil, &link) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var config = validConfig()
        #expect(cyrinx_link_create(&config, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    @Test("Every MFSK geometry is accepted with the other settings at their defaults")
    func everyGeometryCreates() {
        let geometries =
            [CYRINX_CONTROL_GEOMETRY_S120_K45, CYRINX_CONTROL_GEOMETRY_S240_K165]
            + [CYRINX_CONTROL_GEOMETRY_S360_K285]
        for geometry in geometries {
            #expect(
                createStatus {
                    $0.bearer = CYRINX_LINK_BEARER_MFSK
                    $0.control_geometry = geometry
                } == CYRINX_STATUS_OK, "geometry \(geometry)")
        }
        // A guard so long that a full turn exceeds the longest lease: usable only one way, but accepted.
        #expect(
            createStatus {
                $0.bearer = CYRINX_LINK_BEARER_FRAME
                $0.turn_guard_ticks = 12_000
                $0.establish_timeout_ticks = 240_000
            } == CYRINX_STATUS_OK)
        // Too little silence for even a one-frame turn is still refused.
        #expect(
            createStatus {
                $0.bearer = CYRINX_LINK_BEARER_FRAME
                $0.establish_timeout_ticks = 60_000
            } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    @Test("Every entry point refuses NULL and impossible arguments without side effects")
    func nullArguments() throws {
        let end = try LinkEndpoint(name: "A") { liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 14) }
        var sample: Float = 0
        #expect(cyrinx_link_push_capture(nil, &sample, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_push_capture(end.link, nil, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_push_capture(end.link, nil, 0) == CYRINX_STATUS_OK)
        #expect(cyrinx_link_render(nil, &sample, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_render(end.link, nil, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_render(end.link, nil, 0) == CYRINX_STATUS_OK)
        #expect(cyrinx_link_declare_gap(nil, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        // A gap that would carry the capture clock past 2^62 is refused and changes nothing.
        #expect(cyrinx_link_declare_gap(end.link, UInt64.max) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_declare_gap(end.link, (1 << 62) + 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(end.snapshot().captured_samples == 0)
        #expect(cyrinx_link_service(nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_start(nil, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_stop(nil, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_cancel(nil, 1, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_send(end.link, nil, 1, 0, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            cyrinx_link_send(end.link, nil, 0, 0, nil) == CYRINX_STATUS_OK, "an empty message is a message")
        var byte: UInt8 = 1
        #expect(cyrinx_link_send(end.link, &byte, 1, 0x80, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        let big = [UInt8](repeating: 0, count: 4097)
        #expect(
            big.withUnsafeBufferPointer { cyrinx_link_send(end.link, $0.baseAddress, $0.count, 0, nil) }
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var event = cyrinx_link_event_t()
        #expect(cyrinx_link_poll_event(end.link, &event) == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "no prefix")
        #expect(cyrinx_link_poll_event(nil, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var snapshot = cyrinx_link_snapshot_t()
        #expect(cyrinx_link_snapshot(end.link, &snapshot) == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "no prefix")
        #expect(cyrinx_link_claim(end.link, 0, nil, 0, nil) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_link_claim(end.link, 1, nil, 4, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        cyrinx_link_destroy(nil)
    }

    @Test("The command queue is bounded and a send before a connection is rejected, not queued")
    func commandsAndRejection() throws {
        let end = try LinkEndpoint(name: "A") {
            liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 14)
            $0.command_capacity = 2
        }
        var first: UInt64 = 0
        var byte: UInt8 = 7
        #expect(cyrinx_link_send(end.link, &byte, 1, 0, &first) == CYRINX_STATUS_OK)
        #expect(cyrinx_link_start(end.link, nil) == CYRINX_STATUS_OK)
        #expect(cyrinx_link_stop(end.link, nil) == CYRINX_STATUS_ERR_BUSY)
        end.service()
        let rejected = try #require(end.events.first { $0.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED })
        #expect(rejected.command == first && rejected.reason == CYRINX_LINK_REASON_NOT_CONNECTED)
        #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_TRANSFER }, "no transfer was created")
        #expect(
            end.events.contains {
                $0.kind == CYRINX_LINK_EVENT_LIFECYCLE
                    && $0.state == CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue
            })
        let unknown = end.cancel(42)
        end.service()
        #expect(
            end.events.contains {
                $0.command == unknown && $0.reason == CYRINX_LINK_REASON_UNKNOWN_TRANSFER
            })
    }

    @Test("A full event queue drops events, counts them and says so once there is room")
    func eventOverflow() throws {
        let end = try LinkEndpoint(name: "A") {
            liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 14)
            $0.event_capacity = 2
        }
        var byte: UInt8 = 1
        for _ in 0..<5 { _ = cyrinx_link_send(end.link, &byte, 1, 0, nil) }
        _ = cyrinx_link_service(end.link)  // five rejections into a queue of two
        var event = cyrinx_link_event_t()
        event.struct_size = CYRINX_LINK_EVENT_V1_SIZE
        event.abi_version = CYRINX_LINK_ABI_VERSION
        var polled: [cyrinx_link_event_t] = []
        while cyrinx_link_poll_event(end.link, &event) == CYRINX_STATUS_OK { polled.append(event) }
        // The loss report takes the first slot that polling frees.
        // swiftlint:disable trailing_comma
        #expect(
            polled.map(\.kind) == [
                CYRINX_LINK_EVENT_COMMAND_REJECTED, CYRINX_LINK_EVENT_COMMAND_REJECTED,
                CYRINX_LINK_EVENT_EVENTS_LOST,
            ])
        // swiftlint:enable trailing_comma
        #expect(polled.last?.value == 3)
        #expect(end.snapshot().events_dropped == 3)
    }

    @Test("Through an injected allocator: everything at create, nothing while running, all released")
    func allocatorOnlyAtCreate() throws {
        let allocator = CountingAllocator()
        var config = validConfig()
        withUnsafePointer(to: &allocator.table) { config.allocator = $0 }
        var link: OpaquePointer?
        try #require(
            withUnsafePointer(to: &allocator.table) { table in
                config.allocator = table
                return cyrinx_link_create(&config, &link)
            } == CYRINX_STATUS_OK)
        let afterCreate = allocator.allocations
        #expect(afterCreate > 0)
        _ = cyrinx_link_start(link, nil)
        var out = [Float](repeating: 0, count: 4800)
        for _ in 0..<200 {  // 20 s: start, beacons, its own echo decoded
            _ = out.withUnsafeMutableBufferPointer { cyrinx_link_render(link, $0.baseAddress, $0.count) }
            _ = out.withUnsafeBufferPointer { cyrinx_link_push_capture(link, $0.baseAddress, $0.count) }
            _ = cyrinx_link_service(link)
        }
        #expect(allocator.allocations == afterCreate)
        cyrinx_link_destroy(link)
        #expect(allocator.releases == allocator.allocations)
    }

    @Test("Noise, NaN, infinities and silence alone produce no peer and no transfer")
    func garbageCapture() throws {
        let end = try LinkEndpoint(name: "A") { liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 14) }
        end.start()
        var state: UInt64 = 1
        for step in 0..<1500 {  // 30 s
            end.render(960)
            var chunk = [Float](repeating: 0, count: 960)
            for k in 0..<960 {
                state = state &* 6_364_136_223_846_793_005 &+ 1
                chunk[k] = Float(Int64(bitPattern: state) >> 40) / Float(1 << 23)
            }
            if step % 50 == 0 {
                chunk[3] = .nan
                chunk[7] = .infinity
                chunk[9] = -.infinity
            }
            end.capture(chunk)
            end.service()
        }
        #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_PEER_FOUND })
        #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_TRANSFER })
        #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_CONNECTION })
    }

    @Test("A link alone hears only itself: the position gate drops every own frame, no peer appears")
    func selfReceptionIgnored() throws {
        let end = try LinkEndpoint(name: "A") {
            liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 12)  // it can decode its own frames
        }
        try runAlone(end, selfDelay: 300, seconds: 40)
        let s = end.snapshot()
        #expect(s.self_frames_gated >= 2, "it transmitted and heard itself")
        #expect(s.self_frames_by_id == 0)
        #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_PEER_FOUND })
        #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_CONNECTION })
    }

    @Test("An echo arriving after the gate's margin is still recognised as our own, by sender id")
    func lateSelfEchoCaughtById() throws {
        let end = try LinkEndpoint(name: "A") {
            liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 12)
            $0.self_gate_margin_samples = 0
        }
        let frame = linkProfileSizes(12).frameSamples
        try runAlone(end, selfDelay: frame + 48000, seconds: 40)
        let s = end.snapshot()
        #expect(s.self_frames_by_id >= 1, "the late echo passed the position gate (negative control)")
        #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_PEER_FOUND })
    }

    private func runAlone(_ end: LinkEndpoint, selfDelay: Int, seconds: Double) throws {
        end.start()
        let steps = Int(seconds * 48000) / 960
        for _ in 0..<steps {
            let start = end.rendered.count
            end.render(960)
            var chunk = [Float](repeating: 0, count: 960)
            for k in 0..<960 where start + k - selfDelay >= 0 {
                chunk[k] = 0.4 * end.rendered[start + k - selfDelay]
            }
            end.capture(chunk)
            end.service()
        }
    }
}

@Suite("Live link: events, lifecycle commands and the mailbox")
struct CyrinxLinkEventContractTests {
    @Test("With a one-event queue, the loss is reported and later events still arrive")
    func oneSlotQueue() throws {
        let end = try LinkEndpoint(name: "A") {
            liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 14)
            $0.event_capacity = 1
        }
        let start = end.start()
        _ = cyrinx_link_service(end.link)  // STARTING queued, RUNNING dropped
        var event = cyrinx_link_event_t()
        event.struct_size = CYRINX_LINK_EVENT_V1_SIZE
        event.abi_version = CYRINX_LINK_ABI_VERSION
        #expect(cyrinx_link_poll_event(end.link, &event) == CYRINX_STATUS_OK)
        #expect(event.kind == CYRINX_LINK_EVENT_LIFECYCLE && event.command == start)
        #expect(cyrinx_link_poll_event(end.link, &event) == CYRINX_STATUS_OK)
        #expect(event.kind == CYRINX_LINK_EVENT_EVENTS_LOST && event.value == 1)
        for _ in 0..<3 {
            let cancel = end.cancel(999)
            _ = cyrinx_link_service(end.link)
            #expect(cyrinx_link_poll_event(end.link, &event) == CYRINX_STATUS_OK)
            #expect(event.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED && event.command == cancel)
        }
    }

    @Test("Lifecycle events carry the command that caused them, and a no-change START is answered")
    func lifecycleCommands() throws {
        let end = try LinkEndpoint(name: "A") { liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 14) }
        let start = end.start()
        end.service()
        let states = end.events.filter { $0.kind == CYRINX_LINK_EVENT_LIFECYCLE && $0.command == start }.map(
            \.state)
        #expect(
            states == [CYRINX_SESSION_LIFECYCLE_STARTING.rawValue, CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue])
        let again = end.start()
        end.service()
        let answer = try #require(end.events.last)
        #expect(answer.kind == CYRINX_LINK_EVENT_LIFECYCLE && answer.command == again)
        #expect(answer.state == CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue)
    }

    @Test("A beacon jitter below a quarter of the interval is refused, not raised")
    func jitterRefused() {
        #expect(
            createStatus {
                $0.beacon_interval_ticks = 10000
                $0.beacon_jitter_ticks = 1
            } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            createStatus {
                $0.beacon_interval_ticks = 10000
                $0.beacon_jitter_ticks = 2500
            } == CYRINX_STATUS_OK)
    }

    @Test("mailbox_peek refuses NULL and reports an empty mailbox")
    func mailboxPeekEmpty() throws {
        let end = try LinkEndpoint(name: "A") { liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 14) }
        var transfer: UInt64 = 0
        var length = 0
        #expect(cyrinx_link_mailbox_peek(nil, &transfer, &length) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_mailbox_peek(end.link, nil, &length) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_link_mailbox_peek(end.link, &transfer, &length) == CYRINX_STATUS_ERR_NOT_FOUND)
    }
}
