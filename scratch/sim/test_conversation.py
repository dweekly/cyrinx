from dataclasses import replace

import numpy as np
import pytest

import conversation
import rooms
from channel import SR
from core import core
from study import room_for

CHUNK = conversation.CHUNK


@pytest.fixture(scope="module")
def noisy():
    return np.random.default_rng(3).normal(size=6 * CHUNK)


def pieces(path, played, count):
    return np.concatenate([path.heard(played, k * CHUNK, CHUNK) for k in range(count)])


def test_sound_worked_out_in_chunks_is_the_same_as_in_one_go(noisy):
    path = conversation.Path(room_for(4))
    np.testing.assert_allclose(pieces(path, noisy, 4), path.heard(noisy, 0, 4 * CHUNK), atol=1e-12)


@pytest.mark.parametrize("motion, speed", [("still", 0.0), ("held", rooms.HELD_SPEED), ("hand", 0.1)])
def test_a_chunk_agrees_with_the_whole_wave_renderer(noisy, motion, speed):
    room = replace(room_for(4), motion=motion, speed=speed, ppm=0.0)
    path = conversation.Path(room)
    longest = path.length
    padded = np.concatenate([np.zeros(longest + rooms.LEAD), noisy, np.zeros(longest + rooms.TAPS)])
    whole = rooms._dry(room, path.response, padded, np.zeros(3), longest + rooms.TAPS // 2 - 1,
                       rooms.LEAD + 4 * CHUNK)[rooms.LEAD:]
    got = pieces(path, noisy, 4)
    # Moving, the two place their knots differently, so they agree only as well as either agrees with the truth
    assert np.std(got - whole) < (1e-9 if motion == "still" else 0.03) * np.std(whole)


def test_the_first_phones_second_microphone_is_beside_its_first():
    room, place = room_for(4), np.array([0.0, 0.1, 0.05])
    there = conversation.Path(room, place, back=True).response.arrivals(np.zeros(3), place)[0].min()
    metres = np.linalg.norm(np.array(room.source) + place - np.array(room.mic))
    assert there == pytest.approx(metres / rooms.SPEED * SR)
    both, one = (conversation.Path(room, place, back).still for back in (True, False))
    assert not np.allclose(both, one)


def test_no_message_arrives_before_it_could_be_decoded():
    room = replace(room_for(4), noise="white", snr_db=30.0, blocked_db=0.0)
    quick, slow = (conversation.converse(core(), room, 4, texts=0, sizes=(600,), decode=d)[0]["messages"][-1]
                   for d in (0.0, 1.0))
    assert slow["arrived"] - quick["arrived"] == pytest.approx(1.0, abs=0.06)


def test_a_microphone_hears_nothing_before_it_could():
    room = room_for(4)
    air = conversation.Air(room, np.random.default_rng(1).normal(size=SR), 5)
    air.noise = [np.zeros_like(n) for n in air.noise]
    air.position = CHUNK
    before = air.next()
    air.played[:, CHUNK:] = 1.0  # sound handed over from now on
    assert all(np.array_equal(a, b) for a, b in zip(before, air.next(), strict=True))


