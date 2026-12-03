"""Candidate (d), the baseline: the live link's frame bearer (docs/LIVE_LINK.md).

A control message travels as the first bytes of one whole frame of the transmit profile:
profile 12 Mac to phone (3.97 s), profile 14 phone to Mac (4.22 s), zero-filled after the
envelope `C7`, kind 1, a 16-bit big-endian length, the message, CRC-32 (zlib) of everything
before it. The receiver is the C batch decoder with the profile's own receiver (the
clock-corrected one for these profiles) on one microphone; a delivery needs block 0 valid, the
envelope and its CRC intact and the message equal to what was sent.

The batch decoder is given the whole received stream (lead-in silence, frame, tail): it finds
the frame's chirp itself, so acquisition is blind within the stream. The live link runs the
streaming receiver over the same demodulator; its stream handling is not exercised here.
"""
import ctypes
import zlib

import numpy as np

import clib_core

PROFILE = {"m2p": 12, "p2m": 14}


class Profile(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint32) for name in (
        "struct_size", "abi_version", "id", "classification", "modulation", "code_rate")] + [
        ("low_frequency_hz", ctypes.c_double), ("high_frequency_hz", ctypes.c_double)] + [
        (name, ctypes.c_uint32) for name in (
            "fft_size", "cyclic_prefix", "sample_rate", "pilot_every", "symbol_count", "block_count")] + [
        (name, ctypes.c_double) for name in ("amplitude", "clip_sigma", "chirp_f0", "chirp_f1")] + [
        ("identity_sha256", ctypes.c_uint8 * 32), ("payload_scrambler", ctypes.c_uint32),
        ("receiver", ctypes.c_uint32)]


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


_P = {}


def profile(pid):
    if pid not in _P:
        p = Profile(struct_size=136, abi_version=2)
        if clib_core.lib().cyrinx_profile_v2_get_by_id_all(ctypes.c_uint32(pid), ctypes.byref(p)) != 0:
            raise ValueError(pid)
        r, byte, sample = Result(struct_size=136, abi_version=1), ctypes.c_uint8(), ctypes.c_float()
        clib_core.lib().cyrinx_batch_encode_v2(ctypes.byref(p), ctypes.byref(byte), ctypes.c_size_t(0),
                                               ctypes.byref(sample), ctypes.c_size_t(0), ctypes.byref(r))
        _P[pid] = (p, int(r.logical_frame_samples), int(r.payload_bytes_required), int(r.blocks_total))
    return _P[pid]


def envelope(message):
    head = bytes([0xC7, 1]) + len(message).to_bytes(2, "big") + message
    return head + zlib.crc32(head).to_bytes(4, "big")


def frame_samples(direction):
    return profile(PROFILE[direction])[1]


def encode(message, direction):
    p, frame, capacity, _ = profile(PROFILE[direction])
    data = envelope(message)
    data += bytes(capacity - len(data))
    buf = (ctypes.c_float * frame)()
    r = Result(struct_size=136, abi_version=1)
    src = (ctypes.c_uint8 * len(data)).from_buffer_copy(data)
    st = clib_core.lib().cyrinx_batch_encode_v2(ctypes.byref(p), src, ctypes.c_size_t(len(data)), buf,
                                                ctypes.c_size_t(frame), ctypes.byref(r))
    if st != 0:
        raise ValueError(f"encode {st}")
    return np.frombuffer(buf, dtype=np.float32).astype(float)


def decode(rx, direction):
    """The control message the frame in rx carries, or None."""
    p, frame, capacity, blocks = profile(PROFILE[direction])
    x = np.ascontiguousarray(rx, dtype=np.float32)
    batch = Input(struct_size=80, abi_version=1, channel_count=1)
    batch.channels[0] = View(x.ctypes.data_as(ctypes.POINTER(ctypes.c_float)), len(x), 0, 1, 0)
    payload, mask = (ctypes.c_uint8 * capacity)(), (ctypes.c_uint8 * blocks)()
    r = Result(struct_size=136, abi_version=1)
    st = clib_core.lib().cyrinx_batch_decode_v2(ctypes.byref(p), ctypes.byref(batch), payload,
                                                ctypes.c_size_t(capacity), mask, ctypes.c_size_t(blocks),
                                                ctypes.byref(r))
    if st != 0 or not mask[0]:
        return None
    b = bytes(payload[:256])
    if b[0] != 0xC7 or b[1] != 1:
        return None
    n = int.from_bytes(b[2:4], "big")
    if n > 64 or zlib.crc32(b[:4 + n]).to_bytes(4, "big") != b[4 + n:8 + n]:
        return None
    return b[4:4 + n]
