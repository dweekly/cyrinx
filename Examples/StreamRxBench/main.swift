// Streaming-receiver throughput on this machine (C3-09). Generates frames of one registered
// profile with the batch encoder, streams them through cyrinx_stream_rx in fixed-size chunks the
// way an audio callback would, runs the worker after every chunk, and reports how many seconds of
// audio are processed per second of thread CPU time. Digital input only: no audio hardware.
//
// Allocations are counted with the test-only CRealtimeProbe (libmalloc's malloc_logger hook):
// separately inside every push call (the real-time path, which must allocate nothing) and inside
// every process/drain call (the worker). Every delivered payload is checked against the payload
// sent, in order, so a run also reports duplicate, missing and reordered deliveries.
//
//   swift run -c release cyrinx-stream-rx-bench [--profile 3] [--frames 40] [--channels 1]
//       [--chunk 480] [--repeats 5] [--json PATH] [--min-rtf 4]
//
// --min-rtf fails the run when any repeat is slower than that many times real time.
import CCyrinx
import CRealtimeProbe
import Foundation

struct Options {
    var profile: UInt32 = 3
    var frames = 40
    var channels = 1
    var chunk = 480
    var repeats = 5
    var json: String?
    var minimumFactor = 0.0

    init(_ arguments: [String]) {
        var index = 1
        while index < arguments.count {
            let flag = arguments[index]
            guard index + 1 < arguments.count else { fail("missing value for \(flag)") }
            let value = arguments[index + 1]
            func positive(_ limit: Int = Int.max) -> Int {
                guard let parsed = Int(value), parsed > 0, parsed <= limit else {
                    fail("\(flag) needs a positive integer, got \(value)")
                }
                return parsed
            }
            switch flag {
            case "--profile":
                guard let parsed = UInt32(value) else { fail("--profile needs a profile ID, got \(value)") }
                profile = parsed
            case "--frames": frames = positive()
            case "--channels": channels = positive(2)
            case "--chunk": chunk = positive(Int(CYRINX_STREAM_RX_MAX_CHUNK_FRAMES))
            case "--repeats": repeats = positive()
            case "--json": json = value
            case "--min-rtf":
                guard let parsed = Double(value), parsed.isFinite, parsed > 0 else {
                    fail("--min-rtf needs a positive number, got \(value)")
                }
                minimumFactor = parsed
            default: fail("unknown option \(flag)")
            }
            index += 2
        }
    }
}

struct Run {
    var factor: Double
    var pushSeconds: Double
    var cpuSeconds: Double
    var wallSeconds: Double
    var pushAllocations: UInt64
    var workerAllocations: UInt64
    var workerDeallocations: UInt64
    var workerBytes: UInt64
    var delivered: Int
    var complete: Int
    var duplicates: Int
    var missing: Int
    var reordered: Int
    var unknown: Int
    var footprintAfter: UInt64
    var contextBytes: UInt64
    var footprintSamples: [UInt64]
}

func threadSeconds() -> Double {
    var spec = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &spec)
    return Double(spec.tv_sec) + Double(spec.tv_nsec) * 1e-9
}

func wallSeconds() -> Double {
    var spec = timespec()
    clock_gettime(CLOCK_MONOTONIC, &spec)
    return Double(spec.tv_sec) + Double(spec.tv_nsec) * 1e-9
}

/// The process's physical footprint (what Activity Monitor calls memory), in bytes.
func physFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return status == KERN_SUCCESS ? info.phys_footprint : 0
}

