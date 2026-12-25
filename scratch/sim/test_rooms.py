"""Checks on the random rooms: physics that can be worked out another way, not modem results."""
import json
from dataclasses import replace

import numpy as np
import pytest

import channel
from channel import LEAD, SPEED, SR
from core import core
from rooms import (DEVICES, HELD_MEASURED, HELD_SPEED, NOISES, PHONE, SOUNDINGS, Response, Room, _images,
                   band_power, device_filter, direct_to_reverberant_db, noise, render, source_track, speaker_error, track)
from study import MOTIONS, room_for

ROOM = Room((5.0, 4.0, 2.6), 0.35, (1.2, 1.5, 0.8), (2.0, 1.9, 0.8), seed=3)
START = np.zeros(3)


def band_error_db(a, b):
    a = a * (a @ b) / (a @ a)
    return 10 * np.log10(band_power(a - b) / band_power(b))


class DirectOnly(Response):
    def __init__(self, room):
        self.room, self.length = room, 2000
        self.spots, self.gains = np.array([room.source]), np.ones(1)
        self.reach = np.linalg.norm(self.spots - np.array(room.mic), axis=1)
        self.late, self.ways, self.late_gains = np.array([0.01]), np.zeros((1, 3)), np.zeros(1)
        self.mirror, self.leaves = np.ones((1, 3)), np.zeros((1, 3))


@pytest.mark.parametrize("motion, speed, ppm", [("still", 0.0, 0.0), ("still", 0.0, 60.0), ("line", 0.1, 0.0),
                                               ("hand", 0.03, -60.0)])
def test_the_direct_sound_matches_the_two_path_channel(motion, speed, ppm):
    """Two unrelated renderers: crossfaded impulse responses here, direct interpolation there."""
    room = replace(ROOM, motion=motion, speed=speed, ppm=ppm, snr_db=300.0)
    wave = core().encode(12, 1)[0][:SR].astype(float)
    got = render(wave, room, DirectOnly(room)).astype(float)
    sent = np.arange(len(got)) / (1 + ppm * 1e-6) - LEAD
    t = sent / SR
    flight = np.linalg.norm(np.array(room.source) - np.array(room.mic) - track(room, t), axis=1) / SPEED * SR
    want = channel.sample_at(channel.oversampled(wave), sent - flight) / flight
    assert band_error_db(got, want) < -45


def test_the_direct_sound_follows_both_ends():
    room = replace(ROOM, motion="hand", speed=0.03, both=True, snr_db=300.0)
    wave = core().encode(12, 1)[0][:SR].astype(float)
    got = render(wave, room, DirectOnly(room)).astype(float)
    sent = np.arange(len(got)) - LEAD
    ends = np.array(room.source) + source_track(room, sent / SR) - np.array(room.mic) - track(room, sent / SR)
    flight = np.linalg.norm(ends, axis=1) / SPEED * SR
    want = channel.sample_at(channel.oversampled(wave), sent - flight) / flight
    assert band_error_db(got, want) < -45


def test_reflections_follow_the_speaker_as_if_it_had_been_there():
    shift = np.array([0.02, -0.03, 0.01])
    moved = replace(ROOM, source=tuple(np.array(ROOM.source) + shift))
    here, there = Response(ROOM), Response(moved)
    images = {tuple(np.round(s, 6)) for s in here.spots + here.mirror * shift}
    shared = images & {tuple(np.round(s, 6)) for s in there.spots}
    assert len(shared) > 0.9 * len(images)  # those near the edge of the early part may differ


def test_the_two_ends_move_apart_from_each_other_and_only_if_asked():
    t = np.linspace(0, 2, 400)
    held = replace(ROOM, motion="held", speed=HELD_SPEED)
    assert not source_track(held, t).any()
    source, mic = source_track(replace(held, both=True), t), track(replace(held, both=True), t)
    np.testing.assert_array_equal(mic, track(held, t))
    assert source.any() and not np.allclose(source, mic)


def test_first_reflection_is_where_the_mirror_puts_it():
    spots, gains, _, _ = _images(ROOM)
    order = np.argsort(np.linalg.norm(spots - np.array(ROOM.mic), axis=1))
    assert spots[order[0]] == pytest.approx(ROOM.source)
    assert gains[order[0]] == pytest.approx(1 / np.linalg.norm(np.array(ROOM.source) - np.array(ROOM.mic)))
    assert any(np.allclose(s, (1.2, 1.5, -0.8)) for s in spots)  # the floor


