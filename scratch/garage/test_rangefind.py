"""Two-way ranging on generated recordings with a known distance."""

import numpy as np
import pytest

import rangefind as R


def _recordings(distance_m, mac_start_s, phone_start_s, ppm=0.0, echo=False, seed=0, direct=1.0):
    """What each device would record: own chirps at its self-distance, the other's
    after the flight time, on clocks that start at different moments."""
    c = R.speed_of_sound(20.0)
    rng = np.random.default_rng(seed)
    mac_wave = R.train(True, R.MAC_CHIRPS, 0.5, 0.25)
    phone_wave = R.train(False, R.PHONE_CHIRPS, R.PHONE_LEAD_S, 0.25)
    total = int(20 * R.SR)

    def place(wave, start_s, delay_m, gain, scale=1.0, direct=1.0):
        out = np.zeros(total)
        t0 = (start_s + delay_m / c) * R.SR
        idx = np.arange(len(wave)) * scale + t0
        whole = np.floor(idx).astype(int)
        frac = idx - whole
        np.add.at(out, whole, wave * (1 - frac) * gain)
        np.add.at(out, whole + 1, wave * frac * gain)
        if echo:  # a reflection 1.5 ms later and stronger than the direct sound
            shift = int(0.0015 * R.SR)
            out[shift:] += 1.3 * out[:-shift].copy()
        if direct < 1.0:  # a reflection 10 ms later, and direct sound this much weaker than it
            shift = int(0.010 * R.SR)
            out[shift:] = direct * out[shift:] + out[:-shift].copy()
            out[:shift] *= direct
        return out

    scale = 1.0 + ppm * 1e-6
    mac = place(mac_wave, mac_start_s, R.D_MAC_SELF_M, 1.0) + place(phone_wave, phone_start_s, distance_m, 0.03, scale, direct)
    phone = (place(phone_wave, phone_start_s, R.D_PHONE_SELF_M, 1.0, scale)
             + place(mac_wave, mac_start_s, distance_m, 0.03, direct=direct))
    noise = lambda: rng.normal(size=total) * 1e-4  # noqa: E731
    # each device's recording starts at its own unknown moment
    return (mac + noise())[int(0.37 * R.SR):], (phone + noise())[int(1.91 * R.SR):]


@pytest.mark.parametrize("distance", [0.10, 0.30, 0.76, 2.0])
def test_recovers_a_known_distance(distance):
    mac, phone = _recordings(distance, mac_start_s=1.0, phone_start_s=3.13)
    estimate, detail = R.estimate(mac, phone, 20.0)
    assert detail["pairs"] >= 4
    assert estimate == pytest.approx(distance, abs=0.01)
    assert detail["spread_m"] < 0.01


def test_a_28_ppm_clock_offset_moves_the_answer_by_under_a_centimetre():
    mac, phone = _recordings(0.76, mac_start_s=1.0, phone_start_s=3.13, ppm=28.0)
    estimate, _ = R.estimate(mac, phone, 20.0)
    assert estimate == pytest.approx(0.76, abs=0.01)


def test_a_stronger_later_reflection_does_not_pull_the_arrival_late():
    mac, phone = _recordings(0.76, mac_start_s=1.0, phone_start_s=3.13, echo=True)
    estimate, _ = R.estimate(mac, phone, 20.0)
    assert estimate == pytest.approx(0.76, abs=0.02)


@pytest.mark.parametrize("direct, doubted", [(0.6, False), (0.33, True)])
def test_a_distance_that_rests_on_an_echo_is_doubted(direct, doubted):
    """Only what the devices hear of each other has the weak direct sound here, as on the bench in #240."""
    mac, phone = _recordings(0.60, 1.0, 3.13, direct=direct)
    estimate, detail = R.estimate(mac, phone, 20.0)
    assert detail["spread_m"] < 0.01  # the trap: it looks precise either way
    if doubted:
        assert estimate > 1.5
        assert detail["weak_first_arrival_m"] == pytest.approx(0.60, abs=0.02)
        assert R.shown(estimate, detail).startswith("UNCERTAIN")
    else:
        assert estimate == pytest.approx(0.60, abs=0.02)
        assert "weak_first_arrival_m" not in detail


def test_clean_recordings_are_not_doubted():
    for distance in (0.10, 0.76, 2.0):
        for echo in (False, True):
            _, detail = R.estimate(*_recordings(distance, 1.0, 3.13, echo=echo), 20.0)
            assert "weak_first_arrival_m" not in detail


def test_silence_gives_no_estimate():
    quiet = np.random.default_rng(1).normal(size=10 * R.SR) * 1e-4
    estimate, detail = R.estimate(quiet, quiet, 20.0)
    assert estimate is None


def chirps_at(places, total=96_000, seed=2):
    """Rising chirps of the given amplitudes at the given samples, in faint noise."""
    rx = np.random.default_rng(seed).normal(size=total) * 1e-4
    wave = R.chirp(True)
    for start, amp in places:
        rx[start:start + len(wave)] += amp * wave
    return rx


BLANKED = (chirps_at([(50_000, 0.15), (51_000, 0.2)]), [48_000.0])
"""A chirp and a stronger copy, and an arrival of the other shape whose blank ends between them."""

BESIDE_A_BLANK = (chirps_at([(49_999, 0.08), (50_000, 0.12)]), [47_360.0])
"""An arrival at 49,999.6 whose highest sample is the first after a blank."""

ON_A_SLOPE = (chirps_at([(42_896, 0.3), (49_998, 0.08)]), [47_359.0])
"""An arrival inside a blank, and one 7,104 samples earlier whose guard clears the sample after the blank."""

AT_THE_EDGE = chirps_at([(0, 0.25), (17_760, 0.15), (35_520, 0.15), (53_280, 0.15)])


def test_no_arrival_falls_inside_a_blanked_stretch():
    rx, mask = BLANKED
    assert R.arrivals(rx, True, 1) == pytest.approx([50_000], abs=0.5)
    assert R.arrivals(rx, True, 1, mask_around=mask) == pytest.approx([51_000], abs=0.5)


def test_an_arrival_beside_a_blank_is_not_placed_inside_it():
    rx, mask = BESIDE_A_BLANK
    assert R.arrivals(rx, True, 1)[0] < 49_999.9
    assert R.arrivals(rx, True, 1, mask_around=mask) == [50_000]


def test_a_sample_on_a_slope_is_not_placed_by_its_neighbors():
    rx, mask = ON_A_SLOPE
    assert R.arrivals(rx, True, 2, mask_around=mask) == pytest.approx([42_896, 50_000], abs=0.01)


def test_a_chirp_at_the_edge_does_not_hide_the_others():
    assert R.arrivals(AT_THE_EDGE, True, 4) == pytest.approx([17_760, 35_520, 53_280], abs=0.5)
