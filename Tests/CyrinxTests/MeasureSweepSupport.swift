import CCyrinx
import Foundation

/// Sweep and impulse-response helpers for the C measurement tests (cyrinx_measure.h).
extension Measure {
    /// The version-1 sweep at `amplitude`.
    static func sweep(amplitude: Double) -> [Float] {
        var out = [Float](repeating: 0, count: Int(CYRINX_MEASURE_ESS_V1_SAMPLES))
        let status = out.withUnsafeMutableBufferPointer {
            cyrinx_measure_ess_v1_render(amplitude, $0.baseAddress, $0.count)
        }
        precondition(status == CYRINX_STATUS_OK)
        return out
    }

    /// `signal` through a channel of discrete taps (delay in samples, gain), placed after `lead`
    /// samples of silence and followed by `tail` more.
    static func through(_ signal: [Float], taps: [(Int, Double)], lead: Int, tail: Int) -> [Float] {
        let length = lead + signal.count + tail
        var out = [Double](repeating: 0, count: length)
        for (delay, gain) in taps {
            for (index, sample) in signal.enumerated() where lead + delay + index < length {
                out[lead + delay + index] += gain * Double(sample)
            }
        }
        return out.map { Float($0) }
    }

    static func irInput(horizon: UInt32 = 24000, preTap: UInt32 = 240) -> cyrinx_measure_ir_input_t {
        var input = cyrinx_measure_ir_input_t()
        input.struct_size = CYRINX_MEASURE_IR_INPUT_V1_SIZE
        input.abi_version = CYRINX_MEASURE_IR_INPUT_ABI_VERSION
        input.horizon_samples = horizon
        input.pre_tap_samples = preTap
        input.clip_threshold = 0.99
        return input
    }

    static func emptyIRResult() -> cyrinx_measure_ir_result_t {
        var result = cyrinx_measure_ir_result_t()
        result.struct_size = CYRINX_MEASURE_IR_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_IR_RESULT_ABI_VERSION
        return result
    }

    /// One sounder shared by the tests (read-only after creation).
    nonisolated(unsafe) static let sounder: OpaquePointer = {
        var handle: OpaquePointer?
        let status = cyrinx_measure_sounder_create(0.5, nil, &handle)
        precondition(status == CYRINX_STATUS_OK && handle != nil)
        return handle!
    }()

    struct IRCall {
        var status: cyrinx_abi_status_t
        var result: cyrinx_measure_ir_result_t
        var ir: [Double]
    }

    static func impulseResponse(
        capture: [Float], roomTone: [Float]? = nil, horizon: UInt32 = 24000, preTap: UInt32 = 240,
        sounder: OpaquePointer = Measure.sounder, edit: (inout cyrinx_measure_ir_input_t) -> Void = { _ in }
    ) -> IRCall {
        var input = irInput(horizon: horizon, preTap: preTap)
        var result = emptyIRResult()
        var ir = [Double](repeating: 0, count: Int(horizon + preTap))
        let tone = roomTone ?? []
        let status = capture.withUnsafeBufferPointer { c in
            tone.withUnsafeBufferPointer { t in
                input.capture = view(c)
                if roomTone != nil { input.room_tone = view(t) }
                edit(&input)
                return ir.withUnsafeMutableBufferPointer {
                    cyrinx_measure_impulse_response(sounder, &input, $0.baseAddress, $0.count, &result)
                }
            }
        }
        ir.removeLast(ir.count - Int(result.ir_length))
        return IRCall(status: status, result: result, ir: ir)
    }
}