@pytest.mark.parametrize("rt60", [0.2, 0.35, 0.7])
def test_sound_decays_at_the_rate_asked_for(rt60):
    h = Response(replace(ROOM, rt60=rt60)).at(START)
    left = np.cumsum(h[::-1] ** 2)[::-1]
    level = 10 * np.log10(left / left[0] + 1e-30)
    fifteen = (np.argmax(level < -25) - np.argmax(level < -10)) / SR
    assert 4 * fifteen == pytest.approx(rt60, rel=0.2)


def test_reflections_grow_against_the_direct_sound_with_distance():
    near, far = (np.mean([direct_to_reverberant_db(replace(ROOM, mic=(1.2 + d, 1.5, 0.8), seed=s)) for s in range(5)])
                 for d in (0.3, 3.0))
    assert near - far == pytest.approx(20, abs=4)  # inverse square: ten times the distance


def test_directivity_and_an_obstacle_change_only_their_own_part():
    base = direct_to_reverberant_db(ROOM)
    assert direct_to_reverberant_db(replace(ROOM, directivity_db=6.0)) == pytest.approx(base + 6)
    assert direct_to_reverberant_db(replace(ROOM, blocked_db=10.0)) == pytest.approx(base - 10)


def test_wandering_has_the_speed_asked_for_and_starts_in_place():
    t = np.arange(0, 60, 0.001)
    speeds = [np.sqrt(np.mean(np.sum(np.gradient(track(replace(ROOM, motion="hand", speed=0.05, seed=s), t), t,
                                                 axis=0) ** 2, axis=1))) for s in range(10)]
    assert np.mean(speeds) == pytest.approx(0.05, rel=0.1)
    assert np.all(track(replace(ROOM, motion="hand", speed=0.05), [-1.0, 0.0]) == 0)


@pytest.mark.parametrize("kind", NOISES)
def test_noise_has_the_power_asked_for_in_the_modems_band(kind):
    x = noise(kind, 4 * SR, np.random.default_rng(1))
    assert len(x) == 4 * SR and band_power(x) == pytest.approx(1.0)


