"""The C ranging and clock measurements against rangefind.py and the research clock estimate.

Recordings are generated as test_rangefind.py generates them (two devices on unrelated clocks, a
known distance, optionally a clock offset or a reflection stronger than the direct sound), and
read by both rangefind.estimate and the C chain: cyrinx_measure_chirp_arrivals for each of the
four arrival lists, then cyrinx_measure_beepbeep.
"""

import numpy as np
import pytest

import rangefind as R
from test_rangefind import AT_THE_EDGE, BESIDE_A_BLANK, BLANKED, ON_A_SLOPE, _recordings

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


def py_lists(mac, phone):
    """rangefind.estimate's four arrival lists."""
    a_own = R.arrivals(mac, True, R.MAC_CHIRPS)
    b_own = R.arrivals(phone, False, R.PHONE_CHIRPS)
    return (a_own, R.arrivals(mac, False, R.PHONE_CHIRPS, mask_around=a_own), b_own,
            R.arrivals(phone, True, R.MAC_CHIRPS, mask_around=b_own))


def assert_same_lists(c_lists, python_lists, tol=1e-6):
    for name, c, p in zip(("a_own", "a_other", "b_own", "b_other"), c_lists, python_lists):
        assert len(c) == len(p), name
        assert np.max(np.abs(c - p), initial=0.0) < tol, name


def test_the_rendered_chirps_are_rangefind_chirps(lib):
    for rising in (True, False):
        rendered = M.chirp_v1(rising)
        want = R.chirp(rising).astype(np.float32)
        assert np.max(np.abs(rendered - want)) <= 1e-7
        assert np.max(np.abs(rendered)) > 0.99  # unit amplitude
        arrivals, _ = M.chirp_arrivals(np.concatenate([np.zeros(5000), rendered, np.zeros(5000)]), rising, 1,
                                       A_PERIOD)
        assert arrivals[0] == pytest.approx(5000, abs=0.5)


@pytest.mark.parametrize("distance", [0.10, 0.30, 0.76, 2.0])
@pytest.mark.parametrize("variant", ["plain", "phone clock 28 ppm fast", "stronger reflection"])
def test_the_c_chain_matches_rangefind(lib, distance, variant):
    mac, phone = _recordings(distance, mac_start_s=1.0, phone_start_s=3.13,
                             echo=variant == "stronger reflection")
    if variant == "phone clock 28 ppm fast":
        # The whole phone recording, both chirp shapes, sampled by a clock 28 ppm away.
        t = np.arange(len(phone)) * (1 + 28e-6)
        phone = np.interp(t, np.arange(len(phone)), phone, right=0.0)
    # The C core reads float32 PCM, as a device records it; give Python the same samples.
    mac, phone = (np.asarray(x, np.float32).astype(np.float64) for x in (mac, phone))
    want, detail = R.estimate(mac, phone, 20.0)
    got, lists = c_range(mac, phone)
    assert_same_lists(lists, py_lists(mac, phone))
    assert got.validity == M.VALID
    assert got.pairs == detail["pairs"]
    assert got.distance_m == pytest.approx(want, abs=1e-12)
    assert got.spread_m == pytest.approx(detail["spread_m"], abs=1e-4)
    assert got.distance_m == pytest.approx(distance, abs=0.02 if variant == "stronger reflection" else 0.01)


def test_blanked_stretches_and_edges_match_rangefind(lib):
    rx, mask = BLANKED
    beside, beside_mask = BESIDE_A_BLANK
    slope, slope_mask = ON_A_SLOPE
    for recording, count, around in ((rx, 1, mask), (rx, 1, []), (beside, 1, beside_mask), (beside, 1, []),
                                     (slope, 2, slope_mask), (AT_THE_EDGE, 4, [])):
        recording = np.asarray(recording, np.float32).astype(np.float64)
        got, _ = M.chirp_arrivals(recording, True, count, A_PERIOD, mask=np.array(around))
        want = R.arrivals(recording, True, count, mask_around=around)
        assert len(got) == len(want) > 0
        assert np.max(np.abs(got - want)) < 1e-6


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
