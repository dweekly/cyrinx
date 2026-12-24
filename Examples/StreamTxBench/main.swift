// Streaming-transmitter render cost on this machine (C3-10). Queues generated messages of one
// profile, prepares each frame on the control side, and renders the output in fixed-size buffers
// the way an audio callback would, timing every render call against that buffer's deadline (its
// duration at the profile's rate). Output goes to a scratch buffer that is discarded: a null sink,
// not audio hardware, so this is not a measurement of a live audio callback.
//
// One thread does both roles, preparing every frame it can before each render call, so render is
// timed without contention and never waits on prepare. Allocations inside every render call are
// counted with the test-only CRealtimeProbe (libmalloc's malloc_logger hook) and must be zero.
//
//   swift run -c release cyrinx-stream-tx-bench [--profile 12] [--messages 1000] [--buffer 256]
//       [--json PATH] [--gate on]
//
// --gate on also fails the run when a render call missed its deadline or when frames were not
// completed, preparation included, at least as fast as they play.
import CCyrinx
import CRealtimeProbe
import Foundation

struct Options {
    var profile: UInt32 = 12
    var messages = 1_000
    var buffer = 256
    var json: String?
    var gate = false

    init(_ arguments: [String]) {
        var index = 1
        while index < arguments.count {
            let flag = arguments[index]
            guard index + 1 < arguments.count else { fail("missing value for \(flag)") }
            let value = arguments[index + 1]
            func positive() -> Int {
                guard let parsed = Int(value), parsed > 0 else {
                    fail("\(flag) needs a positive integer, got \(value)")
                }
                return parsed
            }
            switch flag {
            case "--profile":
                guard let parsed = UInt32(value) else { fail("--profile needs a profile ID, got \(value)") }
                profile = parsed
            case "--messages": messages = positive()
            case "--buffer": buffer = positive()
            case "--json": json = value
            case "--gate":
                guard value == "on" || value == "off" else { fail("--gate is on or off, got \(value)") }
                gate = value == "on"
            default: fail("unknown option \(flag)")
            }
            index += 2
        }
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let options = Options(CommandLine.arguments)
var profile = cyrinx_profile_v2_t()
profile.struct_size = CYRINX_PROFILE_V2_SIZE
profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION
guard cyrinx_profile_v2_get_by_id_all(options.profile, &profile) == CYRINX_STATUS_OK else { fail("unknown profile") }
var sizing = cyrinx_batch_result_t()
sizing.struct_size = CYRINX_BATCH_RESULT_V1_SIZE
sizing.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION
var probeByte: UInt8 = 0
var probeSample: Float = 0
_ = cyrinx_batch_encode_v2(&profile, &probeByte, 0, &probeSample, 0, &sizing)
let payloadBytes = Int(sizing.payload_bytes_required)

// Negative control: the probe must count one allocation made inside a window on this thread.
_ = cyrinx_rt_probe_begin()
cyrinx_rt_probe_allocate_once()
var controlAllocations: UInt64 = 0
var controlDeallocations: UInt64 = 0
_ = cyrinx_rt_probe_end(&controlAllocations, &controlDeallocations)
guard controlAllocations >= 1 else { fail("allocation probe missed its negative control") }

var config = cyrinx_stream_tx_config_t()
config.struct_size = CYRINX_STREAM_TX_CONFIG_V1_SIZE
config.abi_version = CYRINX_STREAM_TX_CONFIG_ABI_VERSION
config.max_queue_messages = 8
config.prepared_slots = 4
config.max_queue_bytes = UInt64(8 * payloadBytes)
config.lead_in_samples = 4_800
config.gap_samples = 4_800
config.transition_gap_samples = 4_800
config.tail_samples = 480
var handle: OpaquePointer?
guard cyrinx_stream_tx_create(&config, &handle) == CYRINX_STATUS_OK, let tx = handle else { fail("create failed") }
defer { cyrinx_stream_tx_destroy(tx) }

var state: UInt32 = 54_321
var payload = [UInt8](repeating: 0, count: payloadBytes)
// Raw storage, so the timed window holds the C call alone and no Swift array bookkeeping.
let output = UnsafeMutablePointer<Float>.allocate(capacity: options.buffer)
output.initialize(repeating: 0, count: options.buffer)
var event = cyrinx_stream_tx_event_t()
event.struct_size = CYRINX_STREAM_TX_EVENT_V1_SIZE
event.abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION
var accepted = 0
var completed = 0
var renderNanos: [UInt64] = []
renderNanos.reserveCapacity(options.messages * Int(sizing.logical_frame_samples) / options.buffer + 1_000_000)
var renderAllocatorCalls: UInt64 = 0
var prepareNanos: [UInt64] = []
let begin = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
while completed < options.messages {
    while accepted < options.messages {
        for index in payload.indices {
            state = state &* 1_664_525 &+ 1_013_904_223
            payload[index] = UInt8(truncatingIfNeeded: state >> 24)
        }
        var message: UInt64 = 0
        if cyrinx_stream_tx_enqueue(tx, &profile, payload, payload.count, &message) != CYRINX_STATUS_OK { break }
        accepted += 1
    }
    while true {
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard cyrinx_stream_tx_prepare(tx, nil) == CYRINX_STATUS_OK else { break }
        prepareNanos.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start)
    }
    _ = cyrinx_rt_probe_begin()
    let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    _ = cyrinx_stream_tx_render(tx, output, options.buffer)
    let elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
    var allocations: UInt64 = 0
    var deallocations: UInt64 = 0
    _ = cyrinx_rt_probe_end(&allocations, &deallocations)
    renderAllocatorCalls += allocations + deallocations
    renderNanos.append(elapsed)
    while cyrinx_stream_tx_poll_event(tx, &event) == CYRINX_STATUS_OK {
        if event.kind == CYRINX_STREAM_TX_EVENT_COMPLETED { completed += 1 }
        if event.kind == CYRINX_STREAM_TX_EVENT_CANCELLED { fail("message cancelled") }
    }
}
let wall = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - begin) * 1e-9
var snapshot = cyrinx_stream_tx_snapshot_t()
snapshot.struct_size = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE
snapshot.abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION
_ = cyrinx_stream_tx_snapshot(tx, &snapshot)