def test_the_second_phones_clock_runs_fast_by_ppm():
    room = replace(room_for(4), ppm=500.0, rt60=0.15)
    air = conversation.Air(room, np.random.default_rng(1).normal(size=SR), 5)
    air.noise, air.own = [np.zeros_like(n) for n in air.noise], [[Silent()], [Silent()]]
    air.played[:] = np.sin(2 * np.pi * 5000 / SR * np.arange(air.played.shape[1]))
    air.position = 2 * SR // CHUNK * CHUNK
    heard = np.concatenate([np.stack([x[:, 0] for x in _advance(air)]) for _ in range(5)], axis=1)
    for tone, expected in zip(heard, (5000 * (1 + 500e-6), 5000 * (1 - 500e-6)), strict=True):
        turns = np.unwrap(np.angle(np.fft.ifft(np.fft.fft(tone) * (np.arange(len(tone)) < len(tone) // 2))))
        hz = np.polyfit(np.arange(len(tone))[1000:-1000] / SR, turns[1000:-1000], 1)[0] / (2 * np.pi)
        assert hz == pytest.approx(expected, abs=0.1)


class Silent:
    def heard(self, played, start, count):
        return np.zeros(count)


def _advance(air):
    heard = air.next()
    air.position += CHUNK
    return heard


def test_a_conversation_in_a_quiet_room_is_confirmed_and_repeats_exactly():
    room = replace(room_for(4), noise="white", snr_db=30.0, blocked_db=0.0)
    (result, log), (again, log_again) = (conversation.converse(core(), room, 4, texts=2, sizes=()) for _ in range(2))
    assert [m["kind"] for m in result["messages"]] == ["cold", "cold", "text", "text"]
    assert all(m["tries"] == 1 and m["pressed"] < m["arrived"] < m["confirmed"] for m in result["messages"])
    assert result["wrong"] == result["extra"] == 0
    assert (result, log) == (again, log_again)


def test_a_phone_is_busy_after_each_data_frame_and_not_after_a_control_sound():
    step, second = conversation.STEP / SR, SR // conversation.STEP
    # a text, a pause, then two data frames 0.1 s apart
    sound = [1] * second + [0] * second + [1] * (2 * second) + [0] * 5 + [1] * (2 * second) + [0] * (6 * second)
    decoding, delay = conversation.Decoding(3.0), conversation.PLAYBACK / SR
    busy = [decoding.busy(k * step, np.full(conversation.STEP, x)) for k, x in enumerate(sound)]
    first = 4.0 + delay  # the first frame's end; the second is decoded after it, without a pause
    starts, ends = busy.index(True) * step, (len(busy) - busy[::-1].index(True)) * step
    assert first - 6 * step <= starts <= first - 2 * step  # before the link could read it
    assert ends == pytest.approx(first + 6.0, abs=2 * step)
    assert sum(busy) * step == pytest.approx(ends - starts)


def test_a_message_never_confirmed_counts_as_the_slowest():
    cold = [dict(kind="cold", size=40, sender=end, pressed=4.0, confirmed=9.0 + end) for end in (0, 1)]
    text = dict(kind="text", size=40, sender=0, pressed=15.0, confirmed=18.0)
    lost = dict(text, sender=1, pressed=None, confirmed=None)
    rows = [dict(seed=7, hold="still", opener=0, started=[0.0, 2.0], messages=[*cold, text, lost])]
    assert conversation.cold_waits(rows) == [8.0]
    assert conversation.waits(rows, 40, side="opener") == [3.0]
    assert conversation.waits(rows, 40, side="other") == [np.inf]
    assert "| still | 40 bytes | other | never | never | never | 0 of 1 |" in conversation.table(rows)
    assert "| 7: 40 |" in conversation.table(rows)


def test_rows_of_other_settings_are_not_continued(tmp_path, monkeypatch):
    rows = tmp_path / "rows.jsonl"
    command = ["conversation.py", "run", str(rows), "--rooms", "0", "0"]
    rows.write_text('{"seed": 0, "hold": "still", "made_by": {"decode": 1.0}}\n')
    monkeypatch.setattr("sys.argv", command)
    with pytest.raises(SystemExit, match="other code or settings"):
        conversation.main()


def test_sudden_sounds_come_as_often_and_as_loud_as_asked():
    quiet = replace(room_for(4), snr_db=80.0)
    reference = np.random.default_rng(1).normal(size=SR)
    air = conversation.Air(quiet, reference, 400, knocks=5.0)
    starts = [at for at, _ in air.knocks]
    assert 55 <= len(starts) <= 105 and starts == sorted(starts)
    far = conversation.Path(replace(quiet, motion="still")).heard(reference, 0, len(reference))
    loud = np.sqrt(rooms.band_power(far[2000:]))
    tops = [20 * np.log10(np.sqrt(rooms.band_power(sounds[0][:len(sounds[0]) // 10, 0])) / loud)
            for _, sounds in air.knocks]
    # the start of each, from 0 to 20 dB above a data frame, 3 dB either way, and already dying away
    assert -6 < min(tops) < 5 and 15 < max(tops) < 24
    at, sounds = air.knocks[0]
    heard = np.concatenate([_advance(air)[0] for _ in range((at + len(sounds[0])) // CHUNK + 1)])
    assert np.std(heard[:at]) < 1e-3 * np.std(heard[at:at + 480])


def test_a_conversation_gets_past_sudden_sounds():
    room = replace(room_for(4), noise="white", snr_db=30.0, blocked_db=0.0)
    calm, loud = (conversation.converse(core(), room, 4, texts=6, sizes=(), knocks=k)[0] for k in (0.0, 2.0))
    assert all(m["confirmed"] for m in loud["messages"]) and loud["wrong"] == 0
    assert loud["ended"] > calm["ended"] + 5  # some of them broke a message: more than 0.2 s of chance


@pytest.mark.parametrize("pair", conversation.MEASURED)
@pytest.mark.parametrize("sender", (0, 1))
def test_devices_colour_what_the_other_phone_hears_and_keep_its_loudness(pair, sender):
    room = replace(room_for(4), ppm=0.0, snr_db=80.0, mics=2)
    reference = np.random.default_rng(1).normal(size=2 * SR)
    heard = {}
    for devices in (None, pair):
        air = conversation.Air(room, reference, 5, devices=devices)
        air.played[sender, :len(reference)] = reference
        heard[devices] = np.concatenate([_advance(air)[1 - sender][:, 0] / air.scale[1 - sender] for _ in range(12)])
    flat, coloured = heard.values()
    path = "2".join((conversation.MEASURED[pair][sender], conversation.MEASURED[pair][1 - sender]))
    measured = rooms.device_filter(path) if pair == "mac-pixel" else rooms.phone_filters(path)[0]
    tone = air.pairs[sender]
    np.testing.assert_allclose(tone / np.linalg.norm(tone), measured / np.linalg.norm(measured), atol=1e-12)
    np.testing.assert_allclose(air.sent[sender][0][:SR], rooms.fftconvolve(reference, tone)[:SR], atol=1e-5)
    assert rooms.band_power(coloured) == pytest.approx(rooms.band_power(flat), rel=0.1)
    assert np.std(coloured - flat) > 0.3 * np.std(flat)


def test_a_phone_hears_itself_as_much_louder_than_the_other_as_it_was_measured():
    """The same sound from both, 36.5 cm apart in a room without echoes."""
    room = replace(room_for(4), ppm=0.0, snr_db=80.0, mics=2, rt60=0.05, directivity_db=60.0, blocked_db=0.0)
    far = np.array(room.mic) - np.array(room.source)
    room = replace(room, mic=tuple(np.array(room.source) + rooms.PHONES_APART * far / np.linalg.norm(far)))
    reference = np.random.default_rng(1).normal(size=2 * SR)
    level = {}
    for sender in (0, 1):
        air = conversation.Air(room, reference, 5, devices="pixel-moto")
        air.played[sender, :len(reference)] = reference
        level[sender] = np.concatenate([_advance(air)[1] for _ in range(12)])  # at the Moto
    ratio = 10 * np.log10(rooms.band_power(level[1][:, 0]) / rooms.band_power(level[0][:, 0]))
    own, other = (rooms.phone_filters(path)[0] for path in ("moto2moto", "pixel2moto"))
    wanted = [rooms.band_power(rooms.fftconvolve(reference, f)) for f in (own, other)]
    assert ratio == pytest.approx(10 * np.log10(wanted[0] / wanted[1]), abs=1.0)


def test_a_script_sends_each_message_when_it_says():
    room = replace(room_for(4), noise="white", snr_db=30.0, blocked_db=0.0)
    script = [(True, 40, "at", 25.0), (True, 40, "receipt", 0.0), (False, 40, "arrival", 3.0)]
    result, _ = conversation.converse(core(), room, 4, script=script, offset=2.0)
    first, second, third = result["messages"][2:]
    assert result["started"][1] == pytest.approx(2.0, abs=0.05)
    assert [m["sender"] == result["opener"] for m in (first, second, third)] == [True, True, False]
    assert first["pressed"] == pytest.approx(27.0, abs=0.05)
    assert second["pressed"] == pytest.approx(first["confirmed"], abs=0.05)
    assert third["pressed"] == pytest.approx(second["arrived"] + 3.0, abs=0.05)


def test_a_phone_with_one_microphone_hears_the_same_on_both_channels():
    room = replace(room_for(4), ppm=0.0, snr_db=20.0, mics=2)
    reference = np.random.default_rng(1).normal(size=2 * SR)
    air = conversation.Air(room, reference, 5, knocks=0.5, devices="pixel-moto")
    air.played[:, :len(reference)] = reference
    pixel, moto = (np.concatenate(x) for x in zip(*(_advance(air) for _ in range(12)), strict=True))
    np.testing.assert_array_equal(moto[:, 0], moto[:, 1])
    assert np.std(pixel[:, 0] - pixel[:, 1]) > 0.1 * np.std(pixel[:, 0])
