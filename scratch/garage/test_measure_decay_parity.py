"""The C delay-spread readout and guard energies against delay_spread.measure and band_spread.

Every acquisition fixture of test_delay_spread.py's kinds -- single taps, discrete reflections,
diffuse decays with and without capture noise, short horizons, recordings that end early -- is
read by both, and every field is compared: each threshold's state, figure and interval, whether
the tail was truncated, where, and the decay fit. The C readout takes the same tail and noise
power the Python one does, so differences can come only from evaluation order (polyfit against
a closed-form line, numpy's pairwise sums against sequential ones).
"""

import os

import numpy as np
import pytest
from scipy.signal import fftconvolve

import acquire
import band_spread as B
import delay_spread as ds
import freqresp as F
from test_delay_spread import acquire_through, channel, diffuse

M = pytest.importorskip("measure_c")

STATUS = {ds.OK: M.VALID, ds.INVALID: None, ds.NOISE_LIMITED: M.NOISE_LIMITED,
          ds.WINDOW_LIMITED: M.WINDOW_LIMITED, ds.UNRESOLVED_AT_HORIZON: M.UNRESOLVED_AT_HORIZON,
          ds.UNSUPPORTED_FIT: M.UNSUPPORTED_FIT}
FIXTURE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "mac_selfcal_ir.npz")


@pytest.fixture(scope="module")
def lib():
    try:
        return M.load()
    except FileNotFoundError as exc:
        pytest.skip(f"C measurement library not built: {exc}")


def assert_same_readout(out, ref, tol_ms=1e-6):
    """Field-by-field agreement of a C decay result with a delay_spread.DelaySpread."""
    assert out.validity == STATUS[ref.status], (out.validity, ref.status, ref.detail)
    assert bool(out.truncated) == ref.truncated
    if ref.truncation_ms is not None:
        assert out.truncation_ms == pytest.approx(ref.truncation_ms, abs=tol_ms)
    if ref.fit_slope_db_per_ms is not None:
        assert out.fit_slope_db_per_ms == pytest.approx(ref.fit_slope_db_per_ms, rel=1e-6)
    for i, db in enumerate(ds.THRESHOLDS_DB):
        r, c = ref.at(db), out.readings[i]
        assert c.threshold_db == db
        assert c.validity == STATUS[r.status], (db, c.validity, r.status, r.detail)
        if r.usable:
            assert c.ms == pytest.approx(r.ms, abs=tol_ms)
            assert c.ms_low == pytest.approx(r.ms_interval[0], abs=tol_ms)
            assert c.ms_high == pytest.approx(r.ms_interval[1], abs=tol_ms)
            assert bool(c.truncated) == r.truncated


CASES = {
    "single tap": lambda: acquire_through(channel([(0.0, 1.0)])),
    "30 ms reflection": lambda: acquire_through(channel([(0.0, 1.0), (30.0, 0.5)])),
    "150 ms reflection": lambda: acquire_through(channel([(0.0, 1.0), (150.0, 0.5)]), horizon_ms=250.0),
    "knife edge in noise": lambda: acquire_through(channel([(0.0, 1.0), (30.0, 0.33)]), noise_rms=0.02,
                                                   horizon_ms=500.0, seed=11),
    "diffuse 99 ms clean": lambda: acquire_through(diffuse(99.0, seed=27), horizon_ms=500.0, seed=27),
    "diffuse 99 ms noisy": lambda: acquire_through(diffuse(99.0, seed=27), noise_rms=2.0, horizon_ms=500.0,
                                                   seed=27),
    "diffuse 300 ms moderate noise": lambda: acquire_through(diffuse(300.0, seed=3), noise_rms=2e-3,
                                                             horizon_ms=500.0, seed=3),
    "diffuse 400 ms short horizon": lambda: acquire_through(diffuse(400.0, seed=4), noise_rms=2e-4,
                                                            horizon_ms=60.0, seed=4),
    "impulse in stationary noise": lambda: acquire_through(channel([(0.0, 1.0)]), noise_rms=0.05, seed=5),
    "drowned": lambda: acquire_through(channel([(0.0, 1.0)]), noise_rms=50.0, seed=6),
}


_ACQUIRED = {}


def acquired(name):
    """Each case's acquisition, made once and shared by the tests that read it."""
    if name not in _ACQUIRED:
        _ACQUIRED[name] = CASES[name]()
    return _ACQUIRED[name]


@pytest.mark.parametrize("name", sorted(CASES))
def test_readout_matches_delay_spread_measure(lib, name):
    acq, noise = acquired(name)
    ref = ds.measure(acq, noise)
    support = M.SUPPORT_OK if acq.support == acquire.SUPPORT_OK else M.SUPPORT_RECORDING_ENDED_EARLY
    out = M.delay_spread(acq.tail, noise.power, support, acq.horizon_ms)
    assert_same_readout(out, ref)


