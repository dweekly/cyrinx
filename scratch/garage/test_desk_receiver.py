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


def _resample(x, ppm, half=32):
    """x read at times i * (1 + ppm 1e-6), Hann-windowed sinc; independent of the codec's resampler."""
    t = np.arange(len(x)) * (1.0 + ppm * 1e-6)
    base = np.floor(t).astype(np.int64)
    frac = t - base
    out = np.zeros(len(x))
    for offset in range(1 - half, half + 1):
        idx = base + offset
        ok = (idx >= 0) & (idx < len(x))
        d = frac - offset
        out[ok] += x[idx[ok]] * (np.sinc(d) * (0.5 + 0.5 * np.cos(np.pi * d / half)))[ok]
    return out


def _capture(codec, seed, ppm, snr_db=25.0):
    cfg = codec.make_cfg(**LONG)
    payload = np.random.default_rng(seed).integers(0, 256, codec.geometry(cfg).payload_bytes, np.uint8).tobytes()
    x = np.concatenate([np.zeros(3000), np.asarray(codec.encode(cfg, payload), float), np.zeros(6000)])
    if ppm:
        x = _resample(x, -ppm)  # needs about +ppm to undo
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


@pytest.mark.parametrize("ppm", [-180.0, 180.0])
def test_an_estimate_never_leaves_its_search_bound(codec, receiver, ppm):
    cfg, _, x = _capture(codec, 5, ppm)
    estimate, _ = receiver.estimate(cfg, x, 150.0)
    assert abs(estimate) <= 150.0


def test_coherent_fit_stays_unambiguous_with_few_pilots(codec, receiver):
    """A pilot every 256 bins leaves four pilots: slopes 2 pi / 256 apart then agree on every pilot.
    A clean frame must still decode (found by review: 0 of 8 before the search was bounded)."""
    cfg = codec.make_cfg(pilot_every=256, n_sym=10, rate="1/2")
    payload = np.random.default_rng(42).integers(0, 256, codec.geometry(cfg).payload_bytes, np.uint8).tobytes()
    x = np.concatenate([np.zeros(3000), np.asarray(codec.encode(cfg, payload), float), np.zeros(6000)])
    for mode in (receiver.RELEASED, receiver.CLOCK_CORRECTED):
        decoded = receiver.decode(cfg, x, receiver=mode)
        assert codec.ordered_verified_blocks(decoded, payload) == codec.geometry(cfg).n_blocks, mode


def test_an_explicit_library_is_used_for_sizing_too(codec, receiver):
    """Geometry comes from the library passed in, so a replay needs only that library."""
    cfg, payload, x = _capture(codec, 6, 0.0)
    library = codec._default_codec()._lib  # noqa: SLF001
    decoded = receiver.decode(cfg, x, receiver=receiver.CLOCK_CORRECTED, library=library)
    assert codec.ordered_verified_blocks(decoded, payload) == codec.geometry(cfg).n_blocks