func peakResidentBytes() -> UInt64 {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return UInt64(usage.ru_maxrss)  // bytes on Darwin
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// Frames separated by 0 to 2,999 samples of silence, then a short tail, as mono samples.
func makeCapture(
    _ profile: inout cyrinx_profile_v2_t, frames: Int, frameSamples: Int, payloadBytes: Int
) -> (samples: [Float], payloads: [[UInt8]]) {
    var state: UInt32 = 12_345
    var mono: [Float] = []
    var payloads: [[UInt8]] = []
    for frame in 0..<frames {
        mono += [Float](repeating: 0, count: (frame * 997) % 3_000)
        let payload = (0..<payloadBytes).map { _ -> UInt8 in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        }
        var samples = [Float](repeating: 0, count: frameSamples)
        let status = cyrinx_batch_encode_v2(&profile, payload, payload.count, &samples, samples.count, nil)
        guard status == CYRINX_STATUS_OK else { fail("encode failed") }
        mono += samples
        payloads.append(payload)
    }
    return (mono + [Float](repeating: 0, count: 1_000), payloads)
}

/// Stream the interleaved capture once and return the thread CPU time spent.
func streamOnce(
    _ profile: inout cyrinx_profile_v2_t, _ options: Options, _ interleaved: [Float], payloads: [[UInt8]],
    blocks: Int
) -> Run {
    var config = cyrinx_stream_rx_config_t()
    config.struct_size = CYRINX_STREAM_RX_CONFIG_V1_SIZE
    config.abi_version = CYRINX_STREAM_RX_CONFIG_ABI_VERSION
    config.channel_count = UInt32(options.channels)
    // Room for two chunks, so a chunk is never dropped while the worker catches up after it.
    config.ingress_capacity_frames = UInt64(
        min(max(2 * options.chunk, 96_000), Int(CYRINX_STREAM_RX_MAX_INGRESS_FRAMES)))
    var handle: OpaquePointer?
    guard cyrinx_stream_rx_create(&profile, &config, nil, &handle) == CYRINX_STATUS_OK, let rx = handle else {
        fail("create failed")
    }
    defer { cyrinx_stream_rx_destroy(rx) }
    let index = Dictionary(payloads.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
    var event = cyrinx_stream_rx_event_t()
    event.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE
    event.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION
    let payloadBytes = payloads.first?.count ?? 0
    var payload = [UInt8](repeating: 0, count: payloadBytes)
    var mask = [UInt8](repeating: 0, count: blocks)
    var deliveredOrder: [Int] = []
    deliveredOrder.reserveCapacity(payloads.count + 8)
    var delivered = 0
    var complete = 0
    var unknown = 0
    var footprintSamples: [UInt64] = []
    var pushTime = 0.0
    var pushAllocations: UInt64 = 0
    var workerAllocations: UInt64 = 0
    var workerDeallocations: UInt64 = 0
    var workerBytes: UInt64 = 0
    let sampleFrames = interleaved.count / options.channels
    let wallBegin = wallSeconds()
    let begin = threadSeconds()
    interleaved.withUnsafeBufferPointer { buffer in
        var position = 0
        while position < sampleFrames {
            let count = min(options.chunk, sampleFrames - position)
            let pushBegin = threadSeconds()
            let chunk = buffer.baseAddress! + position * options.channels
            _ = cyrinx_rt_probe_begin()
            let pushed = cyrinx_stream_rx_push(rx, chunk, count)
            var allocations: UInt64 = 0
            var deallocations: UInt64 = 0
            var bytes: UInt64 = 0
            _ = cyrinx_rt_probe_end_bytes(&allocations, &deallocations, &bytes)
            pushAllocations += allocations + deallocations
            pushTime += threadSeconds() - pushBegin
            guard pushed == CYRINX_STATUS_OK else { fail("push dropped audio (status \(pushed))") }
            position += count
            _ = cyrinx_rt_probe_begin()
            // Process until the worker has consumed everything pushed, draining whenever the
            // event queue fills (process then returns ERR_BUSY).
            while true {
                let processed = cyrinx_stream_rx_process(rx)
                while cyrinx_stream_rx_drain(rx, &event, &payload, payload.count, &mask, mask.count)
                    == CYRINX_STATUS_OK
                {
                    if event.kind == CYRINX_STREAM_RX_EVENT_FRAME {
                        delivered += 1
                        if event.blocks_ok == event.blocks_total { complete += 1 }
                        if let sent = index[payload] { deliveredOrder.append(sent) } else { unknown += 1 }
                    }
                }
                if processed == CYRINX_STATUS_OK { break }
                guard processed == CYRINX_STATUS_ERR_BUSY else { fail("process failed (status \(processed))") }
            }
            _ = cyrinx_rt_probe_end_bytes(&allocations, &deallocations, &bytes)
            workerAllocations += allocations
            workerDeallocations += deallocations
            workerBytes += bytes
            if delivered / 100 > footprintSamples.count { footprintSamples.append(physFootprint()) }
        }
    }
    let elapsed = threadSeconds() - begin
    let wall = wallSeconds() - wallBegin
    var snapshot = cyrinx_stream_rx_snapshot_t()
    snapshot.struct_size = CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE
    snapshot.abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION
    _ = cyrinx_stream_rx_snapshot(rx, &snapshot)
    if snapshot.realtime_violations != 0 { fail("realtime violations: \(snapshot.realtime_violations)") }
    let seen = Set(deliveredOrder)
    let duplicates = deliveredOrder.count - seen.count
    let missing = payloads.count - seen.count
    var reordered = 0
    for position in 1..<max(deliveredOrder.count, 1) where deliveredOrder[position] <= deliveredOrder[position - 1] {
        reordered += 1
    }
    let audioSeconds = Double(sampleFrames) / Double(profile.sample_rate)
    return Run(
        factor: audioSeconds / elapsed, pushSeconds: pushTime, cpuSeconds: elapsed, wallSeconds: wall,
        pushAllocations: pushAllocations, workerAllocations: workerAllocations,
        workerDeallocations: workerDeallocations, workerBytes: workerBytes, delivered: delivered,
        complete: complete, duplicates: duplicates, missing: missing, reordered: reordered, unknown: unknown,
        footprintAfter: physFootprint(), contextBytes: snapshot.context_bytes,
        footprintSamples: footprintSamples)
}

let options = Options(CommandLine.arguments)
var profile = cyrinx_profile_v2_t()
profile.struct_size = CYRINX_PROFILE_V2_SIZE
profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION
// The "all" lookup also finds desk profiles 11 to 16, which the v2 view leaves out.
guard cyrinx_profile_v2_get_by_id_all(options.profile, &profile) == CYRINX_STATUS_OK else { fail("unknown profile") }

// Negative control: the probe must count one allocation made inside a window on this thread.
_ = cyrinx_rt_probe_begin()
cyrinx_rt_probe_allocate_once()
var controlAllocations: UInt64 = 0
var controlDeallocations: UInt64 = 0
var controlBytes: UInt64 = 0
_ = cyrinx_rt_probe_end_bytes(&controlAllocations, &controlDeallocations, &controlBytes)
guard controlAllocations >= 1, controlDeallocations >= 1, controlBytes >= 24 else {
    fail("allocation probe missed its negative control (\(controlAllocations) allocations, \(controlBytes) bytes)")
}

var sizing = cyrinx_batch_result_t()
sizing.struct_size = CYRINX_BATCH_RESULT_V1_SIZE
sizing.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION
var probeByte: UInt8 = 0
var probeSample: Float = 0
_ = cyrinx_batch_encode_v2(&profile, &probeByte, 0, &probeSample, 0, &sizing)
let payloadBytes = Int(sizing.payload_bytes_required)
let capture = makeCapture(
    &profile, frames: options.frames, frameSamples: Int(sizing.logical_frame_samples),
    payloadBytes: payloadBytes)
let mono = capture.samples
var interleaved = [Float](repeating: 0, count: mono.count * options.channels)
for index in mono.indices {
    for channel in 0..<options.channels {
        interleaved[index * options.channels + channel] = channel == 0 ? mono[index] : 0.6 * mono[index]
    }
}
let audioSeconds = Double(mono.count) / Double(profile.sample_rate)
let footprintBefore = physFootprint()
let inOrder = (0..<options.repeats).map { _ in
    streamOnce(&profile, options, interleaved, payloads: capture.payloads, blocks: Int(sizing.blocks_total))
}
let peakResident = peakResidentBytes()
for run in inOrder where run.complete != options.frames || run.duplicates + run.missing + run.reordered + run.unknown > 0 {
    fail(
        "delivery check failed: complete \(run.complete) of \(options.frames), duplicates \(run.duplicates), "
            + "missing \(run.missing), reordered \(run.reordered), unknown \(run.unknown)")
}
let runs = inOrder.sorted { $0.cpuSeconds < $1.cpuSeconds }
/// Nearest-rank percentile of the per-run CPU time, as a real-time factor (higher time, lower factor).
func factorAtTimePercentile(_ percentile: Double) -> Double {
    let rank = max(1, Int((percentile / 100 * Double(runs.count)).rounded(.up)))
    return audioSeconds / runs[rank - 1].cpuSeconds
}
/// Representative run for the per-run details (allocations, push share): the upper middle one.
let median = runs[runs.count / 2]
/// Median CPU time over all runs (mean of the two central values for an even count), as a factor.
let medianFactor =
    audioSeconds
    / (runs.count % 2 == 1
        ? runs[runs.count / 2].cpuSeconds
        : (runs[runs.count / 2 - 1].cpuSeconds + runs[runs.count / 2].cpuSeconds) / 2)
let p95 = factorAtTimePercentile(95)
let slowest = runs.last!
let pushAllocations = runs.reduce(0) { $0 + $1.pushAllocations }
print("profile \(options.profile), \(options.channels) channel(s), \(options.frames) frames, chunk \(options.chunk)")
print(String(format: "audio %.2f s per run, %d runs", audioSeconds, options.repeats))
print(
    String(
        format: "real-time factor (audio s / thread CPU s): median %.1fx, p95-time %.1fx, slowest %.1fx, fastest %.1fx",
        medianFactor, p95, slowest.factor, runs.first!.factor))
print(String(format: "frames decoded per CPU second: %.1f (median run)", Double(options.frames) / median.cpuSeconds))
print(String(format: "push share of CPU: %.4f%% (median run)", 100 * median.pushSeconds / median.cpuSeconds))
print("push-path allocator calls, all runs: \(pushAllocations)")
print(
    String(
        format: "worker allocations per frame: %.2f (%.0f bytes per frame), median run",
        Double(median.workerAllocations) / Double(options.frames),
        Double(median.workerBytes) / Double(options.frames)))
print(
    String(
        format: "peak resident %.1f MiB; footprint before %.1f MiB, after each run %@ MiB",
        Double(peakResident) / 1_048_576, Double(footprintBefore) / 1_048_576,
        inOrder.map { String(format: "%.1f", Double($0.footprintAfter) / 1_048_576) }.joined(separator: ",")))

if let path = options.json {
    func runObject(_ run: Run) -> [String: Any] {
        [
            "rtf_cpu": run.factor, "cpu_s": run.cpuSeconds, "wall_s": run.wallSeconds, "push_s": run.pushSeconds,
            "push_allocator_calls": run.pushAllocations, "worker_allocations": run.workerAllocations,
            "worker_deallocations": run.workerDeallocations, "worker_bytes": run.workerBytes,
            "delivered": run.delivered, "complete": run.complete, "duplicates": run.duplicates,
            "missing": run.missing, "reordered": run.reordered, "footprint_after_bytes": run.footprintAfter,
            "context_bytes": run.contextBytes, "footprint_every_100_frames_bytes": run.footprintSamples
        ]
    }
    let object: [String: Any] = [
        "evidence_class": "digital (generated frames, file-free, no audio)",
        "profile": options.profile, "channels": options.channels, "frames": options.frames,
        "chunk": options.chunk, "repeats": options.repeats, "audio_s": audioSeconds,
        "rtf_median": medianFactor, "rtf_at_p95_time": p95, "rtf_slowest": slowest.factor,
        "rtf_fastest": runs.first!.factor, "push_allocator_calls_total": pushAllocations,
        "worker_allocations_per_frame_median_run": Double(median.workerAllocations) / Double(options.frames),
        "worker_bytes_per_frame_median_run": Double(median.workerBytes) / Double(options.frames),
        "peak_resident_bytes": peakResident, "footprint_before_bytes": footprintBefore,
        "allocation_probe": String(cString: cyrinx_rt_probe_mechanism()),
        "probe_negative_control": ["allocations": controlAllocations, "bytes": controlBytes],
        "runs_in_order": inOrder.map(runObject)
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: path))
}
// The real-time push path must not touch the allocator; the measurements are kept either way.
if pushAllocations != 0 { fail("push path made \(pushAllocations) allocator calls") }
if slowest.factor < options.minimumFactor {
    fail(String(format: "slowest run %.2fx real time, %.2fx needed", slowest.factor, options.minimumFactor))
}
