"""The C measurements against the Python references they were ported from, on generated inputs.

Each test builds a recording, runs the Python reference (or numpy directly) and the C core on
the same float32 samples, and requires agreement within a stated tolerance. The tolerances are
for floating-point evaluation order (direct convolution in numpy against FFT convolution in C,
for example), not for any approximation in the port.
"""

import numpy as np
import pytest
from scipy.signal import fftconvolve

import acquire
import delay_spread as ds
import freqresp as F

M = pytest.importorskip("measure_c")


@pytest.fixture(scope="module")
def lib():
    try:
        return M.load()
    except FileNotFoundError as exc:
        pytest.skip(f"C measurement library not built: {exc}")


@pytest.fixture(scope="module")
def sounder(lib):
    return M.Sounder(0.5)


def _f32(x):
    return np.asarray(x, dtype=np.float32).astype(np.float64)


def test_the_sweep_is_bit_identical_to_make_ess(lib):
    for amp in (0.5, 0.25, 1.0):
        x, _ = F.make_ess(amp=amp)
        assert np.array_equal(M.ess_v1(amp), x)


def _capture(taps, lead, tail, noise, seed):
    x, _ = F.make_ess(amp=0.5)
    h = np.zeros(max(d for d, _ in taps) + 1)
    for d, g in taps:
        h[d] += g
    body = fftconvolve(x.astype(np.float64), h)
    cap = np.concatenate([np.zeros(lead), body, np.zeros(tail)])
    return cap + np.random.default_rng(seed).normal(size=len(cap)) * noise


@pytest.mark.parametrize("lead,tail,horizon_ms", [(10_000, 48_000, 500.0), (3_000, 4_000, 500.0),
                                                  (20_000, 30_000, 120.0)])
def test_impulse_response_matches_acquire_deconvolve(sounder, lead, tail, horizon_ms):
    cap = _f32(_capture([(0, 1.0), (311, 0.5), (4000, 0.1)], lead, tail, 1e-4, seed=lead))
    _, inv = F.make_ess(amp=0.5)
    ref = acquire.deconvolve(cap, inv, F.SR, horizon_ms=horizon_ms)
    out, ir = sounder.impulse_response(cap, horizon_samples=int(horizon_ms * 48), pre_tap_samples=240)
    assert out.validity == M.VALID
    assert out.peak_offset == ref.peak_idx
    assert len(ir) == len(ref.ir)
    assert out.horizon_ms == pytest.approx(ref.horizon_ms, abs=1e-9)
    assert (out.support == M.SUPPORT_OK) == (ref.support == acquire.SUPPORT_OK)
    # Two FFT convolutions, scipy's and the C core's: agreement to 1e-12 of the main tap.
    assert np.max(np.abs(ir - ref.ir)) < 1e-12 * np.max(np.abs(ref.ir))


def test_deconvolution_matches_the_convolution_sum(sounder):
    """Both FFT deconvolutions against the defining sum, evaluated directly at the main tap, at
    both reflections and at 200 other lags. Summing every lag takes minutes."""
    cap = _f32(_capture([(0, 1.0), (311, 0.5), (4000, 0.1)], 3_000, 30_000, 1e-4, seed=8))
    _, inv = F.make_ess(amp=0.5)
    ref = acquire.deconvolve(cap, inv, F.SR, horizon_ms=500.0)
    out, ir = sounder.impulse_response(cap, horizon_samples=24_000, pre_tap_samples=240)
    x = np.asarray(cap, dtype=np.float64)
    x = x - x.mean()
    start = 3_000 + len(inv) - 1 - ref.peak_idx  # full-convolution index of ref.ir[0]
    taps = ref.peak_idx + np.array([0, 311, 4000])
    others = np.random.default_rng(9).choice(len(ref.ir), 200, replace=False)
    for i in np.concatenate([taps, others]):
        n = start + i
        k = np.arange(max(0, n - len(x) + 1), min(len(inv), n + 1))
        direct = np.dot(inv[k], x[n - k])
        assert abs(ref.ir[i] - direct) < 1e-12 * np.max(np.abs(ref.ir)), i
        assert abs(ir[i] - direct) < 1e-12 * np.max(np.abs(ref.ir)), i


def test_noise_reference_matches_python(sounder):
    rng = np.random.default_rng(5)
    tone = _f32(rng.normal(size=8 * F.SR) * 3e-4 + 0.001)
    cap = _f32(_capture([(0, 1.0)], 1000, 30_000, 1e-4, seed=6))
    _, inv = F.make_ess(amp=0.5)
    ref = ds.NoiseReference.from_pcm(tone, inv, F.SR)
    out, _ = sounder.impulse_response(cap, tone)
    assert out.noise_validity == M.VALID
    assert out.noise_samples_used == ref.samples_used
    assert out.noise_power == pytest.approx(ref.power, rel=1e-9, abs=0.0)  # power is ~7e-12


