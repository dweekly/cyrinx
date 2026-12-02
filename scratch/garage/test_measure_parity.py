"""The C measurements against the Python references they were ported from, on generated inputs.

Each test builds a recording, runs the Python reference (or numpy directly) and the C core on
the same float32 samples, and requires agreement within a stated tolerance. The tolerances are
for floating-point evaluation order, not for any approximation in the port.
"""

import numpy as np
import pytest

import freqresp as F

M = pytest.importorskip("measure_c")


@pytest.fixture(scope="module")
def lib():
    try:
        return M.load()
    except FileNotFoundError as exc:
        pytest.skip(f"C measurement library not built: {exc}")


def _f32(x):
    return np.asarray(x, dtype=np.float32).astype(np.float64)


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
