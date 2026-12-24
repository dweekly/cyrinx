"""The echo-following receiver on a small made-up channel: one strong echo that changes length during the frame."""
import numpy as np
import pytest
import receiver

SR = 48000


def heard(wave, speed, seed=1):
    """The direct sound plus an echo at 0.6 of it, 7 ms later and lengthening at `speed` m/s."""
    n = np.arange(len(wave) + 12000)
    padded = np.concatenate([np.zeros(4000), wave, np.zeros(8000 + 64)])
    delay = .007 * SR + speed / receiver.SOUND * n
    at = n - delay
    whole = np.floor(at).astype(int)
    part = at - whole
    k = np.arange(-31, 33)
    taps = np.sinc(part[:, None] - k) * np.cos(np.pi * (part[:, None] - k) / 66) ** 2
    echo = (padded[np.clip(whole[:, None] + k, 0, len(padded) - 1)] * taps).sum(1)
    x = padded[:len(n)] + .6 * echo
    noise = np.random.default_rng(seed).normal(size=len(x)) * x.std() / 30
    return (x + noise).astype(np.float32)


def transmission(cfg):
    size = receiver.geometry(cfg).payload_bytes
    sent = np.random.default_rng(3).integers(0, 256, size, dtype=np.uint8)
    return receiver.transmit(cfg, sent), sent.reshape(-1, 256)


@pytest.mark.parametrize("profile, speed", [(14, 0.01), (14, 0.05), (12, 0.003)])
def test_reads_a_frame_the_shipped_receiver_loses(profile, speed):
    cfg = receiver.config(profile)
    wave, sent = transmission(cfg)
    ok, got, valid, report = receiver.decode(cfg, heard(wave, speed))
    assert report.shipped < len(sent)
    assert report.rounds > 0
    assert ok == len(sent)
    assert valid.all()
    assert np.array_equal(got, sent)


def test_a_silent_or_broken_second_microphone_does_no_harm():
    cfg = receiver.config(14)
    wave, sent = transmission(cfg)
    x = heard(wave, 0.01)
    for second in (np.zeros(len(x)), np.full(len(x), np.nan)):
        ok, got, _, _ = receiver.decode(cfg, x, second)
        assert ok == len(sent)
        assert np.array_equal(got, sent)


@pytest.mark.parametrize("capture", [np.zeros(220000), np.zeros(10), np.full(220000, np.nan),
                                     np.random.default_rng(2).normal(size=220000) * .1])
def test_no_blocks_without_a_frame(capture):
    ok, _, valid, _ = receiver.decode(receiver.config(14), capture)
    assert ok == 0
    assert not valid.any()


def test_an_unknown_scrambler_is_refused():
    cfg = receiver.config(14)
    wave, _ = transmission(cfg)
    x = np.concatenate([np.zeros(4000), wave, np.zeros(8000)])
    assert receiver.decode(cfg, x, scrambler=2)[0] == 0
