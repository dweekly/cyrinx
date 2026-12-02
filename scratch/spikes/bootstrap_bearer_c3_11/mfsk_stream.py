"""Streaming wrapper around the unchanged RS(15,11) MFSK floor, C3-11 spike only.

scratch/hw20k/mfsk.py has only a batch decoder: it needs the payload length and
takes the global argmax of the chirp correlation over the whole capture. A
bootstrap receiver cannot do either, so this wrapper adds, as preregistered:

- a thresholded normalized-correlation detector for the 120 ms preamble chirp,
- frame-start refinement by the argmax of |raw correlation| near the crossing,
- decoding at each declared message length in turn, the CRC deciding.

The tone detector, RS decoder and CRC are mfsk.py's own functions.
"""

import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "hw20k"))
import mfsk  # noqa: E402

SR = mfsk.SR
THRESHOLD = 0.20
REFINE_BEFORE = 480
REFINE_AFTER = 2400
RESUME_AFTER_FAIL = 2400
LENGTH_CLASSES = (8, 16, 64)

REF = mfsk._chirp(mfsk.CHIRP_F0, mfsk.CHIRP_F1, mfsk.CHIRP_DUR, SR, amp=1.0)
L_REF = len(REF)
REF_ENERGY = float(np.sum(REF ** 2))
GAP_SAMPLES = int(mfsk.GAP * SR)
SYM_SAMPLES = int(mfsk.T_SYM * SR)
SKIP = int(mfsk.GUARD_SKIP * SR)
WLEN = SYM_SAMPLES - SKIP
FREQS = mfsk._tone_freqs()
BASIS = np.exp(-2j * np.pi * np.outer(FREQS, np.arange(WLEN) / SR))


def n_symbols(payload_len):
    return mfsk._stream_geometry(2 + payload_len + 4)[3]


def frame_samples(payload_len):
    """Airtime samples: chirp + gap + symbols (the trailing 100 ms pad excluded)."""
    return L_REF + GAP_SAMPLES + n_symbols(payload_len) * SYM_SAMPLES


def modulate(message):
    w = mfsk.modulate(bytes(message)).astype(np.float64)
    return w[:frame_samples(len(message))]


def energy_matrix(x, data_start, n_syms):
    E = np.empty((n_syms, len(FREQS)))
    for s in range(n_syms):
        a = data_start + s * SYM_SAMPLES + SKIP
        win = x[a:a + WLEN]
        if len(win) < WLEN:
            win = np.pad(win, (0, WLEN - len(win)))
        E[s] = np.abs(BASIS @ win) ** 2
    return E


def decode_at(x, frame_start, payload_len):
    body_len = 2 + payload_len + 4
    n_cw, base_n, _, n_syms = mfsk._stream_geometry(body_len)
    E = energy_matrix(x, frame_start + L_REF + GAP_SAMPLES, n_syms)
    nibs, confs = mfsk._decide(E)
    payload, ok = mfsk._decode_stream(nibs, confs, n_cw, base_n, body_len, payload_len)
    return payload if ok else None


def genie_decode(x, frame_start, payload_len):
    return decode_at(x, frame_start, payload_len)


def _fft_valid_corr(seg, ref):
    n = len(seg) + len(ref)
    nfft = 1 << (n - 1).bit_length()
    r = np.fft.irfft(np.fft.rfft(seg, nfft) * np.conj(np.fft.rfft(ref, nfft)), nfft)
    return r[:len(seg) - len(ref) + 1]


class MFSKReceiver:
    def __init__(self, classes=LENGTH_CLASSES):
        self.classes = tuple(sorted(classes, key=frame_samples))
        self.buf = np.zeros(0)
        self.base = 0          # absolute index of buf[0]
        self.pos = 0           # absolute index of the next start position to test
        self.pending = None    # (detect_abs, start_abs, next_class_index)
        self.detections = 0
        self.deliveries = []

    def _rho_from(self, lo_abs):
        """Normalized correlation at absolute start positions lo_abs..(end - L_REF)."""
        lo = lo_abs - self.base
        seg = self.buf[lo:]
        if len(seg) < L_REF:
            return np.zeros(0), np.zeros(0)
        dot = _fft_valid_corr(seg, REF)
        c = np.concatenate([[0.0], np.cumsum(seg * seg)])
        energy = c[L_REF:] - c[:-L_REF]
        # A window with no energy (digital silence, where the running sum is exactly flat) has no
        # correlation; normalizing the FFT's roundoff there would read as a detection.
        rho = np.zeros_like(dot)
        live = energy > 0
        rho[live] = dot[live] / np.sqrt(energy[live] * REF_ENERGY)
        return rho, dot

    def _end_abs(self):
        return self.base + len(self.buf)

    def _trim(self):
        keep_from = (self.pending[1] if self.pending else self.pos) - REFINE_BEFORE - 8
        n = keep_from - self.base
        if n > 0:
            self.buf = self.buf[n:]
            self.base += n

    def ingest(self, chunk):
        self.buf = np.concatenate([self.buf, np.asarray(chunk, dtype=np.float64)])
        out = []
        while True:
            if self.pending is None:
                end = self._end_abs()
                if end - self.pos < L_REF:
                    break
                rho, _ = self._rho_from(self.pos)
                hits = np.nonzero(rho >= THRESHOLD)[0]
                if len(hits) == 0:
                    self.pos = end - L_REF + 1
                    break
                det = self.pos + int(hits[0])
                if end < det + REFINE_AFTER + L_REF:
                    self.pos = det          # wait for the refinement window
                    break
                lo = max(det - REFINE_BEFORE, self.base)
                hi = det + REFINE_AFTER
                seg = self.buf[lo - self.base:hi - self.base + L_REF]
                raw = _fft_valid_corr(seg, REF)
                start = lo + int(np.argmax(np.abs(raw)))
                self.detections += 1
                self.pending = (det, start, 0)
            det, start, k = self.pending
            delivered = False
            waiting = False
            while k < len(self.classes):
                plen = self.classes[k]
                need = start + frame_samples(plen)
                if self._end_abs() < need:
                    waiting = True
                    break
                msg = decode_at(self.buf, start - self.base, plen)
                k += 1
                if msg is not None:
                    rec = (msg, start, self._end_abs())
                    self.deliveries.append(rec)
                    out.append(rec)
                    self.pos = start + frame_samples(plen)
                    self.pending = None
                    delivered = True
                    break
            if waiting:
                self.pending = (det, start, k)
                break
            if not delivered:
                self.pending = None
                self.pos = det + RESUME_AFTER_FAIL
        self._trim()
        return out
