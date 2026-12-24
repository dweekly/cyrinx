"""The tester's own checks: the channel does what it says, and the instrument changes nothing."""
import numpy as np
import pytest

import core as core_module
from attribute import RULES, stage
from channel import LEAD, SR, SPEED, Channel, Path, arrivals, render
from core import SHIPPED, Core, build, core, cut
from step_change import capture, moments

QUIET = 200.0  # dB: no audible noise


def tone(hz, seconds=0.5):
    return np.sin(2 * np.pi * hz * np.arange(int(SR * seconds)) / SR)


def middle(x, start, n, margin=4000):
    return x[start + margin:start + n - margin]


def residual_db(got, want):
    gain = np.dot(got, want) / np.dot(want, want)
    return 10 * np.log10(np.sum((got - gain * want) ** 2) / np.sum((gain * want) ** 2))


@pytest.mark.parametrize("hz", [1000, 16000, 22900])
def test_a_fractional_delay_keeps_high_frequencies(hz):
    """Linear interpolation loses 6 dB at 16 kHz for a half-sample delay; this must not."""
    wave = tone(hz)
    x = render(wave, Channel((Path(0.0), Path(1000.5, 0.5)), QUIET))
    t = (np.arange(len(x)) - LEAD) / SR
    want = np.sin(2 * np.pi * hz * t) + 0.5 * np.sin(2 * np.pi * hz * (t - 1000.5 / SR))
    span = LEAD + 1001, len(wave) - 1001
    assert residual_db(middle(x, *span), middle(want, *span)) < -60


