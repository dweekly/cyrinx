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

CHANNELS_DISTINCT = 0
CHANNELS_DUPLICATE = 1
CHANNELS_DELAYED_DUPLICATE = 2
CHANNELS_UNDETERMINED = 3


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
    _lib = lib
    return lib


def channel(samples):
    """A contiguous float32 view; the array is returned too and must stay alive."""
    arr = np.ascontiguousarray(samples, dtype=np.float32)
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
