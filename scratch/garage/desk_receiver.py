#!/usr/bin/env python3
"""Python binding for the codec's per-decode receiver choice (docs/DESK_PROFILES.md).

The desk profiles' clock-corrected receiver is internal to the C core: the batch decoder reaches
it through a profile's receiver field. Research replays of older, unscrambled captures have no
registered profile, so this calls the internal entry point the batch decoder calls,
cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity, with a bulk config, a scrambler
mode and a receiver. Any dylib built from Sources/CCyrinx/cyrinx_bulk.c exports it: the codec
test-research.sh builds, or the research dylib.
"""

import ctypes
import os
import sys

import numpy as np

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(_HERE), "hw20k"))

import clib  # noqa: E402

RELEASED, CLOCK_CORRECTED = 0, 1
"""CYRINX_RECEIVER_RELEASED_V1 and CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1."""
SCRAMBLER_NONE, SCRAMBLER_FRAMED_BITS_V1 = 0, 1

_F = ctypes.POINTER(ctypes.c_float)
_BOUND = {}


def _function(library):
    key = id(library)
    if key not in _BOUND:
        fn = library.cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity
        fn.argtypes = [ctypes.POINTER(clib.Cfg), ctypes.c_uint32, ctypes.c_uint32, _F, ctypes.c_size_t, _F,
                       ctypes.c_size_t, ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t,
                       ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
                       ctypes.POINTER(ctypes.c_double), ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t,
                       ctypes.c_void_p]
        fn.restype = ctypes.c_long
        _BOUND[key] = fn
    return _BOUND[key]


def _geometry(library, cfg):
    """The frame geometry from the same library that will decode it."""
    geom = clib.Geo()
    if library.cyrinx_bulk_compute_geometry(ctypes.byref(cfg), ctypes.byref(geom)) != 0:
        raise ValueError("invalid config")
    return geom


def decode(cfg, rx, rx2=None, receiver=CLOCK_CORRECTED, scrambler=SCRAMBLER_NONE, library=None):
    """Decode one frame through `receiver`, with rx2 as the second microphone when given.

    Returns clib.decode's result shape (payload, blocks_ok, blocks_total, block_valid, evm), or
    None when the demodulator produced no result. rx carries synchronization.
    """
    if library is None:
        clib.geometry(cfg)  # loads the default codec
        library = clib._default_codec()._lib  # noqa: SLF001
    geom = _geometry(library, cfg)
    a = np.ascontiguousarray(rx, dtype=np.float32)
    b = None if rx2 is None else np.ascontiguousarray(rx2, dtype=np.float32)
    out = (ctypes.c_uint8 * geom.payload_bytes)()
    mask = (ctypes.c_uint8 * geom.n_blocks)()
    ok, total, evm = ctypes.c_int(0), ctypes.c_int(0), ctypes.c_double(0.0)
    n = _function(library)(
        ctypes.byref(cfg), scrambler, receiver, a.ctypes.data_as(_F), len(a),
        None if b is None else b.ctypes.data_as(_F), 0 if b is None else len(b), out, geom.payload_bytes,
        ctypes.byref(ok), ctypes.byref(total), ctypes.byref(evm), mask, geom.n_blocks, None)
    if n < 0:
        return None
    return {"payload": bytes(out), "blocks_ok": ok.value, "blocks_total": total.value,
            "block_valid": [bool(mask[i]) for i in range(geom.n_blocks)], "evm": evm.value}


def estimate(cfg, rx, max_abs_ppm, library=None):
    """The receiver's clock-offset estimate (ppm, coherence) for the frame in rx, or None.

    cyrinx_internal_estimate_clock_offset: resampling rx by the returned ppm removes the offset.
    """
    if library is None:
        clib.geometry(cfg)
        library = clib._default_codec()._lib  # noqa: SLF001
    fn = library.cyrinx_internal_estimate_clock_offset
    fn.argtypes = [ctypes.POINTER(clib.Cfg), _F, ctypes.c_size_t, ctypes.c_double,
                   ctypes.POINTER(ctypes.c_double), ctypes.POINTER(ctypes.c_double)]
    fn.restype = ctypes.c_int
    a = np.ascontiguousarray(rx, dtype=np.float32)
    ppm, coherence = ctypes.c_double(0.0), ctypes.c_double(0.0)
    if fn(ctypes.byref(cfg), a.ctypes.data_as(_F), len(a), max_abs_ppm, ctypes.byref(ppm),
          ctypes.byref(coherence)) != 0:
        return None
    return ppm.value, coherence.value
