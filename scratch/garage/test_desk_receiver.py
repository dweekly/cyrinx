"""The codec's per-decode receiver choice, through its internal entry point (desk_receiver.py).

Generated frames only. The released receiver must equal the public automatic decoder bit for
bit; the clock-corrected one must recover a long-symbol frame with a clock offset.
"""

import struct

import numpy as np
import pytest

LONG = dict(bits_per_bin=4, rate="1/2", n_sym=10, f_lo=300, f_hi=23000, nfft=8192, cp=8192, amp=0.5)
"""The geometry of the 2026-11-30 ladder cell 16qam-full-g171."""


@pytest.fixture(scope="module")
def receiver(codec):
    return pytest.importorskip("desk_receiver")


def _capture(codec, seed, ppm, snr_db=25.0):
    clock_offset = pytest.importorskip("clock_offset")
    cfg = codec.make_cfg(**LONG)
    payload = np.random.default_rng(seed).integers(0, 256, codec.geometry(cfg).payload_bytes, np.uint8).tobytes()
    x = np.concatenate([np.zeros(3000), np.asarray(codec.encode(cfg, payload), float), np.zeros(6000)])
    if ppm:
        x = np.asarray(clock_offset.resample(x, -ppm), float)  # needs +ppm to undo
    rng = np.random.default_rng(seed + 1000)
    sigma = np.sqrt(np.mean(x[np.abs(x) > 0] ** 2) / 10 ** (snr_db / 10))
    return cfg, payload, x + rng.normal(size=len(x)) * sigma


def test_released_receiver_is_the_public_automatic_decoder(codec, receiver):
    cfg, _, x = _capture(codec, 3, 30.0)
    y = np.roll(x, 7) * 0.8
    internal = receiver.decode(cfg, x, y, receiver=receiver.RELEASED)
    public = codec.decode2_auto_v1(cfg, x, y)
    assert internal["payload"] == public["payload"]
    assert internal["block_valid"] == public["block_valid"]
    assert struct.pack("<d", internal["evm"]) == struct.pack("<d", public["evm"])


@pytest.mark.parametrize("ppm", [-60.0, -30.0, 0.0, 30.0, 60.0])
def test_clock_corrected_receiver_recovers_every_block(codec, receiver, ppm):
    cfg, payload, x = _capture(codec, 11, ppm)
    decoded = receiver.decode(cfg, x, receiver=receiver.CLOCK_CORRECTED)
    assert codec.ordered_verified_blocks(decoded, payload) == codec.geometry(cfg).n_blocks


def test_clock_corrected_receiver_recovers_what_the_released_one_loses(codec, receiver):
    cfg, payload, x = _capture(codec, 12, 60.0)
    released = receiver.decode(cfg, x, receiver=receiver.RELEASED)
    corrected = receiver.decode(cfg, x, receiver=receiver.CLOCK_CORRECTED)
    assert codec.ordered_verified_blocks(corrected, payload) == codec.geometry(cfg).n_blocks
    assert codec.ordered_verified_blocks(released, payload) < codec.geometry(cfg).n_blocks


def test_unknown_receiver_and_scrambler_are_refused(codec, receiver):
    cfg, _, x = _capture(codec, 4, 0.0)
    assert receiver.decode(cfg, x, receiver=2) is None
    assert receiver.decode(cfg, x, scrambler=9) is None
