"""The arms of comparison 1, as functions of what each arm is given.

- as_is(frame): the frame's received audio, unchanged; with two microphones the decoder's own
  automatic two-input selection runs on both.
- own(frame, p): a filter trained only on the frame's own preamble and two training symbols
  (frame.known_prefix samples of frame.tx), applied to that frame.
- probe(train, p, ppm): a filter trained on an earlier frame used as a known probe (its whole
  transmitted waveform: a receiver knows a probe's waveform, or a frame's once every block of it
  has verified), returned for application to later frames on the same route.

With two microphones the filter is one filter per microphone whose outputs are summed
(teq.design_multi), and the decoder receives that one channel.

Parameters p (dict): precursor, tail, ridge, target_len, lam, filt_len. Nothing here reads
frame.expected.
"""

import numpy as np
from scipy.fft import irfft, next_fast_len, rfft

import corpus
import teq


def as_is(frame):
    return frame.rx


class Trained:
    """A trained filter set and its figures."""

    def __init__(self, filters, summary, fits):
        self.filters = filters
        self.summary = summary
        self.fits = fits

    def apply(self, frame):
        if len(self.filters) != frame.rx.shape[0]:
            raise ValueError("a filter per microphone is required")
        return teq.apply_multi(frame.rx, self.filters)

    def figures(self):
        return dict(shortening_db=round(float(self.summary["shortening_db"]), 2),
                    noise_enhancement_db=round(float(self.summary["noise_enhancement_db"]), 2),
                    fit_snr_db=[round(float(v), 2) for v in self.fits],
                    first_delay=int(self.filters[0]["first_delay"]), filt_len=int(self.summary["filt_len"]))


def train(x, rx, cfg, p):
    hs, noises, fits = [], [], []
    for ch in rx:
        h, resid, sig = teq.estimate_channel(x, ch[corpus.LEAD:], p["precursor"], p["tail"], ridge_rel=p["ridge"],
                                             margin=p.get("margin", 0))
        hs.append(h)
        noises.append(resid)
        fits.append(10 * np.log10(sig / max(resid, 1e-30)))
    filters, summary = teq.design_multi(hs, noises, p["precursor"], cfg.f_lo, cfg.f_hi, p["target_len"],
                                        p["lam"], p["filt_len"])
    return Trained(filters, summary, fits)


def own(frame, p):
    """A1: the payload-independent reference prefix (corpus.reference_prefix), not the
    transmitted frame's own prefix, whose clipping depends on the frame's payload."""
    t = train(frame.ref_prefix, frame.rx, frame.cfg, p)
    return t.apply(frame), t


def probe(train_frame, p, ppm):
    x = teq.to_receiver_clock(train_frame.tx, ppm)
    return train(x, train_frame.rx, train_frame.cfg, p)


def _correlation(a, b):
    return float(np.dot(a, b) / max(np.linalg.norm(a) * np.linalg.norm(b), 1e-30))


def capture_ppm(frames, upto=None):
    """Clock offset of a capture from the spacing of its frames' received known prefixes.

    The preamble and training symbols of every frame of one geometry are known, so the received
    copies of two frames correlate at their true spacing whatever the room does. Only frames up
    to and including `upto` (the frame being decoded) are used, since later frames have not
    arrived when it is decoded, and only received samples up to the end of each frame's first training
    symbol, so no payload sample enters on a path up to one symbol early. Returns ppm in the decoder's convention (resampling
    the capture by +ppm removes it), or 0 with no second usable frame. Uses received audio and
    the schedule's nominal spacing only.
    """
    frames = sorted(frames, key=lambda f: f.extra["schedule_index"])
    if upto is not None:
        frames = [f for f in frames if f.extra["schedule_index"] <= upto.extra["schedule_index"]]
    if len(frames) < 2:
        return 0.0
    first = frames[0]
    # Frames of one geometry share their preamble and training symbols; a scrambled and an
    # unscrambled profile of one geometry differ only in the encoder's clip scale (references
    # correlate at 0.99999), so compatibility is a correlation, not byte equality (review round 2).
    same = [f for f in frames[1:] if f.known_prefix == first.known_prefix
            and _correlation(f.ref_prefix, first.ref_prefix) >= 0.999]
    if not same:
        return 0.0
    last = same[-1]
    # Stop one training symbol before the payload: LEAD is the strongest arrival, and an earlier
    # path (up to one symbol earlier) must not bring payload into the window (review round 2).
    symbol = (first.known_prefix - corpus.PREAMBLE) // 2
    n = first.known_prefix - symbol
    a = first.rx[0][corpus.LEAD - 2048:corpus.LEAD + n]
    b = last.rx[0][corpus.LEAD - 2048:corpus.LEAD + n]
    size = next_fast_len(2 * len(a))
    xc = irfft(rfft(b, size) * np.conj(rfft(a, size)), size)
    lags = np.r_[np.arange(0, 2400), np.arange(size - 2400, size)]  # arrivals can lock on different taps
    k = int(lags[int(np.argmax(xc[lags]))])
    y0, y1, y2 = xc[(k - 1) % size], xc[k], xc[(k + 1) % size]
    den = y0 - 2 * y1 + y2
    frac = 0.5 * (y0 - y2) / den if den != 0 else 0.0
    shift = (k if k < size // 2 else k - size) + frac
    # Windows were cut at each frame's strongest-chirp arrival (whole samples), so the spacing is
    # the difference of those arrivals plus the residual shift between the two windows.
    measured = (last.offset_s - first.offset_s) * corpus.SR + shift
    nominal = (last.extra["schedule_index"] - first.extra["schedule_index"]) * first.extra["step"]
    return (measured / nominal - 1.0) * 1e6
