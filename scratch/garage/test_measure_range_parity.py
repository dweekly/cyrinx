"""The C ranging and clock measurements against rangefind.py and the research clock estimate.

Recordings are generated as test_rangefind.py generates them (two devices on unrelated clocks, a
known distance, optionally a clock offset or a reflection stronger than the direct sound), and
read by both rangefind.estimate and the C chain: cyrinx_measure_chirp_arrivals for each of the
four arrival lists, then cyrinx_measure_beepbeep.
"""

import numpy as np
import pytest

import rangefind as R
from test_rangefind import _recordings

M = pytest.importorskip("measure_c")


@pytest.fixture(scope="module")
def lib():
    try:
        return M.load()
    except FileNotFoundError as exc:
        pytest.skip(f"C measurement library not built: {exc}")


A_PERIOD = int(round(R.MAC_PERIOD_S * R.SR))
B_PERIOD = int(round(R.PERIOD_S * R.SR))


def c_range(mac, phone, temp_c=20.0):
    """rangefind.estimate's chain, in C: device A is the Mac (rising chirps), B the phone."""
    a_own, _ = M.chirp_arrivals(mac, True, R.MAC_CHIRPS, A_PERIOD)
    a_other, _ = M.chirp_arrivals(mac, False, R.PHONE_CHIRPS, B_PERIOD, mask=a_own)
    b_own, _ = M.chirp_arrivals(phone, False, R.PHONE_CHIRPS, B_PERIOD)
    b_other, _ = M.chirp_arrivals(phone, True, R.MAC_CHIRPS, A_PERIOD, mask=b_own)
    if len(a_own) < 2 or len(b_own) < 2 or len(a_other) == 0 or len(b_other) == 0:
        return None, (a_own, a_other, b_own, b_other)
    out = M.beepbeep(a_own, a_other, b_own, b_other, A_PERIOD, int(round(R.MIN_SEPARATION_S * R.SR)),
                     int(round(0.001 * R.SR)), R.MAX_RANGE_M, temp_c, R.D_MAC_SELF_M, R.D_PHONE_SELF_M)
    return out, (a_own, a_other, b_own, b_other)


def test_chirps_are_bit_identical_in_shape(lib):
    for rising in (True, False):
        arrivals, _ = M.chirp_arrivals(np.concatenate([np.zeros(5000), R.chirp(rising), np.zeros(5000)]),
                                       rising, 1, A_PERIOD)
        assert arrivals[0] == pytest.approx(5000, abs=0.5)


@pytest.mark.parametrize("distance", [0.10, 0.30, 0.76, 2.0])
@pytest.mark.parametrize("variant", ["plain", "28 ppm", "stronger reflection"])
def test_the_c_chain_matches_rangefind(lib, distance, variant):
    mac, phone = _recordings(distance, mac_start_s=1.0, phone_start_s=3.13,
                             ppm=28.0 if variant == "28 ppm" else 0.0, echo=variant == "stronger reflection")
    # The C core reads float32 PCM, as a device records it; give Python the same samples.
    mac, phone = (np.asarray(x, np.float32).astype(np.float64) for x in (mac, phone))
    want, detail = R.estimate(mac, phone, 20.0)
    got, lists = c_range(mac, phone)
    py_lists = (R.arrivals(mac, True, R.MAC_CHIRPS),)
    assert np.array_equal(lists[0], py_lists[0])
    assert got.validity == M.VALID
    assert got.pairs == detail["pairs"]
    assert got.distance_m == pytest.approx(want, abs=1e-12)
    assert got.spread_m == pytest.approx(detail["spread_m"], abs=1e-4)
    assert got.distance_m == pytest.approx(distance, abs=0.02 if variant == "stronger reflection" else 0.01)


def test_silence_gives_no_range(lib):
    quiet = np.random.default_rng(1).normal(size=10 * R.SR) * 1e-4
    got, lists = c_range(quiet, quiet)
    want, _ = R.estimate(quiet, quiet, 20.0)
    assert want is None
    assert got is None or got.validity == M.NOT_APPLICABLE


def test_the_arithmetic_is_beepbeep(lib):
    # A plays at 1000 on A's clock and is heard by B at 5000; B plays at 9000 on B's clock and is
    # heard by A at 13000.5. gap_on_a - gap_on_b = 12000.5 - 4000 = 8000.5 samples.
    out = M.two_way_range(1000.0, 13000.5, 5000.0, 9000.0, 20.0, 0.05, 0.02, max_clock_ppm=100.0)
    c = R.speed_of_sound(20.0)
    assert out.distance_m == pytest.approx(c / 2 * (12000.5 - 4000.0) / R.SR + 0.035, abs=1e-12)
    assert out.speed_of_sound_m_s == pytest.approx(c, abs=1e-12)
    assert out.clock_error_bound_m == pytest.approx(c / 2 * 100e-6 * 12000.5 / R.SR, abs=1e-15)
