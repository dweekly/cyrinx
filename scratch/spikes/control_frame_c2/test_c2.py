"""Tests for comparison 2's candidates and harness, on synthetic channels only.

Positive controls: every candidate's blind receiver delivers 13, 16 and 64-byte messages
through a clean channel with a clock offset. Negative controls: a stream carrying a different
message is never scored as delivered; white noise yields no delivery; the transaction scorer
charges failures and gives up at the deadline.
"""
import numpy as np
import pytest

import spike

SR = 48000
CANDS = spike.CANDIDATES


def _stream(x, seed, snr_db=20.0, ppm=30):
    rng = np.random.default_rng(seed)
    ch = dict(ir=np.array([1.0]), tone=np.zeros(0))
    y, _, _ = spike.stream("synthetic", ch, 0, x, seed)
    return y + rng.normal(size=len(y)) * np.sqrt(np.mean(x ** 2) * 10 ** (-snr_db / 10))


@pytest.mark.parametrize("cand", CANDS)
@pytest.mark.parametrize("size", [13, 16, 64])
def test_candidate_delivers_through_a_clean_channel(cand, size):
    msg = bytes(np.random.default_rng(size).integers(0, 256, size, dtype=np.uint8))
    d = "m2p"
    y = _stream(spike.tx(cand, msg, d), seed=size)
    assert msg in spike.rx(cand, y, d)


@pytest.mark.parametrize("cand", CANDS)
def test_a_different_message_is_not_delivered(cand):
    a, b = bytes(range(16)), bytes(range(1, 17))
    got = spike.rx(cand, _stream(spike.tx(cand, b, "p2m"), seed=3), "p2m")
    assert a not in got and b in got


@pytest.mark.parametrize("cand", CANDS)
def test_white_noise_delivers_nothing(cand):
    x = np.random.default_rng(11).normal(size=20 * SR) * 0.01
    assert spike.rx(cand, x, "m2p") == []


def test_transaction_scorer_charges_failures_and_gives_up():
    # round 2.5 s; first sequence: request lost, then both delivered -> 5.0 s
    out = [False, True, True]
    back = [True, True]
    assert spike.sequences(out, back, 2.5, 10)[:1] == [5.0]
    # every request lost: one failed sequence per 8 rounds (20 s / 2.5 s), charged as inf
    times = spike.sequences([False] * 16, [True] * 16, 2.5, 10)
    assert times == [float("inf"), float("inf")]


def test_qpsk_mapping_is_signed():
    import compact_ofdm
    v = compact_ofdm._qpsk(np.array([0, 1, 1, 0], dtype=np.uint8))
    assert np.allclose(v * np.sqrt(2), [1 - 1j, -1 + 1j])


@pytest.mark.parametrize("offset_s", [0.0, 1.25, 2.2, 3.7])
def test_bearer_scan_finds_a_frame_at_any_offset(offset_s):
    """Reviews of runs 1 and 2: frames 2.2 s and 1.25 s into silence fell between windows."""
    w = spike.tx("frame-bearer", bytes(range(16)), "m2p")
    x = np.concatenate([np.zeros(int(offset_s * SR)), w, np.zeros(3 * SR)])
    assert spike.bearer_scan(x, "m2p")


def test_order_statistic_does_not_interpolate_censored_times():
    inf = float("inf")
    assert spike.order_statistic([1.0, 2.0, inf, inf], 0.9) == inf
    assert spike.order_statistic([1.0, 2.0, 3.0, inf], 0.5) == 2.0
    assert spike.finite({"a": inf, "b": [float("nan"), 1.0]}) == {"a": None, "b": [None, 1.0]}
