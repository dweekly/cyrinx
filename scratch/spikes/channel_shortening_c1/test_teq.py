"""Tests for the shortening filter and its harness, on synthetic channels only.

Positive control: a registered 5 ms-guard frame through a synthetic room whose late energy lies
far beyond the guard decodes almost nothing as it is, and decodes in full after a filter trained
on a different frame through the same room used as a known probe (arm A2).
Negative controls: a filter trained on a different room does not rescue it; no arm reads the
scoring payload.
"""
import numpy as np
import pytest

import arms
import corpus
import teq

SR = 48000
PRIMARY_PROBE = dict(precursor=1000, tail=12000, ridge=3e-4, target_len=200, lam=1e-2, filt_len=65536)


def room(seed, tail_ms=60.0, drr_db=0.0, n=int(0.2 * SR)):
    """Direct path at delay 0, then a white Gaussian tail from 1 ms whose envelope falls 20 dB in tail_ms."""
    rng = np.random.default_rng(seed)
    t = np.arange(n) / SR
    h = rng.normal(size=n) * 10 ** (-t / (tail_ms / 1000))
    h[:48] = 0.0
    h *= np.sqrt(10 ** (-drr_db / 10) / np.sum(h ** 2))
    h[0] = 1.0
    return h


@pytest.fixture(scope="module")
def profile2():
    c = corpus.codec()
    prof = c.profile(2)
    payloads = [np.random.default_rng(s).bytes(75 * 256) for s in (7, 8)]
    txs = [c.encode(prof, p).astype(float) for p in payloads]
    REF[:] = [np.concatenate([corpus.reference_prefix(lambda p: c.encode(prof, p), 75 * 256,
                                                      corpus.PREAMBLE + 2 * (2048 + 240)), np.zeros(1)])]
    return prof, payloads, txs


class Sealed(bytes):
    """A payload that fails the test if an arm reads it."""

    def __getitem__(self, item):
        raise AssertionError("an arm read the scoring payload")


def make_frame(prof, payload, tx, rx, slot=0):
    return corpus.Frame(key=f"synthetic/{slot}", archive="synthetic", route="mac>synthetic", device="synthetic",
                        direction="down", session_time=0.0, offset_s=slot * (len(tx) + 12000) / SR,
                        cell="profile2", guard_samples=240, nfft=2048, rx=rx, tx=tx,
                        known_prefix=corpus.PREAMBLE + 2 * (2048 + 240), cfg=corpus.profile_cfg(prof), scrambler=0,
                        expected=payload, blocks=75, airtime_s=len(tx) / SR,
                        extra=dict(schedule_index=slot, step=len(tx) + 12000, capture="synthetic"),
                        ref_prefix=REF[0][:corpus.PREAMBLE + 2 * (2048 + 240)], app_bytes=len(payload),
                        order=(0, slot))


REF = []  # the payload-independent reference prefix, filled by the fixture


def through(tx, h, snr_db, seed):
    rng = np.random.default_rng(seed)
    x = np.concatenate([np.zeros(corpus.LEAD), tx, np.zeros(corpus.TAIL)])
    y = np.convolve(x, h)[:len(x)]
    p = np.mean(y[corpus.LEAD:corpus.LEAD + len(tx)] ** 2)
    return (y + rng.normal(size=len(y)) * np.sqrt(p * 10 ** (-snr_db / 10)))[None, :]


def test_profile_cfg_encodes_like_the_registered_profile(profile2):
    prof, payloads, txs = profile2
    import clib
    ours = np.asarray(clib.encode(corpus.profile_cfg(prof), payloads[0]), dtype=float)
    assert len(ours) == len(txs[0])
    assert np.max(np.abs(ours - txs[0])) < 1e-5


def test_apply_delays_by_first_delay():
    y = np.zeros(100)
    y[10] = 1.0
    for first in (-5, 0, 7):
        z = teq.apply(y, np.array([1.0, 0.5]), first)
        assert z[10 + first] == pytest.approx(1.0)
        assert z[11 + first] == pytest.approx(0.5)


def test_estimate_recovers_a_known_response(profile2):
    _, _, txs = profile2
    h = room(1, n=2000)
    y = np.convolve(txs[0], h)[:len(txs[0])]
    est, resid, sig = teq.estimate_channel(txs[0][:20000], y, 0, 2000, ridge_rel=1e-6, maxiter=200)
    assert 10 * np.log10(sig / resid) > 30
    assert np.max(np.abs(est - h)) < 0.05


