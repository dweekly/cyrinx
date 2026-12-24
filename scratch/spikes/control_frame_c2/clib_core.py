"""ctypes binding to the C core built from this checkout: the control (MFSK) encoder and
streaming receiver, and the batch codec for the frame bearer.

The library is built once per process into a temporary directory (or taken from
CYRINX_C2_CORE_PATH) from every source in Sources/CCyrinx, so the code under test is the
code on this checkout, unmodified.
"""
import ctypes
import os
import subprocess
import tempfile
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[3]
CORE = ROOT / "Sources/CCyrinx"
ENV = "CYRINX_C2_CORE_PATH"

GEOMETRY = {"S120": 1, "S240": 2, "S360": 3}
CLASS_ACK, CLASS_BEACON, CLASS_CAPABILITY = 1, 2, 3
SLOT = {CLASS_ACK: 8, CLASS_BEACON: 16, CLASS_CAPABILITY: 64}


def message_class(n):
    """The smallest class whose slot holds n bytes (the session engine never uses ACK)."""
    return CLASS_BEACON if n <= 16 else CLASS_CAPABILITY


class RxConfig(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("geometry_id", ctypes.c_uint32), ("channel_count", ctypes.c_uint32),
                ("class_mask", ctypes.c_uint32), ("max_queued_events", ctypes.c_uint32),
                ("ingress_capacity_frames", ctypes.c_uint64), ("detection_threshold", ctypes.c_double),
                ("reserved0", ctypes.c_uint32), ("reserved1", ctypes.c_uint32)]


class RxEvent(ctypes.Structure):
    _fields_ = [(n, ctypes.c_uint32) for n in (
        "struct_size", "abi_version", "kind", "message_class", "payload_len", "decode_path", "gap_causes",
        "generation", "rs_corrected", "rs_erasure_decodes", "rs_failed_codewords", "reserved0")] + [
        (n, ctypes.c_uint64) for n in ("sequence", "detect_sample", "frame_start_sample", "frame_end_sample")] + [
        ("channel_start_sample", ctypes.c_uint64 * 2), ("gap_start_sample", ctypes.c_uint64),
        ("gap_end_sample", ctypes.c_uint64), ("detection_peak", ctypes.c_double),
        ("payload", ctypes.c_uint8 * 248), ("effective_snr_db", ctypes.c_double)]


class RxSnapshot(ctypes.Structure):
    _fields_ = [(n, ctypes.c_uint32) for n in (
        "struct_size", "abi_version", "state", "geometry_id", "channel_count", "generation", "queued_events",
        "max_queued_events")] + [(n, ctypes.c_uint64) for n in (
            "producer_position", "consumer_position", "search_position", "detections", "decode_attempts",
            "messages_delivered", "candidates_rejected", "candidates_abandoned", "overflow_events",
            "overflow_dropped_samples", "declared_gaps", "declared_gap_samples", "nonfinite_samples",
            "ingress_capacity_frames", "ingress_high_water_frames", "history_capacity_frames", "context_bytes",
            "process_blocked")] + [("detection_threshold", ctypes.c_double)]


assert ctypes.sizeof(RxConfig) == 48 and ctypes.sizeof(RxEvent) == 376 and ctypes.sizeof(RxSnapshot) == 184

_LIB = {}


