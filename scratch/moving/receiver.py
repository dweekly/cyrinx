"""The library's echo-following receiver, for the scripts here. See README.md.

    ok, payload, valid, report = decode(config(12), capture)

Builds Sources/CCyrinx/cyrinx_bulk_echo.c and what it needs into a shared library on first use."""
import ctypes as C
import subprocess
import tempfile
from pathlib import Path

import numpy as np

CORE = Path(__file__).resolve().parents[2] / "Sources/CCyrinx"
SOUND = 343.0  # m/s
SOURCES = ("cyrinx_bulk_echo.c", "cyrinx_bulk.c", "cyrinx_fft.c", "kissfft/kiss_fft.c", "kissfft/kiss_fftr.c")


class Config(C.Structure):
    _fields_ = [("f_lo", C.c_double), ("f_hi", C.c_double), ("pilot_every", C.c_int), ("bits", C.c_int),
                ("rate", C.c_char_p), ("n_sym", C.c_int), ("nfft", C.c_int), ("cp", C.c_int), ("sr", C.c_int),
                ("amp", C.c_double), ("clip_sigma", C.c_double), ("chirp_f0", C.c_double),
                ("chirp_f1", C.c_double)]


class Geometry(C.Structure):
    _fields_ = [(name, C.c_int) for name in ("bin_lo", "bin_hi", "n_used", "n_pilots", "n_data_bins", "bits_per_sym",
                                             "cap", "info_bits", "n_blocks", "payload_bytes", "frame_samples")]


class Report(C.Structure):
    """cyrinx_echo_report. shipped: blocks the clock-corrected receiver had verified."""
    _fields_ = [("shipped", C.c_int), ("inputs", C.c_int), ("starts", C.c_int), ("rounds", C.c_int),
                ("solves", C.c_int), ("speed", C.c_double * 2), ("ppm", C.c_double)]


def config(profile):
    """The desk profiles, 11 to 18."""
    f_hi, bits, cp, n_sym = {11: (23000, 2, 4096, 13), 12: (23000, 4, 4096, 13), 13: (23000, 4, 8192, 10),
                             14: (17000, 2, 8192, 10), 15: (17000, 4, 8192, 10), 16: (17000, 4, 4096, 15),
                             17: (17000, 2, 4096, 3), 18: (17000, 4, 4096, 4)}[profile]
    rate = b"2/3" if profile in (16, 18) else b"1/2"
    return Config(300, f_hi, 8, bits, rate, n_sym, 8192, cp, 48000, 0.5, 3.3, 2000, 16000)


_LIB = None


def lib():
    global _LIB
    if _LIB is None:
        out = Path(tempfile.mkdtemp(prefix="cyrinx-moving-")) / "echo.so"
        subprocess.run(["clang", "-std=c11", "-O2", "-shared", "-fPIC", "-w", "-Dkiss_fft_scalar=double",
                        f"-I{CORE / 'include'}", f"-I{CORE / 'kissfft'}", f"-I{CORE}",
                        *(str(CORE / name) for name in SOURCES), "-o", str(out), "-lm"], check=True)
        _LIB = C.CDLL(str(out))
        _LIB.cyrinx_internal_bulk_modulate.restype = C.c_long
        _LIB.cyrinx_internal_bulk_demodulate_echo_following.restype = C.c_long
    return _LIB


def _p(a):
    return a.ctypes.data_as(C.c_void_p)


def geometry(cfg):
    g = Geometry()
    if lib().cyrinx_bulk_compute_geometry(C.byref(cfg), C.byref(g)) != 0:
        raise ValueError("unsupported frame")
    return g


def transmit(cfg, payload, scrambler=1):
    g = geometry(cfg)
    wave, payload = np.zeros(g.frame_samples, np.float32), np.ascontiguousarray(payload, np.uint8)
    if lib().cyrinx_internal_bulk_modulate(C.byref(cfg), C.c_uint32(scrambler), _p(payload), C.c_size_t(payload.size),
                                           _p(wave), C.c_size_t(wave.size), None) < 0:
        raise ValueError(f"a frame carries {g.payload_bytes} bytes, not {payload.size}")
    return wave


def decode(cfg, capture, second=None, scrambler=1):
    """Returns blocks valid, payload (blocks, 256), validity by block and a Report. second: another microphone's
    capture, sampled together with the first."""
    g, report = geometry(cfg), Report()
    ok, of, evm = C.c_int(), C.c_int(), C.c_double()
    payload, valid = np.zeros(g.payload_bytes, np.uint8), np.zeros(g.n_blocks, np.uint8)
    x = [None if c is None else np.ascontiguousarray(c, np.float32) for c in (capture, second)]
    args = [a for c in x for a in ((None, C.c_size_t(0)) if c is None else (_p(c), C.c_size_t(len(c))))]
    lib().cyrinx_internal_bulk_demodulate_echo_following(
        C.byref(cfg), C.c_uint32(scrambler), *args, _p(payload), C.c_size_t(payload.size), C.byref(ok), C.byref(of),
        C.byref(evm), _p(valid), C.c_size_t(valid.size), None, C.c_double(0), C.byref(report))
    return ok.value, payload.reshape(g.n_blocks, -1), valid.astype(bool), report
