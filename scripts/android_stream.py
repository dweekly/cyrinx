"""Host side of the Android streaming checks: the C core through ctypes, test payloads and PCM.

Used by scripts/check-android-stream.py (file-fed parity and throughput on a phone, no audio)
and scratch/garage/android_stream_smoke.py (the acoustic smoke transfer). The library is built
from this checkout's Sources/CCyrinx, so host and phone run the same C sources.

Payloads follow the generator the app uses (StreamPayloads.kt): the first `length` bytes of
SHA-256(b"cyrinx-stream-payload-v1" || seed:u64le || index:u32le || counter:u32le) for
counter = 0, 1, ...
"""
import ctypes
import hashlib
from pathlib import Path
import struct
import subprocess

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "Sources/CCyrinx"
SOURCES = ("cyrinx_batch.c", "cyrinx_profiles.c", "cyrinx_sha256.c", "cyrinx_bulk.c", "cyrinx_fft.c",
           "cyrinx_stream_rx.c", "cyrinx_stream_tx.c", "kissfft/kiss_fft.c", "kissfft/kiss_fftr.c")
PACKAGE = "com.dweekly.cyrinxhil"
ACTIVITY = f"{PACKAGE}/.MainActivity"
TAG = "CyrinxHILAndroid"
BLOCK_BYTES = 256

STATUS = {0: "OK", -1: "INVALID_ARGUMENT", -3: "BUFFER_TOO_SMALL", -6: "BUSY", -7: "UNSUPPORTED",
          -9: "INTERNAL", -10: "DECODE", -11: "NOT_FOUND"}
RECEIVERS = {0: "PRIMARY", 1: "MRC", 2: "SECONDARY"}
REASONS = {0: "NOT_EVALUATED", 1: "MRC_IMPROVED", 2: "PRIMARY_MARGIN_NOT_MET", 3: "INSUFFICIENT_PILOTS",
           4: "NONFINITE_SCORE", 5: "RESOURCE_FAILURE", 6: "SECOND_UNAVAILABLE",
           7: "SECONDARY_IMPROVED", 8: "MRC_ON_SECONDARY_IMPROVED"}


def payload(seed, index, length):
    """The deterministic test payload shared with the app."""
    out = bytearray()
    counter = 0
    while len(out) < length:
        out += hashlib.sha256(b"cyrinx-stream-payload-v1" + struct.pack("<qII", seed, index, counter)).digest()
        counter += 1
    return bytes(out[:length])


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def valid_bytes(data, mask):
    """Bytes of the CRC-valid blocks, in payload order."""
    return b"".join(data[i * BLOCK_BYTES:(i + 1) * BLOCK_BYTES] for i, bit in enumerate(mask) if bit == "1")


class Profile(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint32) for name in (
        "struct_size", "abi_version", "id", "classification", "modulation", "code_rate")] + [
        ("low_frequency_hz", ctypes.c_double), ("high_frequency_hz", ctypes.c_double)] + [
        (name, ctypes.c_uint32) for name in (
            "fft_size", "cyclic_prefix", "sample_rate", "pilot_every", "symbol_count", "block_count")] + [
        (name, ctypes.c_double) for name in ("amplitude", "clip_sigma", "chirp_f0", "chirp_f1")] + [
        ("identity_sha256", ctypes.c_uint8 * 32), ("payload_scrambler", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32)]


class View(ctypes.Structure):
    _fields_ = [("samples", ctypes.POINTER(ctypes.c_float)), ("sample_count", ctypes.c_uint64),
                ("first_sample", ctypes.c_uint64), ("stride", ctypes.c_uint32), ("role", ctypes.c_uint32)]


class Input(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("channel_count", ctypes.c_uint32), ("reserved0", ctypes.c_uint32), ("channels", View * 2)]


class Result(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint32) for name in (
        "struct_size", "abi_version", "profile_id", "selected_receiver", "selection_reason", "blocks_total",
        "blocks_ok", "block_validity_required")] + [(name, ctypes.c_uint64) for name in (
            "payload_bytes_required", "logical_frame_samples", "logical_samples_decoded",
            "payload_bytes_produced", "samples_produced")] + [
        ("clipping_evidence", ctypes.c_uint32), ("nonfinite_evidence", ctypes.c_uint32),
        ("evm_rms", ctypes.c_double), ("primary_holdout_pilot_rms", ctypes.c_double),
        ("mrc_holdout_pilot_rms", ctypes.c_double), ("profile_identity_sha256", ctypes.c_uint8 * 32)]


class RxConfig(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("abi_version", ctypes.c_uint32),
                ("channel_count", ctypes.c_uint32), ("max_queued_events", ctypes.c_uint32),
                ("ingress_capacity_frames", ctypes.c_uint64), ("history_capacity_frames", ctypes.c_uint64),
                ("detection_threshold", ctypes.c_double), ("reserved0", ctypes.c_uint32),
                ("reserved1", ctypes.c_uint32)]