@pytest.mark.parametrize("hz", [1000, 16000, 22900])
def test_a_half_sample_delay_keeps_its_strength_and_phase(hz):
    """Judged on the delayed path alone, against a reference with no delay in the same capture:
    a tone's own gain and phase are free in the test above, so a wrong or missing echo could pass."""
    wave = np.concatenate([tone(hz), np.zeros(SR // 2)])
    x = render(wave, Channel((Path(0.0), Path(SR // 2 + 0.5, 0.5)), QUIET)).astype(float)
    t = np.arange(4000, SR // 2 - 4000)
    turn = np.exp(-2j * np.pi * hz * t / SR)
    direct, echo = (np.sum(x[LEAD + at + t] * turn) for at in (0, SR // 2))
    assert echo / direct == pytest.approx(0.5 * np.exp(-2j * np.pi * hz * 0.5 / SR), abs=1e-3)


def test_paths_that_cancel_are_refused():
    with pytest.raises(ValueError, match="cancel"):
        render(tone(1000), Channel((Path(0.0), Path(0.0, -1.0)), 20.0))


def test_arrivals_follow_movement_and_the_clock():
    channel = Channel((Path(0.0), Path(4000.0, speed=0.3)), 30.0, 80.0)
    late = SR * 4
    drift = late * 80e-6
    assert arrivals(channel) == [LEAD, LEAD + 4000]
    assert arrivals(channel, late) == pytest.approx([LEAD + drift, LEAD + 4000 + drift + 0.3 * 4 / SPEED * SR], abs=1)


@pytest.mark.parametrize("speed", [0.01, 1.0])
def test_doppler_follows_from_the_changing_delay(speed):
    wave = tone(16000)
    x = render(wave, Channel((Path(0.0, speed=speed),), QUIET))
    t = (np.arange(len(x)) - LEAD) / SR
    want = np.sin(2 * np.pi * 16000 * (t - speed * t / SPEED))
    assert residual_db(middle(x, LEAD, len(wave)), middle(want, LEAD, len(wave))) < -60


def test_the_clock_offset_is_the_one_asked_for():
    wave = tone(16000)
    x = render(wave, Channel((Path(0.0),), QUIET, ppm=80.0))
    want = np.sin(2 * np.pi * 16000 * (np.arange(len(x)) - LEAD) / SR / (1 + 80e-6))
    assert residual_db(middle(x, LEAD, len(wave)), middle(want, LEAD, len(wave))) < -60


def test_the_noise_level_is_the_one_asked_for():
    wave = np.random.default_rng(1).normal(size=SR)
    clean = render(wave, Channel((Path(0.0),), QUIET)).astype(float)
    noisy = render(wave, Channel((Path(0.0),), 10.0)).astype(float)
    assert residual_db(noisy[LEAD:LEAD + SR], clean[LEAD:LEAD + SR]) == pytest.approx(-10.0, abs=0.2)


def test_the_same_condition_renders_the_same_samples():
    wave = tone(3000)
    channel = Channel((Path(0.0), Path(300.0, -0.5, 0.02)), 20.0, 15.0, seed=4)
    assert np.array_equal(render(wave, channel), render(wave, channel))


@pytest.fixture(scope="module")
def unedited(tmp_path_factory):
    return Core(build(tmp_path_factory.mktemp("unedited"), instrument=False))


@pytest.mark.parametrize("profile", [2, 11, 12, 13, 14])
def test_the_instrumented_core_decodes_as_the_shipped_one(profile, unedited):
    """At the shipped fraction, unforced, on a clean, a hard and an echo-dominated capture."""
    wave, payload = core().encode(profile, 1)
    for paths, snr in (((Path(0.0),), 30.0), ((Path(0.0), Path(700.0, 0.7, 0.004)), 15.0),
                       ((Path(0.0, 0.4), Path(490.0)), 20.0)):
        x = render(wave, Channel(paths, snr, 20.0))
        for run in ("batch", "stream"):
            a, b = getattr(core(), run)(profile, x, payload), getattr(unedited, run)(profile, x, payload)
            assert (a.status, a.ok, a.crc, a.evm, a.frames, a.delivered, a.good) == (
                b.status, b.ok, b.crc, b.evm, b.frames, b.delivered, b.good)
            assert not b.decisions
            assert a.decisions


@pytest.mark.parametrize("profile, symbols", [(14, 10), (15, 10), (12, 13)])
def test_a_frame_cut_to_its_own_length_is_the_same_frame(profile, symbols):
    assert core().sizes(cut(profile, symbols)) == core().sizes(profile)
    assert np.array_equal(core().encode(cut(profile, symbols), 1)[0], core().encode(profile, 1)[0])


@pytest.mark.parametrize("symbols", [1, 3])
def test_a_shorter_frame_decodes_on_a_clean_channel(symbols):
    wave, payload = core().encode(cut(14, symbols), 1)
    got = core().batch(cut(14, symbols), render(wave, Channel((Path(50.0, 1.0),), snr_db=30.0)), payload)
    assert got.full and got.blocks == symbols
    assert len(core().encode(14, 1)[0]) - len(wave) == (10 - symbols) * 2 * 8192  # sound and guard


def test_a_changed_synchronizer_stops_the_build():
    text = (core_module.CORE / "cyrinx_bulk.c").read_text()
    with pytest.raises(RuntimeError, match="synchronizer changed"):
        core_module.instrumented("cyrinx_bulk.c", text.replace("EARLY_FRACTION 0.35", "EARLY_FRACTION 0.36"))


def test_the_shipped_fraction_is_the_one_studied():
    assert RULES["0.35"] == SHIPPED


def test_a_known_arrival_is_found_and_reported():
    """The earliest arrival, 10 ms ahead of a louder echo."""
    channel = Channel((Path(0.0, 0.7), Path(490.0)), 30.0)
    wave, payload = core().encode(12, 2)
    x = render(wave, channel)
    assert abs(core().batch(12, x, payload).lock() - arrivals(channel)[0]) <= 2
    late = core().batch(12, x, payload, fraction=core_module.STRONGEST)
    assert abs(late.lock() - arrivals(channel)[1]) <= 2


@pytest.mark.parametrize("profile, channel, want", [
    (12, Channel((Path(0.0),), 30.0), "none"),
    (12, Channel((Path(0.0), Path(480.0, 0.6, 0.01)), 30.0), "movement"),
    (2, Channel((Path(0.0), Path(2000.0, 0.8)), 30.0), "channel"),
])
def test_a_failure_is_attributed_to_what_caused_it(profile, channel, want):
    assert stage(profile, channel, 1) == want


def test_an_empty_first_frame_does_not_hide_the_real_one():
    """A faint arrival over 512 samples ahead makes the streaming receiver deliver an empty frame,
    rescan, and deliver the real one. Scoring only the first would call that a lost frame."""
    wave, payload = core().encode(12, 1)
    got = core().stream(12, render(wave, Channel((Path(0.0, 0.15), Path(600.0)), 25.0, seed=1)), payload)
    assert got.delivered == (0, 42) and got.full


def test_a_small_echo_step_costs_nothing_before_the_training_and_the_frame_after_it():
    """The receiver holds one channel estimate. If this starts failing because the later step
    survives, the receiver has learned to track: move the cases in cases.json too."""
    wave, payload = core().encode(12, 1)
    before, after = (core().batch(12, capture(wave, moments(len(wave))[m], 8, 0.6), payload)
                     for m in ("before the training", "just after it"))
    assert before.full and after.ok == 0