let sorted = renderNanos.sorted()
func percentile(_ values: [UInt64], _ p: Double) -> UInt64 {
    values[max(0, Int((p / 100 * Double(values.count)).rounded(.up)) - 1)]
}
let deadlineNanos = Double(options.buffer) / Double(profile.sample_rate) * 1e9
let median = percentile(sorted, 50)
let p95 = percentile(sorted, 95)
let p999 = percentile(sorted, 99.9)
let maximum = sorted.last ?? 0
let total = renderNanos.reduce(0, +)
let audioSeconds = Double(snapshot.samples_rendered) / Double(profile.sample_rate)
let prepareSorted = prepareNanos.sorted()
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
print("profile \(options.profile), \(options.messages) messages, buffer \(options.buffer) samples")
print(
    String(
        format: "render calls %d; per call median %llu ns, p95 %llu ns, p99.9 %llu ns, max %llu ns; deadline %.0f ns",
        renderNanos.count, median, p95, p999, maximum, deadlineNanos))
print(
    String(
        format: "max / deadline %.5f; audio %.1f s rendered in %.3f s of render time (%.0fx real time)",
        Double(maximum) / deadlineNanos, audioSeconds, Double(total) * 1e-9, audioSeconds / (Double(total) * 1e-9)))
/// Seconds of message frames completed per second elapsed, preparing them included.
let sustained =
    Double(completed) * Double(sizing.logical_frame_samples) / Double(profile.sample_rate) / wall
print(String(format: "sustained: %.0f s of frames per second elapsed", sustained))
print("render allocator calls: \(renderAllocatorCalls); underrun samples: \(snapshot.underrun_samples)")
print(
    String(
        format: "prepare per frame: median %.2f ms, max %.2f ms", Double(percentile(prepareSorted, 50)) * 1e-6,
        Double(prepareSorted.last ?? 0) * 1e-6))

if let path = options.json {
    let object: [String: Any] = [
        "evidence_class": "digital render to a null sink (no audio hardware, not a live callback)",
        "profile": options.profile, "messages": options.messages, "buffer_samples": options.buffer,
        "sample_rate": profile.sample_rate, "render_calls": renderNanos.count, "deadline_ns": deadlineNanos,
        "render_ns_median": median, "render_ns_p95": p95, "render_ns_p999": p999, "render_ns_max": maximum,
        "render_ns_total": total, "max_over_deadline": Double(maximum) / deadlineNanos,
        "p95_over_deadline": Double(p95) / deadlineNanos, "audio_s": audioSeconds, "wall_s": wall,
        "sustained_rate": sustained,
        "render_allocator_calls": renderAllocatorCalls, "allocation_probe": String(cString: cyrinx_rt_probe_mechanism()),
        "probe_negative_control_allocations": controlAllocations, "messages_completed": completed,
        "underrun_samples": snapshot.underrun_samples, "context_bytes": snapshot.context_bytes,
        "prepare_ms_median": Double(percentile(prepareSorted, 50)) * 1e-6,
        "prepare_ms_max": Double(prepareSorted.last ?? 0) * 1e-6,
        "clock": "CLOCK_UPTIME_RAW", "timebase": ["numer": timebase.numer, "denom": timebase.denom]
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: path))
}
// The render path must not touch the allocator; the measurements are kept either way.
if renderAllocatorCalls != 0 { fail("render path made \(renderAllocatorCalls) allocator calls") }
if options.gate {
    if Double(maximum) >= deadlineNanos { fail("a render call took \(maximum) ns, over its deadline") }
    if sustained < 1 { fail("frames were completed slower than they play (\(sustained) of real time)") }
}