class RxEvent(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint32) for name in ("struct_size", "abi_version", "kind")] + [
        ("status", ctypes.c_int32)] + [(name, ctypes.c_uint32) for name in (
            "profile_id", "selected_receiver", "selection_reason", "blocks_total", "blocks_ok", "gap_causes",
            "generation", "reserved0")] + [(name, ctypes.c_uint64) for name in (
                "sequence", "frame_start_sample", "frame_end_sample", "window_start_sample", "window_end_sample",
                "gap_start_sample", "gap_end_sample", "payload_bytes")] + [
        ("clipping_evidence", ctypes.c_uint32), ("nonfinite_evidence", ctypes.c_uint32),
        ("evm_rms", ctypes.c_double), ("primary_holdout_pilot_rms", ctypes.c_double),
        ("mrc_holdout_pilot_rms", ctypes.c_double), ("profile_identity_sha256", ctypes.c_uint8 * 32)]


assert [ctypes.sizeof(c) for c in (Profile, View, Input, Result, RxConfig, RxEvent)] == [136, 32, 80, 136, 48, 176]


def _metric(value):
    return value if np.isfinite(value) else str(value)


class Codec:
    """The C batch codec and streaming receiver, built from this checkout's sources."""

    def __init__(self, folder):
        library = Path(folder) / "libcyrinxstream.dylib"
        subprocess.run(["clang", "-std=c11", "-O2", "-dynamiclib", "-Dkiss_fft_scalar=double", "-I",
                        str(CORE / "include"), "-I", str(CORE / "kissfft"), *[str(CORE / s) for s in SOURCES],
                        "-lm", "-o", str(library)], check=True)
        self.c = ctypes.CDLL(str(library))
        self.c.cyrinx_stream_rx_push.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_float), ctypes.c_size_t]
        self.c.cyrinx_stream_rx_create.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p,
                                                   ctypes.POINTER(ctypes.c_void_p)]
        for name in ("cyrinx_stream_rx_process", "cyrinx_stream_rx_destroy"):
            getattr(self.c, name).argtypes = [ctypes.c_void_p]
        self.c.cyrinx_stream_rx_drain.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p,
                                                  ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]

    def profile(self, identifier):
        profile = Profile(struct_size=136, abi_version=2)
        if self.c.cyrinx_profile_v2_get_by_id_all(ctypes.c_uint32(identifier), ctypes.byref(profile)) != 0:
            raise ValueError(f"profile {identifier} is not registered")
        return profile

    def sizes(self, profile):
        """(frame samples, payload bytes) of a profile, from the encoder's capacity query."""
        result = Result(struct_size=136, abi_version=1)
        byte, sample = ctypes.c_uint8(0), ctypes.c_float(0)
        status = self.c.cyrinx_batch_encode_v2(ctypes.byref(profile), ctypes.byref(byte), ctypes.c_size_t(0),
                                               ctypes.byref(sample), ctypes.c_size_t(0), ctypes.byref(result))
        if status != -3:
            raise RuntimeError(f"capacity query returned {status}")
        return result.logical_frame_samples, result.payload_bytes_required

    def encode(self, profile, data):
        frames, capacity = self.sizes(profile)
        if len(data) > capacity:
            raise ValueError(f"payload of {len(data)} bytes exceeds {capacity}")
        out = np.zeros(frames, dtype=np.float32)
        buffer = (ctypes.c_uint8 * max(1, len(data))).from_buffer_copy(data or b"\0")
        result = Result(struct_size=136, abi_version=1)
        status = self.c.cyrinx_batch_encode_v2(
            ctypes.byref(profile), buffer, ctypes.c_size_t(len(data)),
            out.ctypes.data_as(ctypes.POINTER(ctypes.c_float)), ctypes.c_size_t(frames), ctypes.byref(result))
        if status != 0:
            raise RuntimeError(f"encode returned {status}")
        return out

    def decode(self, profile, samples):
        """Batch-decode mono (N,) or interleaved two-channel (N, 2) float32 PCM."""
        x = np.ascontiguousarray(samples, dtype=np.float32)
        channels = 1 if x.ndim == 1 else x.shape[1]
        flat = x.reshape(-1)
        pointer = flat.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
        views = (View * 2)(View(pointer, flat.size, 0, channels, 0), View(pointer, flat.size, 1, channels, 1))
        source = Input(struct_size=80, abi_version=1, channel_count=channels, channels=views)
        _, capacity = self.sizes(profile)
        data = (ctypes.c_uint8 * capacity)()
        mask = (ctypes.c_uint8 * profile.block_count)()
        result = Result(struct_size=136, abi_version=1)
        status = self.c.cyrinx_batch_decode_v2(ctypes.byref(profile), ctypes.byref(source), data,
                                               ctypes.c_size_t(capacity), mask, ctypes.c_size_t(profile.block_count),
                                               ctypes.byref(result))
        produced = bytes(data[:result.payload_bytes_produced]) if status == 0 else b""
        return {
            "status": status,
            "receiver": RECEIVERS.get(result.selected_receiver, str(result.selected_receiver)),
            "reason": REASONS.get(result.selection_reason, str(result.selection_reason)),
            "blocks_total": result.blocks_total,
            "blocks_ok": result.blocks_ok,
            "mask": "".join(str(mask[i]) for i in range(result.blocks_total)) if status == 0 else "",
            "payload": produced,
            "identity": bytes(result.profile_identity_sha256).hex(),
            "evm_rms": result.evm_rms,
            "primary_holdout_pilot_rms": result.primary_holdout_pilot_rms,
            "mrc_holdout_pilot_rms": result.mrc_holdout_pilot_rms,
            "clipping": result.clipping_evidence,
            "nonfinite": result.nonfinite_evidence,
        }

    def stream_decode(self, profile, samples, chunk=480):
        """Run the C streaming receiver over a capture in fixed chunks; return frame and gap events."""
        x = np.ascontiguousarray(samples, dtype=np.float32)
        channels = 1 if x.ndim == 1 else x.shape[1]
        config = RxConfig(struct_size=48, abi_version=1, channel_count=channels)
        rx = ctypes.c_void_p()
        status = self.c.cyrinx_stream_rx_create(ctypes.byref(profile), ctypes.byref(config), None, ctypes.byref(rx))
        if status != 0:
            raise RuntimeError(f"stream_rx_create returned {status}")
        _, capacity = self.sizes(profile)
        data = (ctypes.c_uint8 * capacity)()
        mask = (ctypes.c_uint8 * profile.block_count)()
        events = []
        flat = x.reshape(-1)
        try:
            frames = len(x)
            for start in range(0, frames + 1, chunk):
                count = min(chunk, frames - start)
                if count > 0:
                    part = flat[start * channels:(start + count) * channels]
                    self.c.cyrinx_stream_rx_push(rx, part.ctypes.data_as(ctypes.POINTER(ctypes.c_float)), count)
                while True:
                    status = self.c.cyrinx_stream_rx_process(rx)
                    while True:
                        event = RxEvent(struct_size=176, abi_version=1)
                        got = self.c.cyrinx_stream_rx_drain(rx, ctypes.byref(event), data, capacity, mask,
                                                            profile.block_count)
                        if got != 0:
                            break
                        events.append(self._event(event, data, mask))
                    if status != -6:
                        break
        finally:
            self.c.cyrinx_stream_rx_destroy(rx)
        return events

    @staticmethod
    def _event(event, data, mask):
        if event.kind == 2:
            return {"kind": "gap", "sequence": event.sequence, "start": event.gap_start_sample,
                    "end": event.gap_end_sample, "overflow": bool(event.gap_causes & 1),
                    "declared": bool(event.gap_causes & 2)}
        produced = bytes(data[:event.payload_bytes])
        bits = "".join(str(mask[i]) for i in range(event.blocks_total))
        return {"kind": "frame", "sequence": event.sequence, "status": event.status,
                "receiver": RECEIVERS.get(event.selected_receiver, str(event.selected_receiver)),
                "reason": REASONS.get(event.selection_reason, str(event.selection_reason)),
                "blocks_total": event.blocks_total, "blocks_ok": event.blocks_ok, "mask": bits,
                "frame_start": event.frame_start_sample, "frame_end": event.frame_end_sample,
                "window_start": event.window_start_sample, "window_end": event.window_end_sample,
                "payload": produced, "payload_sha256": sha256(produced),
                "valid_sha256": sha256(valid_bytes(produced, bits)),
                "identity": bytes(event.profile_identity_sha256).hex(),
                "evm_rms": _metric(event.evm_rms), "primary_holdout_pilot_rms": _metric(event.primary_holdout_pilot_rms),
                "mrc_holdout_pilot_rms": _metric(event.mrc_holdout_pilot_rms)}


def schedule(codec, profile, payloads, lead=24000, gap=12000, tail=24000):
    """A transmission: lead-in silence, each payload's frame with gaps between, tail silence.

    The same layout the app's stream_tx renders (lead-in, gap, tail), so either end can make it.
    Returns (float32 waveform, list of frame start samples).
    """
    parts, starts, position = [np.zeros(lead, np.float32)], [], lead
    for index, data in enumerate(payloads):
        if index:
            parts.append(np.zeros(gap, np.float32))
            position += gap
        frame = codec.encode(profile, data)
        starts.append(position)
        parts.append(frame)
        position += len(frame)
    parts.append(np.zeros(tail, np.float32))
    return np.concatenate(parts), starts