def test_a_room_renders_the_same_twice_and_differs_by_seed():
    wave = core().encode(12, 1)[0][:SR // 2]
    moving = replace(ROOM, motion="hand", speed=0.03)
    assert np.array_equal(render(wave, moving), render(wave, moving))
    assert not np.array_equal(render(wave, moving), render(wave, replace(moving, seed=4)))


def test_every_movement_studied_stays_in_the_room():
    t = np.arange(0, 7, 0.01)
    for seed in range(100):
        for motion, speed in (*MOTIONS, ("held", HELD_SPEED)):
            room = replace(room_for(seed), motion=motion, speed=speed)
            where = np.array(room.mic) + track(room, t)
            assert np.all((where > 0) & (where < np.array(room.size))), (seed, motion, speed)


def test_an_arc_keeps_its_speed():
    t = np.arange(0, 5, 0.001)
    path = track(replace(ROOM, motion="arc", speed=0.3), t)
    assert np.linalg.norm(np.diff(path, axis=0), axis=1) / 0.001 == pytest.approx(0.3, rel=1e-3)


@pytest.mark.parametrize("name", DEVICES)
def test_the_device_filter_has_the_measured_strength(name):
    sounding = json.loads((SOUNDINGS / DEVICES[name]).read_text())
    f, power = np.array(sounding["freqs_hz"]), 10 ** (np.array(sounding["H_mag_db"]) / 10)
    h = device_filter(name)
    got = np.abs(np.fft.rfft(h, 16384)) ** 2
    bins = np.fft.rfftfreq(16384, 1 / SR)
    for middle in range(2000, 15000, 1000):  # above this the phone's speaker is too weak to have been measured well
        want = power[(f >= middle - 500) & (f < middle + 500)].mean()
        assert 10 * np.log10(got[np.argmin(abs(bins - middle))] / want) == pytest.approx(0, abs=0.5), middle
    assert np.sum(h[:48] ** 2) > 0.9 * np.sum(h ** 2)  # no lead-in: the timing belongs to the room


def test_devices_change_the_signal_and_not_the_noise():
    wave = core().encode(12, 1)[0][:SR]
    room = replace(ROOM, snr_db=20.0)
    flat, coloured = (render(wave, replace(room, devices=d)).astype(float) for d in ("flat", "pixel2mac"))
    # Before the direct sound there is only noise, at the same strength below each one's signal.
    ratios = [band_power(x[:LEAD]) / band_power(x[LEAD + 400:LEAD + SR]) for x in (flat, coloured)]
    assert 10 * np.log10(ratios[0] / ratios[1]) == pytest.approx(0, abs=0.5)
    share = [np.sum(np.abs(np.fft.rfft(x))[int(16000 * len(x) / SR):] ** 2) / np.sum(np.abs(np.fft.rfft(x)) ** 2)
             for x in (flat, coloured)]
    assert share[1] < 0.2 * share[0]


def test_speaker_error_follows_the_signal_and_leaves_everything_else_alone():
    wave = np.concatenate([np.zeros(SR // 10), core().encode(14, 1)[0][:SR].astype(float)])
    error = speaker_error(wave, 20.0, np.random.default_rng(1))
    assert 10 * np.log10(np.sum(wave ** 2) / np.sum(error ** 2)) == pytest.approx(20, abs=0.01)
    alike = [np.corrcoef(wave, speaker_error(wave, 20.0, np.random.default_rng(i)))[0, 1] for i in range(100)]
    assert abs(np.mean(alike)) < 0.01  # unrelated: one draw is up to 0.09 either way, and they average out
    assert np.sum(error[:SR // 10 - SR // 100] ** 2) < 1e-9 * np.sum(error ** 2)  # nothing before the sound
    above = [np.sum(np.abs(np.fft.rfft(x))[int(18000 * len(x) / SR):] ** 2) for x in (wave, error)]
    assert 10 * np.log10(above[0] / above[1]) < 25  # profile 14 stops at 17 kHz, and so does its error
    short = wave[:SR // 2]
    plain, spoiled = (render(short, replace(ROOM, snr_db=60.0, speaker_error_db=e)).astype(float) for e in (None, 20.0))
    assert band_error_db(plain, spoiled) == pytest.approx(-20, abs=1.5)


@pytest.mark.parametrize("motion, speed", [("still", 0.0), ("hand", 0.03)])
def test_a_second_microphone_leaves_the_first_alone(motion, speed):
    wave = core().encode(12, 1)[0][:SR // 2]
    room = replace(ROOM, motion=motion, speed=speed, ppm=20.0)
    one, two = render(wave, room).astype(float), render(wave, replace(room, mics=2)).astype(float)
    assert two.shape == (len(one), 2)
    assert np.corrcoef(one, two[:, 0])[0, 1] > 1 - 1e-9
    assert abs(np.corrcoef(two[:LEAD].T)[0, 1]) < 0.05  # separate noise
    loud = band_power(two[LEAD:, 1]) / band_power(two[LEAD:, 0])
    assert 0.2 < loud < 5  # and the same frame, about as loud
    assert band_power(two[LEAD:, 1]) > 20 * band_power(two[:LEAD, 1])


def test_the_second_microphone_is_a_phone_length_away():
    room = replace(ROOM, mics=2, snr_db=300.0)
    click = np.zeros(4800)
    click[0] = 1.0
    heard = np.abs(render(click, room, DirectOnly(room)))
    apart = abs(int(np.argmax(heard[:, 0])) - int(np.argmax(heard[:, 1]))) / SR * SPEED
    assert 0 < apart <= PHONE + SPEED / SR


def test_a_held_phone_moves_as_far_as_measured():
    t = np.arange(121) / 60
    paths = [track(replace(ROOM, seed=s, motion="held", speed=HELD_SPEED), t)[:, :2] * 1000 for s in range(4000)]
    for seconds, (median, over_five, over_three) in HELD_MEASURED.items():
        n = int(seconds * 60)
        furthest = np.array([np.linalg.norm(p[:n, None] - p[None, :n], axis=2).max() for p in paths])
        assert np.median(furthest) == pytest.approx(median, rel=0.1), seconds
        assert np.mean(furthest > 5) == pytest.approx(over_five, abs=0.05), seconds
        assert np.mean(furthest > 3) == pytest.approx(over_three, abs=0.05), seconds