def test_short_room_tone_is_refused_where_python_raises(sounder):
    _, inv = F.make_ess(amp=0.5)
    tone = _f32(np.random.default_rng(7).normal(size=len(inv)) * 1e-3)
    with pytest.raises(ds.NoiseReferenceError):
        ds.NoiseReference.from_pcm(tone, inv, F.SR)
    out, _ = sounder.impulse_response(_f32(_capture([(0, 1.0)], 0, 30_000, 0.0, 0)), tone)
    assert out.noise_validity == M.INVALID_TOO_SHORT


def test_constant_input_is_no_variation_in_c_and_the_binding(sounder):
    # The replay's expected states use M.INVALID_NO_VARIATION; it must exist and match C.
    out, _ = sounder.impulse_response(_f32(np.full(300_000, 0.25)), _f32(np.full(300_000, 0.25)))
    assert out.validity == M.INVALID_NO_VARIATION and out.noise_validity == M.INVALID_NO_VARIATION


def test_replay_locates_the_peak_after_removing_the_mean(sounder):
    # Review round 4: 384,000 samples at 2/32768 with sample 300,000 raised by 1/32768. Without the
    # mean removed the replay's peak fell past the end; C (which removes it) measures the capture.
    import retained_measure as R
    _, inv = F.make_ess(amp=0.5)
    x = np.full(384_000, 2 / 32768)
    x[300_000] += 1 / 32768
    x = _f32(x).astype(np.float64)
    out, _ = sounder.impulse_response(_f32(x))
    assert R._expected_sweep_validity(x, len(inv), inv) == out.validity == M.VALID


def _welch_band_powers(x, bands, nfft=8192):
    f, psd = F._welch(x, nfft=nfft)
    w = np.hanning(nfft)
    m = np.full(len(f), 2.0)
    m[0] = m[-1] = 1.0
    return [float((m[(f >= lo) & (f <= hi)] * psd[(f >= lo) & (f <= hi)]).sum() / (nfft * (w ** 2).sum()))
            for lo, hi in bands]


BANDS = [(300, 23000), (300, 1000), (1000, 2000), (2000, 4000), (4000, 8000), (8000, 12000),
         (12000, 16000), (16000, 20000), (20000, 23000)]


def test_band_powers_match_freqresp_welch(lib):
    rng = np.random.default_rng(8)
    t = np.arange(5 * F.SR) / F.SR
    x = _f32(rng.normal(size=len(t)) * 0.003 + 0.05 * np.sin(2 * np.pi * 1500 * t)
             + 0.01 * np.sin(2 * np.pi * 17000 * t) + 0.004)
    out = M.passive([x], BANDS)
    assert out.channels[0].validity == M.VALID
    ref = _welch_band_powers(x, BANDS)
    for i, want in enumerate(ref):
        assert out.channels[0].band_power[i] == pytest.approx(want, rel=1e-9)
    assert out.channels[0].rms == pytest.approx(float(np.sqrt(np.mean(x ** 2))), rel=1e-12)
    assert out.channels[0].mean == pytest.approx(float(np.mean(x)), rel=1e-12)


def test_channel_comparison_matches_numpy(lib):
    rng = np.random.default_rng(9)
    common = rng.normal(size=3 * F.SR)
    a = _f32(0.01 * (0.6 * common + 0.8 * rng.normal(size=len(common))))
    b = _f32(0.01 * (0.6 * common + 0.8 * rng.normal(size=len(common))) + 0.002)
    out = M.passive([a, b], [(300, 23000)])
    p = out.pair
    da, db = a - a.mean(), b - b.mean()
    assert p.zero_lag_correlation == pytest.approx(np.dot(da, db) / np.sqrt(np.dot(da, da) * np.dot(db, db)),
                                                   abs=1e-12)
    assert list(p.covariance) == pytest.approx([np.mean(da * da), np.mean(da * db), np.mean(db * db)], rel=1e-9)
    assert p.duplication == M.CHANNELS_DISTINCT


def test_a_multichannel_array_is_refused_not_read_interleaved(sounder):
    x, _ = F.make_ess(amp=0.5)
    with pytest.raises(ValueError):
        sounder.impulse_response(np.column_stack((x, np.zeros_like(x))))
