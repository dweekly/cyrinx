"""receiver.py on a small made-up channel: one strong echo that changes length during the frame."""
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
    frame = np.random.default_rng(3).integers(0, 256, 1 << 16, dtype=np.uint8)
    size, samples = receiver.sizes(cfg)
    return receiver.transmit(cfg, frame[:size], samples), frame[:size].reshape(-1, 256)


@pytest.mark.parametrize("speed", [0.0, 0.01])
def test_recovers_a_frame_with_a_moving_echo(speed):
    cfg = receiver.config(14)
    wave, sent = transmission(cfg)
    ok, got, valid = receiver.decode(cfg, heard(wave, speed))
    assert ok == len(sent)
    assert np.array_equal(got, sent)
    assert valid.all()


@pytest.mark.parametrize("profile, speed", [(14, 0.0), (14, 0.01), (12, 0.001)])
def test_c_version_recovers_a_frame_with_a_moving_echo(profile, speed):
    cfg = receiver.config(profile)
    wave, sent = transmission(cfg)
    ok, got, valid, report = receiver.decode_in_c(cfg, heard(wave, speed))
    assert report.found
    assert ok == len(sent)
    assert np.array_equal(got, sent)
    assert valid.all()


@pytest.mark.parametrize("capture", [np.zeros(220000), np.zeros(10), np.full(220000, np.nan),
                                     np.random.default_rng(2).normal(size=220000) * .1])
def test_c_version_gives_no_blocks_without_a_frame(capture):
    ok, _, valid, _ = receiver.decode_in_c(receiver.config(14), capture)
    assert ok == 0
    assert not valid.any()


def test_noise_gives_no_blocks():
    cfg = receiver.config(14)
    x = np.random.default_rng(2).normal(size=220000).astype(np.float32) * .1
    ok, _, _ = receiver.decode(cfg, x, rounds=2)
    assert ok == 0


def test_soft_decoder_agrees_with_a_clean_code_word():
    cfg = receiver.config(14)
    wave, _ = transmission(cfg)
    f = receiver.Steady(cfg, np.concatenate([np.zeros(4000), wave, np.zeros(8000)]).astype(np.float32))
    llr = receiver._demap(f.Y[2:, f.data] / (f.Y[0] / f.sent[0])[f.data], .05, cfg.bits).reshape(-1)
    ok, _, _, again = f.check(np.ascontiguousarray(llr))
    assert ok == f.blocks
    llr[::7] = 0  # erased bits must come back from the others
    used = f.owner >= 0
    soft = f.soften(np.ascontiguousarray(llr))
    assert np.array_equal(soft[used] < 0, again[used] == 1)
