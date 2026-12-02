// Streaming-receiver throughput on this machine (C3-09). Generates frames of one registered
// profile with the batch encoder, streams them through cyrinx_stream_rx in fixed-size chunks the
// way an audio callback would, runs the worker after every chunk, and reports how many seconds of
// audio are processed per second of thread CPU time. Digital input only: no audio hardware.
//
//   swift run -c release cyrinx-stream-rx-bench [--profile 3] [--frames 40] [--channels 1]
//       [--chunk 480] [--repeats 5]
import CCyrinx
import Foundation

struct Options {
    var profile: UInt32 = 3
    var frames = 40
    var channels = 1
    var chunk = 480
    var repeats = 5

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
}

func threadSeconds() -> Double {
    var spec = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &spec)
    return Double(spec.tv_sec) + Double(spec.tv_nsec) * 1e-9
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// Frames separated by 0 to 2,999 samples of silence, then a short tail, as mono samples.
func makeCapture(_ profile: inout cyrinx_profile_v2_t, frames: Int, frameSamples: Int, payloadBytes: Int)
    -> [Float]
{
    var state: UInt32 = 12_345
    var mono: [Float] = []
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
    }
    return mono + [Float](repeating: 0, count: 1_000)
}

/// Stream the interleaved capture once and return the thread CPU time spent.
func streamOnce(
    _ profile: inout cyrinx_profile_v2_t, _ options: Options, _ interleaved: [Float], payloadBytes: Int,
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
    var event = cyrinx_stream_rx_event_t()
    event.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE
    event.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION
    var payload = [UInt8](repeating: 0, count: payloadBytes)
    var mask = [UInt8](repeating: 0, count: blocks)
    var complete = 0
    var pushTime = 0.0
    let sampleFrames = interleaved.count / options.channels
    let begin = threadSeconds()
    interleaved.withUnsafeBufferPointer { buffer in
        var position = 0
        while position < sampleFrames {
            let count = min(options.chunk, sampleFrames - position)
            let pushBegin = threadSeconds()
            let pushed = cyrinx_stream_rx_push(rx, buffer.baseAddress! + position * options.channels, count)
            guard pushed == CYRINX_STATUS_OK else { fail("push dropped audio (status \(pushed))") }
            pushTime += threadSeconds() - pushBegin
            position += count
            // Process until the worker has consumed everything pushed, draining whenever the
            // event queue fills (process then returns ERR_BUSY).
            while true {
                let processed = cyrinx_stream_rx_process(rx)
                while cyrinx_stream_rx_drain(rx, &event, &payload, payload.count, &mask, mask.count)
                    == CYRINX_STATUS_OK
                {
                    if event.kind == CYRINX_STREAM_RX_EVENT_FRAME && event.blocks_ok == event.blocks_total {
                        complete += 1
                    }
                }
                if processed == CYRINX_STATUS_OK { break }
                guard processed == CYRINX_STATUS_ERR_BUSY else { fail("process failed (status \(processed))") }
            }
        }
    }
    let elapsed = threadSeconds() - begin
    guard complete == options.frames else { fail("fully valid frames: \(complete) of \(options.frames)") }
    let audioSeconds = Double(sampleFrames) / Double(profile.sample_rate)
    return Run(factor: audioSeconds / elapsed, pushSeconds: pushTime, cpuSeconds: elapsed)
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
let mono = makeCapture(
    &profile, frames: options.frames, frameSamples: Int(sizing.logical_frame_samples),
    payloadBytes: payloadBytes)
var interleaved = [Float](repeating: 0, count: mono.count * options.channels)
for index in mono.indices {
    for channel in 0..<options.channels {
        interleaved[index * options.channels + channel] = channel == 0 ? mono[index] : 0.6 * mono[index]
    }
}
let audioSeconds = Double(mono.count) / Double(profile.sample_rate)
let runs = (0..<options.repeats).map { _ in
    streamOnce(&profile, options, interleaved, payloadBytes: payloadBytes, blocks: Int(sizing.blocks_total))
}.sorted { $0.factor < $1.factor }
// The middle run; for an even count, the slower of the two middle runs, so every reported
// metric comes from one actual run and the factor is never overstated.
let median = runs[(runs.count - 1) / 2]
print("profile \(options.profile), \(options.channels) channel(s), \(options.frames) frames, chunk \(options.chunk)")
print(String(format: "audio %.2f s per run, %d runs", audioSeconds, options.repeats))
print(
    String(
        format: "real-time factor (audio s / thread CPU s): median %.1fx, min %.1fx, max %.1fx",
        median.factor, runs.first!.factor, runs.last!.factor))
print(String(format: "frames decoded per CPU second: %.1f (median run)", Double(options.frames) / median.cpuSeconds))
print(String(format: "push share of CPU: %.4f%% (median run)", 100 * median.pushSeconds / median.cpuSeconds))