def test_receiver_clock_resampling_matches_the_decoder_convention():
    x = np.sin(2 * np.pi * 1000 * np.arange(48000) / SR)
    y = teq.to_receiver_clock(x, 100.0)
    # A receiver clock 100 ppm fast records the 1 kHz tone at 1000 / (1 + 1e-4) cycles per sample.
    f = np.fft.rfft(y[1000:-1000] * np.hanning(len(y) - 2000), 1 << 22)
    peak = np.argmax(np.abs(f)) * SR / (1 << 22)
    assert peak == pytest.approx(1000 / (1 + 1e-4), abs=0.02)


def _probe_case(profile2, train_room, test_room):
    prof, payloads, txs = profile2
    train = make_frame(prof, Sealed(payloads[0]), txs[0], through(txs[0], train_room, 30.0, 11), slot=0)
    test_rx = through(txs[1], test_room, 30.0, 12)
    test = make_frame(prof, payloads[1], txs[1], test_rx, slot=1)
    trained = arms.probe(train, PRIMARY_PROBE, 0.0)
    return test, trained


def test_probe_filter_rescues_a_short_guard_frame(profile2):
    test, trained = _probe_case(profile2, room(2), room(2))
    assert corpus.decode(test, test.rx, 1)[0] < 10
    assert corpus.decode(test, trained.apply(test), 1)[0] >= 73
    assert trained.figures()["shortening_db"] > 10


def test_probe_from_another_room_does_not_rescue(profile2):
    test, trained = _probe_case(profile2, room(3), room(4))
    assert corpus.decode(test, trained.apply(test), 1)[0] < 10


def test_own_training_never_reads_the_payload(profile2):
    prof, payloads, txs = profile2
    f = make_frame(prof, Sealed(payloads[0]), txs[0], through(txs[0], room(5), 30.0, 13))
    z, trained = arms.own(f, dict(PRIMARY_PROBE, precursor=800, tail=8000, ridge=1e-3))
    assert z.shape == (1, f.rx.shape[1])


@pytest.mark.parametrize("lock_offset", [0, 450, -700])
def test_capture_ppm_from_frame_spacing(profile2, lock_offset):
    """The second frame's window may be cut at a different arrival (a reflection 450 samples
    away was seen on the Pixel); the clock estimate must not depend on it. Regression for run 1,
    whose search window was too narrow for that and returned a wrong offset."""
    prof, payloads, txs = profile2
    ppm = 40.0
    gap = np.zeros(12000)
    stream = np.concatenate([np.zeros(5000), txs[0], gap, txs[1], gap])
    rx = teq.to_receiver_clock(stream, ppm)
    step = len(txs[0]) + 12000
    frames = []
    for slot in range(2):
        at_nominal = 5000 + slot * step
        at = int(round(at_nominal * (1 + ppm * 1e-6))) + (lock_offset if slot else 0)
        win = rx[at - corpus.LEAD:at + len(txs[0]) + corpus.TAIL][None, :]
        f = make_frame(prof, payloads[slot], txs[slot], win, slot)
        f.offset_s = at / SR
        frames.append(f)
    assert arms.capture_ppm(frames) == pytest.approx(ppm, abs=1.0)
    # Payload samples after the known prefix must not move the estimate (Codex review of run 2).
    for f in frames:
        f.rx = f.rx.copy()
        tail = f.rx.shape[1] - corpus.LEAD - f.known_prefix
        f.rx[0, corpus.LEAD + f.known_prefix:] = np.random.default_rng(5).normal(size=tail)
    assert arms.capture_ppm(frames) == pytest.approx(ppm, abs=1.0)
    # A frame not yet received by decode time is not used: decoding the first frame has no estimate.
    assert arms.capture_ppm(frames, upto=frames[0]) == 0.0


def test_capture_ppm_ignores_payload_on_an_earlier_path(profile2):
    """A direct path 450 samples before a stronger reflection: the window is cut at the
    reflection, so payload on the direct path must not reach the clock estimate (review round 2)."""
    prof, payloads, txs = profile2
    ppm = 30.0
    h = np.zeros(1200)
    h[0], h[450] = 0.5, 1.0
    estimates = []
    for other in (payloads[1], np.random.default_rng(99).bytes(75 * 256)):
        tx1 = corpus.codec().encode(prof, other).astype(float)
        gap = np.zeros(12000)
        stream = np.concatenate([np.zeros(5000), txs[0], gap, tx1, gap])
        rx = teq.to_receiver_clock(np.convolve(stream, h)[:len(stream)], ppm)
        step = len(txs[0]) + 12000
        frames = []
        for slot, tx in enumerate((txs[0], tx1)):
            at = int(round((5000 + 450 + slot * step) * (1 + ppm * 1e-6)))
            win = rx[at - corpus.LEAD:at + len(tx) + corpus.TAIL][None, :]
            f = make_frame(prof, other if slot else payloads[0], tx, win, slot)
            f.offset_s = at / SR
            frames.append(f)
        estimates.append(arms.capture_ppm(frames, upto=frames[1]))
    assert estimates[0] == pytest.approx(ppm, abs=1.0)
    # Equal up to the transmitter clip, which scales the transmitted prefix by the payload slightly.
    assert estimates[0] == pytest.approx(estimates[1], abs=1e-3)