def lib():
    if "c" in _LIB:
        return _LIB["c"]
    path = os.environ.get(ENV)
    if not path:
        folder = Path(tempfile.mkdtemp(prefix="c2-core-"))
        path = str(folder / "libcyrinxcore.so")
        sources = sorted(str(p) for p in CORE.glob("*.c"))
        sources += [str(CORE / "kissfft/kiss_fft.c"), str(CORE / "kissfft/kiss_fftr.c")]
        cc = os.environ.get("CC", "clang")
        subprocess.run([cc, "-std=c11", "-O2", "-shared", "-fPIC", "-Dkiss_fft_scalar=double",
                        f"-I{CORE / 'include'}", f"-I{CORE / 'kissfft'}", f"-I{CORE}", *sources, "-o", path, "-lm",
                        "-lpthread"], check=True)
        os.environ[ENV] = path  # worker processes reuse the same build
    c = ctypes.CDLL(path)
    c.cyrinx_control_frame_samples.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64)]
    c.cyrinx_control_encode.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_size_t,
                                        ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t)]
    c.cyrinx_control_rx_create.argtypes = [ctypes.POINTER(RxConfig), ctypes.POINTER(ctypes.c_void_p)]
    c.cyrinx_control_rx_destroy.argtypes = [ctypes.c_void_p]
    c.cyrinx_control_rx_push.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t]
    c.cyrinx_control_rx_process.argtypes = [ctypes.c_void_p]
    c.cyrinx_control_rx_drain.argtypes = [ctypes.c_void_p, ctypes.POINTER(RxEvent)]
    c.cyrinx_control_rx_snapshot.argtypes = [ctypes.c_void_p, ctypes.POINTER(RxSnapshot)]
    _LIB["c"] = c
    return c


def frame_samples(geometry, n):
    out = ctypes.c_uint64()
    if lib().cyrinx_control_frame_samples(GEOMETRY[geometry], message_class(n), ctypes.byref(out)) != 0:
        raise ValueError("frame_samples")
    return int(out.value)


def encode(geometry, payload):
    n = frame_samples(geometry, len(payload))
    buf = (ctypes.c_float * n)()
    written = ctypes.c_size_t()
    data = (ctypes.c_uint8 * max(1, len(payload))).from_buffer_copy(payload or b"\0")
    st = lib().cyrinx_control_encode(GEOMETRY[geometry], message_class(len(payload)), data, len(payload), buf, n,
                                     ctypes.byref(written))
    if st != 0 or written.value != n:
        raise ValueError(f"encode status {st}")
    return np.frombuffer(buf, dtype=np.float32).astype(float)


class Receiver:
    """The C streaming control receiver, mono, every class, default threshold."""

    def __init__(self, geometry, threshold=0.0):
        cfg = RxConfig(struct_size=48, abi_version=1, geometry_id=GEOMETRY[geometry], channel_count=1, class_mask=0,
                       max_queued_events=64, ingress_capacity_frames=1440000, detection_threshold=threshold)
        self.h = ctypes.c_void_p()
        st = lib().cyrinx_control_rx_create(ctypes.byref(cfg), ctypes.byref(self.h))
        if st != 0:
            raise ValueError(f"rx_create {st}")
        self.messages = []

    def close(self):
        if self.h:
            lib().cyrinx_control_rx_destroy(self.h)
            self.h = ctypes.c_void_p()

    def __del__(self):
        self.close()

    def _drain(self):
        while True:
            ev = RxEvent(struct_size=376, abi_version=1)
            if lib().cyrinx_control_rx_drain(self.h, ctypes.byref(ev)) != 0:
                return
            if ev.kind == 1:
                self.messages.append(dict(payload=bytes(ev.payload[:ev.payload_len]), start=int(ev.frame_start_sample),
                                          end=int(ev.frame_end_sample), detect=int(ev.detect_sample)))

    def push(self, samples, chunk=48000):
        x = np.ascontiguousarray(samples, dtype=np.float32)
        for i in range(0, len(x), chunk):
            part = x[i:i + chunk]
            st = lib().cyrinx_control_rx_push(self.h, part.ctypes.data, len(part))
            if st != 0:
                raise ValueError(f"push {st}")
            while True:
                st = lib().cyrinx_control_rx_process(self.h)
                self._drain()
                if st == 0:
                    break
                if st != -6:  # CYRINX_STATUS_ERR_BUSY: drained above, process again
                    raise ValueError(f"process {st}")

    def snapshot(self):
        s = RxSnapshot(struct_size=184, abi_version=1)
        lib().cyrinx_control_rx_snapshot(self.h, ctypes.byref(s))
        return s
