#!/usr/bin/env python3
"""ctypes binding to the C measurement core (Sources/CCyrinx/cyrinx_measure*.c).

Used by the parity tests, which run the C measurements beside the Python
references they were ported from. The library is built by
`./scripts/test-research.sh`, or by hand:

    clang -std=c11 -O2 -dynamiclib -Dkiss_fft_scalar=double \
      -ISources/CCyrinx/include -ISources/CCyrinx/kissfft -ISources/CCyrinx \
      Sources/CCyrinx/cyrinx_measure*.c \
      Sources/CCyrinx/kissfft/kiss_fft.c Sources/CCyrinx/kissfft/kiss_fftr.c \
      -o scratch/garage/libcyrinxmeasure.dylib -lm

and found through $CYRINX_MEASURE_PATH, else beside this file.
"""

import ctypes
import os

import numpy as np

PATH_ENV = "CYRINX_MEASURE_PATH"
SR = 48000
MAX_BANDS = 16

VALID = 0
INVALID_NONFINITE = 1
INVALID_TOO_SHORT = 2
INVALID_SILENT = 3
INVALID_CLIPPED = 4
NOISE_LIMITED = 5
WINDOW_LIMITED = 6
UNRESOLVED_AT_HORIZON = 7
UNSUPPORTED_FIT = 8
NOT_APPLICABLE = 9
INVALID_NO_VARIATION = 10
FFT_ROUNDOFF = 1e-12  # CYRINX_MEASURE_FFT_ROUNDOFF

CHANNELS_DISTINCT = 0
CHANNELS_DUPLICATE = 1
CHANNELS_DELAYED_DUPLICATE = 2
CHANNELS_UNDETERMINED = 3

SUPPORT_OK = 0
SUPPORT_RECORDING_ENDED_EARLY = 1

ESS_V1_SAMPLES = 288000


class Channel(ctypes.Structure):
    _fields_ = [("samples", ctypes.POINTER(ctypes.c_float)), ("sample_count", ctypes.c_uint64),
                ("first_sample", ctypes.c_uint64), ("stride", ctypes.c_uint32), ("reserved0", ctypes.c_uint32)]


class Band(ctypes.Structure):
    _fields_ = [("lo_hz", ctypes.c_double), ("hi_hz", ctypes.c_double)]


class PassiveInput(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("channel_count", ctypes.c_uint32), ("welch_nfft", ctypes.c_uint32),
                ("band_count", ctypes.c_uint32), ("max_duplicate_lag", ctypes.c_uint32),
                ("clip_threshold", ctypes.c_double), ("bands", Band * MAX_BANDS), ("channels", Channel * 2)]


class PassiveChannel(ctypes.Structure):
    _fields_ = [("validity", ctypes.c_uint32), ("reserved0", ctypes.c_uint32),
                ("sample_count", ctypes.c_uint64), ("nonfinite_count", ctypes.c_uint64),
                ("clipped_count", ctypes.c_uint64), ("longest_clipped_run", ctypes.c_uint64),
                ("welch_segments", ctypes.c_uint64), ("mean", ctypes.c_double), ("rms", ctypes.c_double),
                ("rms_dbfs", ctypes.c_double), ("peak_abs", ctypes.c_double),
                ("band_power", ctypes.c_double * MAX_BANDS), ("band_power_db", ctypes.c_double * MAX_BANDS)]


class ChannelPair(ctypes.Structure):
    _fields_ = [("duplication", ctypes.c_uint32), ("validity", ctypes.c_uint32), ("best_lag", ctypes.c_int32),
                ("reserved0", ctypes.c_uint32), ("differing_samples", ctypes.c_uint64),
                ("zero_lag_correlation", ctypes.c_double), ("best_correlation", ctypes.c_double),
                ("residual_fraction", ctypes.c_double), ("max_abs_difference", ctypes.c_double),
                ("covariance", ctypes.c_double * 3)]


class PassiveResult(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("channel_count", ctypes.c_uint32), ("band_count", ctypes.c_uint32),
                ("channels", PassiveChannel * 2), ("pair", ChannelPair)]


class IRInput(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("horizon_samples", ctypes.c_uint32), ("pre_tap_samples", ctypes.c_uint32),
                ("clip_threshold", ctypes.c_double), ("capture", Channel), ("room_tone", Channel)]