def test_capture_ppm_pairs_scrambled_and_unscrambled_profiles_of_one_geometry():
    """Profiles 6 and 1 share a geometry; their reference prefixes differ only in clip scale."""
    c = corpus.codec()
    kp = corpus.PREAMBLE + 2 * (2048 + 768)
    refs = [corpus.reference_prefix(lambda p, pr=c.profile(i): c.encode(pr, p), 75 * 256, kp) for i in (6, 1)]
    assert not np.array_equal(*refs)
    assert arms._correlation(*refs) >= 0.999


def test_delivered_bits_count_application_bytes_only():
    assert corpus.delivered_bits([True] * 75, 128) == 1024
    assert corpus.delivered_bits([False] + [True] * 74, 128) == 0
    assert corpus.delivered_bits([True, True, False], 600) == 8 * 512


def test_own_training_uses_the_payload_independent_reference(profile2):
    prof, payloads, txs = profile2
    f = make_frame(prof, payloads[0], txs[0], through(txs[0], room(5), 30.0, 13))
    assert not np.array_equal(f.ref_prefix, txs[0][:f.known_prefix])  # clipping makes them differ
    assert np.corrcoef(f.ref_prefix, txs[0][:f.known_prefix])[0, 1] > 0.99
    # The arm itself must not read the transmitted frame: changing only frame.tx changes nothing.
    import spike
    _, a = arms.own(f, spike.OWN)
    f.tx = np.zeros_like(f.tx)
    _, b = arms.own(f, spike.OWN)
    assert np.array_equal(a.filters[0]["w"], b.filters[0]["w"])


def test_own_training_ignores_payload_on_an_earlier_path(profile2):
    """Review of run 4: a path 878 samples before the alignment brought payload into the last
    received samples of the known prefix. With the margin, changing only the payload after the
    prefix leaves the filter unchanged."""
    import spike
    prof, payloads, txs = profile2
    h = np.zeros(1200)
    h[0], h[878] = 0.6, 1.0
    filters = []
    for other in (payloads[0], np.random.default_rng(42).bytes(75 * 256)):
        tx = corpus.codec().encode(prof, other).astype(float)
        x = np.concatenate([np.zeros(corpus.LEAD - 878), tx, np.zeros(corpus.TAIL + 878)])
        rx = np.convolve(x, h)[:len(x)][None, :]
        f = make_frame(prof, other, tx, rx)
        _, tr = arms.own(f, spike.OWN)
        filters.append(tr.filters[0]["w"])
    rel = np.max(np.abs(filters[0] - filters[1])) / np.max(np.abs(filters[0]))
    print("relative difference", rel)
    assert rel < 1e-3  # the transmitter clip still scales the received prefix by the payload slightly


def test_capture_ppm_uses_a_scrambled_and_unscrambled_pair():
    """Review of run 4: the pairing must be exercised through capture_ppm, not only the correlation."""
    c = corpus.codec()
    kp = corpus.PREAMBLE + 2 * (2048 + 768)
    profs = [c.profile(6), c.profile(1)]
    pays = [np.random.default_rng(s).bytes(75 * 256) for s in (1, 2)]
    txs = [c.encode(p, d).astype(float) for p, d in zip(profs, pays)]
    refs = [corpus.reference_prefix(lambda d, pr=p: c.encode(pr, d), 75 * 256, kp) for p in profs]
    ppm, gap = 25.0, np.zeros(12000)
    stream = teq.to_receiver_clock(np.concatenate([np.zeros(5000), txs[0], gap, txs[1], gap]), ppm)
    step = len(txs[0]) + 12000
    frames = []
    for slot in range(2):
        at = int(round((5000 + slot * step) * (1 + ppm * 1e-6)))
        win = stream[at - corpus.LEAD:at + len(txs[0]) + corpus.TAIL][None, :]
        f = make_frame(profs[slot], pays[slot], txs[slot], win, slot)
        f.known_prefix, f.ref_prefix, f.offset_s = kp, refs[slot], at / SR
        frames.append(f)
    assert arms.capture_ppm(frames, upto=frames[1]) == pytest.approx(ppm, abs=1.0)
