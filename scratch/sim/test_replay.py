"""The replay on a made-up recording whose room, clock and noise are known exactly."""
import json

import numpy as np
import pytest
from scipy.signal import fftconvolve

import replay
from channel import resample
from core import core
from replay import SR, WORKS, links, predict, sweep

GAP = 12000
PPM = 28.0
IDLE = 14  # leaves room tone about twice as long as a frame, so that draws differ


def true_response():
    h = np.zeros(4800)
    h[100], h[580], h[1500] = 0.2, 0.25, -0.05  # an echo louder than the direct sound, 10 ms behind it
    return h


def record(where, noise):
    """A recording folder. `noise` is the strength of the white noise at each of the two microphones."""
    frames, waves, at = [], [], 0
    for pid in (14, 12):
        wave, payload = core().encode(pid, 5)
        frames.append(dict(profile=pid, offset=at, samples=len(wave), payload_hex=payload.tobytes().hex()))
        waves.append(np.pad(wave, (0, GAP)))
        at += len(wave) + GAP
    mono = np.concatenate(waves)
    s, z, gap = sweep(), np.zeros(3 * SR), np.zeros((int(1.5 * SR), 2))
    sweeps = np.concatenate([part for a, b in ((s, z), (z, s), (s, s)) for part in (np.stack([a, b], 1), gap)])
    chunks = {"chunk0": np.stack([mono, mono], 1), "chunk1": sweeps}
    np.savez(where / "tx-mac.npz", **{k: v.astype(np.float32) for k, v in chunks.items()})
    sent = np.concatenate([np.zeros(IDLE * SR + 777), mono, np.zeros(SR), sweeps.mean(axis=1), np.zeros(2 * SR)])
    heard = resample(np.convolve(sent, true_response()), PPM)
    heard = heard[:, None] + np.random.default_rng(1).normal(size=(len(heard), 2)) * noise
    np.rint(heard * 32767).astype("<i2").tofile(where / "seg-mac.rx-pixel.pcm")
    segment = dict(tx="mac", receivers=["pixel"], idle_s=IDLE, chunks=[
        dict(kind="frames", frames=frames),
        dict(kind="sweeps", offsets=[i * (3 * SR + len(gap)) for i in range(3)], names=["ch0", "ch1", "both"])])
    (where / "record.json").write_text(json.dumps(dict(segments=[segment])))
    return where


@pytest.fixture(scope="module")
def folder(tmp_path_factory):
    return record(tmp_path_factory.mktemp("matrix"), (1e-3, 1e-3))


def test_the_path_and_the_clock_are_recovered(folder):
    link = next(links(folder))
    assert link["ppm"] == pytest.approx(PPM, abs=1.0)
    h, want = link["h"][:, 0], true_response()
    assert link["h"].shape[1] == 2
    peak = int(np.argmax(np.abs(h)))
    assert peak == pytest.approx(replay.BEFORE, abs=1)
    for echo in (100, 580, 1500):
        around = h[peak - 580 + echo - 12:peak - 580 + echo + 13]
        got = np.sign(around[np.argmax(np.abs(around))]) * np.sqrt(np.sum(around ** 2))
        assert got == pytest.approx(want[echo] * np.sqrt(21400 / 24000), rel=0.05)  # the sweep's band only


def test_the_prediction_has_the_level_of_the_recording(folder):
    link = next(links(folder))
    frame = link["frames"][1]
    real = link["heard"][frame["start"]:frame["start"] + len(frame["wave"])]
    guess = predict(link, frame["wave"], 0)
    assert len(guess) == sum(replay.CROP) + len(frame["wave"])
    guess = guess[replay.CROP[0]:-replay.CROP[1]]
    assert guess.shape == real.shape == (len(frame["wave"]), 2)
    assert 20 * np.log10(np.std(guess) / np.std(real)) == pytest.approx(0, abs=0.5)


def test_the_prediction_starts_when_the_recording_does(folder):
    link = next(links(folder))
    frame = link["frames"][1]
    real = link["heard"][frame["start"] - replay.CROP[0]:][:SR, 0]
    match = fftconvolve(predict(link, frame["wave"], 0)[:SR, 0], real[::-1])
    assert abs(int(np.argmax(match)) - (len(real) - 1)) <= 3


def test_repeated_decodes_get_a_different_trace_of_noise_each(folder):
    link = next(links(folder))
    real = link["heard"][:4 * SR]
    added = [replay.again(real, link["tone"], d) - real for d in range(2)]
    for a in added:
        assert 20 * np.log10(np.std(a) / np.std(link["tone"])) == pytest.approx(-30, abs=0.5)
    assert abs(np.corrcoef(added[0][:, 0], added[1][:, 0])[0, 1]) < 0.1


def test_simulated_and_recorded_frames_agree(folder, tmp_path):
    out = tmp_path / "rows.jsonl"
    replay.check(folder, out)
    rows = [json.loads(line) for line in out.read_text().splitlines()[1:]]
    assert len(rows) == 6 and all(r["evidence_class"] == "simulated:measured-channel" for r in rows)
    for r in rows:
        assert r["real"] == r["blocks"] and np.mean(r["simulated"]) >= WORKS * r["blocks"]
        assert r["real_repeats"] == [r["blocks"]] * replay.REPEATS


def test_a_microphone_in_too_much_noise_fails_in_both(tmp_path):
    """The second microphone is lost in noise, so the replay must predict failure there and only there."""
    out = tmp_path / "rows.jsonl"
    replay.check(record(tmp_path, (1e-3, 0.1)), out)
    rows = [json.loads(line) for line in out.read_text().splitlines()[1:]]
    for r in (r for r in rows if r["profile"] == 12 and r["mic"] != "0+1"):
        works = r["mic"] == "0"
        assert (r["real"] >= WORKS * r["blocks"]) == works
        assert (np.mean(r["simulated"]) >= WORKS * r["blocks"]) == works