class IRResult(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("validity", ctypes.c_uint32), ("support", ctypes.c_uint32),
                ("noise_validity", ctypes.c_uint32), ("reserved0", ctypes.c_uint32),
                ("capture_samples", ctypes.c_uint64), ("capture_nonfinite", ctypes.c_uint64),
                ("capture_clipped", ctypes.c_uint64), ("peak_index", ctypes.c_uint64),
                ("ir_length", ctypes.c_uint64), ("peak_offset", ctypes.c_uint64),
                ("room_tone_samples", ctypes.c_uint64), ("noise_samples_used", ctypes.c_uint64),
                ("horizon_ms", ctypes.c_double), ("peak_value", ctypes.c_double),
                ("noise_power", ctypes.c_double), ("peak_to_noise_db", ctypes.c_double)]


_lib = None


def load():
    """The library, or FileNotFoundError naming where it was looked for."""
    global _lib
    if _lib is not None:
        return _lib
    path = os.environ.get(PATH_ENV) or os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                    "libcyrinxmeasure.dylib")
    if not os.path.exists(path):
        raise FileNotFoundError(f"C measurement library not found at {path}")
    lib = ctypes.CDLL(path)
    lib.cyrinx_measure_passive.argtypes = [ctypes.POINTER(PassiveInput), ctypes.c_void_p,
                                           ctypes.POINTER(PassiveResult)]
    lib.cyrinx_measure_passive.restype = ctypes.c_int32
    lib.cyrinx_measure_ess_v1_render.argtypes = [ctypes.c_double, ctypes.POINTER(ctypes.c_float), ctypes.c_size_t]
    lib.cyrinx_measure_ess_v1_render.restype = ctypes.c_int32
    lib.cyrinx_measure_sounder_create.argtypes = [ctypes.c_double, ctypes.c_void_p,
                                                  ctypes.POINTER(ctypes.c_void_p)]
    lib.cyrinx_measure_sounder_create.restype = ctypes.c_int32
    lib.cyrinx_measure_sounder_destroy.argtypes = [ctypes.c_void_p]
    lib.cyrinx_measure_sounder_destroy.restype = None
    lib.cyrinx_measure_impulse_response.argtypes = [ctypes.c_void_p, ctypes.POINTER(IRInput),
                                                    ctypes.POINTER(ctypes.c_double), ctypes.c_size_t,
                                                    ctypes.POINTER(IRResult)]
    lib.cyrinx_measure_impulse_response.restype = ctypes.c_int32
    lib.cyrinx_measure_impulse_response_band.argtypes = [ctypes.c_void_p, ctypes.POINTER(IRInput),
                                                         ctypes.POINTER(Band), ctypes.POINTER(ctypes.c_double),
                                                         ctypes.c_size_t, ctypes.POINTER(IRResult)]
    lib.cyrinx_measure_impulse_response_band.restype = ctypes.c_int32
    _lib = lib
    return lib


def channel(samples):
    """A contiguous float32 view of one channel; the array is returned too and must stay alive.

    A (frames, microphones) array is refused: select one microphone, samples[:, mic].
    """
    arr = np.ascontiguousarray(samples, dtype=np.float32)
    if arr.ndim != 1:
        raise ValueError(f"one channel expected, got shape {arr.shape}; select samples[:, mic]")
    view = Channel(arr.ctypes.data_as(ctypes.POINTER(ctypes.c_float)), len(arr), 0, 1, 0)
    return view, arr


def passive(channels, bands, welch_nfft=8192, clip_threshold=0.99, max_duplicate_lag=64):
    lib = load()
    inp = PassiveInput()
    inp.struct_size, inp.abi_version = ctypes.sizeof(PassiveInput), 1
    inp.channel_count, inp.welch_nfft = len(channels), welch_nfft
    inp.band_count, inp.max_duplicate_lag, inp.clip_threshold = len(bands), max_duplicate_lag, clip_threshold
    for i, (lo, hi) in enumerate(bands):
        inp.bands[i] = Band(lo, hi)
    keep = []
    for i, ch in enumerate(channels):
        view, arr = channel(ch)
        keep.append(arr)
        inp.channels[i] = view
    out = PassiveResult()
    out.struct_size, out.abi_version = ctypes.sizeof(PassiveResult), 1
    status = lib.cyrinx_measure_passive(ctypes.byref(inp), None, ctypes.byref(out))
    if status != 0:
        raise ValueError(f"cyrinx_measure_passive returned {status}")
    return out