def test_a_recording_that_ended_early_matches(lib):
    x, inv = F.make_ess()
    captured = fftconvolve(x, channel([(0.0, 1.0), (30.0, 0.5)]))[: len(x) + int(0.02 * F.SR)]
    acq = acquire.deconvolve(captured, inv, F.SR, horizon_ms=250.0)
    ref = ds.measure(acq, ds.NoiseReference.negligible())
    out = M.delay_spread(acq.tail, 0.0, M.SUPPORT_RECORDING_ENDED_EARLY, acq.horizon_ms)
    assert_same_readout(out, ref)
    assert out.support == M.SUPPORT_RECORDING_ENDED_EARLY


def test_the_retained_mac_capture_matches(lib):
    data = np.load(FIXTURE)
    ir, peak = data["ir"], int(data["peak_idx"])
    acq = acquire.Acquisition(ir=ir, peak_idx=peak, sr=F.SR, horizon_ms=1000.0 * (len(ir) - peak) / F.SR,
                              requested_horizon_ms=float(data["horizon_ms"]), support=acquire.SUPPORT_OK)
    noise = ds.NoiseReference(float(data["noise_power"]), 1, 1.0) if "noise_power" in data.files \
        else ds.NoiseReference.negligible()
    ref = ds.measure(acq, noise)
    out = M.delay_spread(acq.tail, noise.power, M.SUPPORT_OK, acq.horizon_ms)
    assert_same_readout(out, ref)


def test_malformed_responses_are_refused_like_python(lib):
    acq, _ = acquire_through(channel([(0.0, 1.0)]))
    broken = acq.tail.copy()
    broken[3] = np.nan
    assert M.delay_spread(broken, 0.0, M.SUPPORT_OK, 250.0).validity == M.INVALID_NONFINITE
    assert M.delay_spread(np.zeros(1000), 0.0, M.SUPPORT_OK, 250.0).validity == M.INVALID_SILENT
    assert M.delay_spread(np.ones(1), 0.0, M.SUPPORT_OK, 250.0).validity == M.INVALID_TOO_SHORT
    # Nonzero samples whose squares all underflow have no energy curve: Python calls this silent.
    tail = 1e-200 * np.exp(-np.arange(24_000) / 23.0)
    acq = acquire.Acquisition(ir=tail, peak_idx=0, sr=F.SR, horizon_ms=500.0, requested_horizon_ms=500.0,
                              support=acquire.SUPPORT_OK)
    assert ds.measure(acq, ds.NoiseReference.negligible()).status == "invalid"
    assert M.delay_spread(tail, 0.0, M.SUPPORT_OK, 500.0).validity == M.INVALID_SILENT


GUARDS = [240, 768, 2048, 4096, 8192]


def test_a_very_quiet_echo_is_not_lost_to_rounding(lib):
    """The review case of issue #195: 178 dB between the best window and the rest."""
    tail = np.exp(-np.arange(24_000) / 400.0)
    energy = tail ** 2
    truth = 10 * np.log10(energy[:8192].sum() / energy[8192:].sum())
    assert truth == pytest.approx(177.89, abs=0.01)
    assert B.guard_ratio_db(tail, 0.0, 8192.5 / 48.0, F.SR) == pytest.approx(truth, abs=1e-6)
    (measured,) = M.guard_energy(tail, 0.0, [8192])
    assert measured.ser_validity == M.VALID
    assert measured.signal_to_echo_db == pytest.approx(truth, abs=1e-6)


@pytest.mark.parametrize("name", sorted(CASES))
def test_signal_to_echo_matches_band_spread(lib, name):
    acq, noise = acquired(name)
    out = M.guard_energy(acq.tail, noise.power, GUARDS)
    energy = acq.tail ** 2
    total = energy.sum()
    for g, e in zip(GUARDS, out):
        want = B.guard_ratio_db(acq.tail, noise.power, (g + 0.5) / 48.0, F.SR)  # int() of it is g
        if g >= len(acq.tail):
            assert e.ser_validity == M.WINDOW_LIMITED and e.validity == M.WINDOW_LIMITED
            continue
        if want is None:
            assert e.ser_validity == M.NOISE_LIMITED
        else:
            assert e.ser_validity == M.VALID
            assert e.signal_to_echo_db == pytest.approx(want, abs=1e-6)
        assert e.late_fraction_raw == pytest.approx(energy[g:].sum() / total, rel=1e-9, abs=1e-15)
        late_c = energy[g:].sum() - noise.power * (len(energy) - g)
        total_c = total - noise.power * len(energy)
        if total_c <= 0:
            assert e.validity == M.NOISE_LIMITED
        else:
            assert e.validity == M.VALID
            assert e.late_fraction == pytest.approx(min(1.0, max(0.0, late_c / total_c)), rel=1e-9, abs=1e-15)


def test_a_multichannel_tail_is_refused(lib):
    with pytest.raises(ValueError):
        M.delay_spread(np.zeros((4800, 2)), 0.0, M.SUPPORT_OK, 100.0)
    with pytest.raises(ValueError):
        M.guard_energy(np.zeros((4800, 2)), 0.0)