def ess_v1(amplitude):
    out = np.zeros(ESS_V1_SAMPLES, dtype=np.float32)
    status = load().cyrinx_measure_ess_v1_render(amplitude, out.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
                                                 len(out))
    if status != 0:
        raise ValueError(f"cyrinx_measure_ess_v1_render returned {status}")
    return out


class Sounder:
    """A C sounder context for one sweep amplitude."""

    def __init__(self, amplitude):
        self.lib = load()
        self.handle = ctypes.c_void_p()
        status = self.lib.cyrinx_measure_sounder_create(amplitude, None, ctypes.byref(self.handle))
        if status != 0:
            raise ValueError(f"cyrinx_measure_sounder_create returned {status}")

    def __del__(self):
        if getattr(self, "handle", None) and self.handle.value:
            self.lib.cyrinx_measure_sounder_destroy(self.handle)
            self.handle = ctypes.c_void_p()

    def impulse_response(self, capture, room_tone=None, horizon_samples=24000, pre_tap_samples=240,
                         clip_threshold=0.99, band=None):
        """The impulse response, limited to band=(lo_hz, hi_hz) when given."""
        inp = IRInput()
        inp.struct_size, inp.abi_version = ctypes.sizeof(IRInput), 1
        inp.horizon_samples, inp.pre_tap_samples, inp.clip_threshold = (horizon_samples, pre_tap_samples,
                                                                        clip_threshold)
        inp.capture, cap_arr = channel(capture)
        tone_arr = None
        if room_tone is not None:
            inp.room_tone, tone_arr = channel(room_tone)
        ir = np.zeros(horizon_samples + pre_tap_samples, dtype=np.float64)
        out = IRResult()
        out.struct_size, out.abi_version = ctypes.sizeof(IRResult), 1
        buf = ir.ctypes.data_as(ctypes.POINTER(ctypes.c_double))
        if band is None:
            status = self.lib.cyrinx_measure_impulse_response(self.handle, ctypes.byref(inp), buf, len(ir),
                                                              ctypes.byref(out))
        else:
            b = Band(*band)
            status = self.lib.cyrinx_measure_impulse_response_band(self.handle, ctypes.byref(inp), ctypes.byref(b),
                                                                   buf, len(ir), ctypes.byref(out))
        del cap_arr, tone_arr
        if status != 0:
            raise ValueError(f"cyrinx_measure_impulse_response returned {status}")
        return out, ir[: out.ir_length]


# --- Delay spread, guard energy and the guard policy ---------------------------------------

class DecayReading(ctypes.Structure):
    _fields_ = [("validity", ctypes.c_uint32), ("truncated", ctypes.c_uint32), ("threshold_db", ctypes.c_double),
                ("ms", ctypes.c_double), ("ms_low", ctypes.c_double), ("ms_high", ctypes.c_double)]


class DecayResult(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("validity", ctypes.c_uint32), ("support", ctypes.c_uint32), ("truncated", ctypes.c_uint32),
                ("reserved0", ctypes.c_uint32), ("tail_samples", ctypes.c_uint64), ("horizon_ms", ctypes.c_double),
                ("noise_power", ctypes.c_double), ("noise_fraction", ctypes.c_double),
                ("truncation_ms", ctypes.c_double), ("fit_slope_db_per_ms", ctypes.c_double),
                ("fit_start_ms", ctypes.c_double), ("fit_end_ms", ctypes.c_double),
                ("readings", DecayReading * 3)]


class GuardEnergy(ctypes.Structure):
    _fields_ = [("guard_samples", ctypes.c_uint32), ("validity", ctypes.c_uint32),
                ("ser_validity", ctypes.c_uint32), ("reserved0", ctypes.c_uint32),
                ("late_fraction", ctypes.c_double), ("late_fraction_raw", ctypes.c_double),
                ("signal_to_echo_db", ctypes.c_double)]


class GuardPolicyInput(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("policy_version", ctypes.c_uint32), ("guard_count", ctypes.c_uint32),
                ("support", ctypes.c_uint32), ("reserved0", ctypes.c_uint32),
                ("max_late_fraction", ctypes.c_double), ("guards", GuardEnergy * 8)]


class GuardPolicyResult(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("policy_version", ctypes.c_uint32), ("decision", ctypes.c_uint32),
                ("guard_samples", ctypes.c_uint32), ("candidates_valid", ctypes.c_uint32),
                ("candidates_skipped", ctypes.c_uint32), ("reserved0", ctypes.c_uint32),
                ("late_fraction", ctypes.c_double), ("max_late_fraction", ctypes.c_double)]


GUARD_RECOMMENDED = 0
GUARD_NONE_MEETS_THRESHOLD = 1
GUARD_INSUFFICIENT_EVIDENCE = 2
DEFAULT_GUARDS = (240, 768, 2048, 4096, 8192)


def _decay_lib():
    lib = load()
    if not getattr(lib, "_decay_ready", False):
        dp = ctypes.POINTER(ctypes.c_double)
        lib.cyrinx_measure_delay_spread.argtypes = [dp, ctypes.c_size_t, ctypes.c_double, ctypes.c_uint32,
                                                    ctypes.c_double, ctypes.c_void_p, ctypes.POINTER(DecayResult)]
        lib.cyrinx_measure_delay_spread.restype = ctypes.c_int32
        lib.cyrinx_measure_guard_energy.argtypes = [dp, ctypes.c_size_t, ctypes.c_double,
                                                    ctypes.POINTER(ctypes.c_uint32), ctypes.c_uint32,
                                                    ctypes.POINTER(GuardEnergy)]
        lib.cyrinx_measure_guard_energy.restype = ctypes.c_int32
        lib.cyrinx_measure_guard_policy.argtypes = [ctypes.POINTER(GuardPolicyInput),
                                                    ctypes.POINTER(GuardPolicyResult)]
        lib.cyrinx_measure_guard_policy.restype = ctypes.c_int32
        lib._decay_ready = True
    return lib


def _one_tail(tail):
    arr = np.ascontiguousarray(tail, dtype=np.float64)
    if arr.ndim != 1:
        raise ValueError(f"one response expected, got shape {arr.shape}; select tail[:, mic]")
    return arr


def delay_spread(tail, noise_power, support, horizon_ms):
    lib = _decay_lib()
    arr = _one_tail(tail)
    out = DecayResult()
    out.struct_size, out.abi_version = ctypes.sizeof(DecayResult), 1
    status = lib.cyrinx_measure_delay_spread(arr.ctypes.data_as(ctypes.POINTER(ctypes.c_double)), len(arr),
                                             noise_power, support, horizon_ms, None, ctypes.byref(out))
    if status != 0:
        raise ValueError(f"cyrinx_measure_delay_spread returned {status}")
    return out


def guard_energy(tail, noise_power, guards=DEFAULT_GUARDS):
    lib = _decay_lib()
    arr = _one_tail(tail)
    if not all(isinstance(v, (int, np.integer)) and 1 <= int(v) <= 0xFFFFFFFF for v in guards):
        raise ValueError(f"guard lengths must be integers in 1..2**32-1, got {list(guards)}")
    g = (ctypes.c_uint32 * len(guards))(*[int(v) for v in guards])
    out = (GuardEnergy * len(guards))()
    status = lib.cyrinx_measure_guard_energy(arr.ctypes.data_as(ctypes.POINTER(ctypes.c_double)), len(arr),
                                             noise_power, g, len(guards), out)
    if status != 0:
        raise ValueError(f"cyrinx_measure_guard_energy returned {status}")
    return list(out)


def guard_policy(energies, support, max_late_fraction):
    lib = _decay_lib()
    inp = GuardPolicyInput()
    inp.struct_size, inp.abi_version, inp.policy_version = ctypes.sizeof(GuardPolicyInput), 1, 1
    inp.guard_count, inp.support, inp.max_late_fraction = len(energies), support, max_late_fraction
    for i, e in enumerate(energies):
        inp.guards[i] = e
    out = GuardPolicyResult()
    out.struct_size, out.abi_version = ctypes.sizeof(GuardPolicyResult), 1
    status = lib.cyrinx_measure_guard_policy(ctypes.byref(inp), ctypes.byref(out))
    if status != 0:
        raise ValueError(f"cyrinx_measure_guard_policy returned {status}")
    return out
