"""Receive-side channel shortening: estimate a room response from known samples, then design a
regularized filter that leaves the response's early part and cancels its late part.

Everything here is a pure function of its arguments; nothing reads a recording or a payload.

The filter family (preregistered in preregistration.json):

1. Channel estimate. Ridge-regularized least squares of the response h over delays [-P, T)
   from a known transmitted segment x and the received samples aligned to it. Only received
   samples that depend on known transmitted samples alone are equations, so payload bytes the
   receiver does not know never enter the fit.
2. Target. The window of `target_len` delays holding the most energy of h; the target response
   c is h on that window and zero elsewhere. target_len = 1 is a full (single-tap) equalizer.
3. Filter. In the frequency domain W = B C conj(H) / (|H|^2 + lam * mean_band |H|^2), with B a
   band mask with 200 Hz raised-cosine edges; w is the inverse transform cut to `filt_len` taps
   where it holds the most energy, with a short taper at both ends.

A linear filter before the FFT does not change any bin's signal-to-noise ratio in steady state;
what it changes is how much of the room's response lies inside the cyclic prefix. The figures
reported for a filter are therefore the shortening ratio (energy of w*h inside the target window
over the energy outside it) and the classical noise-enhancement factor (how much the filter tilts
noise against signal across the band). The decoder's own error-vector magnitude on the filtered
capture is reported separately by the harness.
"""

import numpy as np
from scipy.fft import irfft, next_fast_len, rfft
from scipy.sparse.linalg import LinearOperator, cg

SR = 48000


def estimate_channel(x, y, precursor, tail, ridge_rel=3e-4, maxiter=80, margin=0):
    """Least-squares response over delays [-precursor, tail) from known x and aligned y.

    x: known transmitted samples, x[0] is the first sample of the frame. Samples of the frame
       after len(x) are unknown to the receiver and are not used.
    y: received samples with y[0] aligned to x[0] at the nominal (strongest-chirp) arrival.
       y must hold at least len(x) samples; y[n] for n < 0 is not needed (silence before the
       frame is assumed, which the schedules guarantee with at least 12,000 samples of gap).
    Returns (h, residual_power, signal_power): h has precursor + tail taps, h[j] is delay
    j - precursor.

    Equation m (0 <= m < len(x)) is y[m - precursor] = sum_j h[j] x[m - j]. For m < precursor
    the received sample lies before y[0]; those equations are dropped. Every equation kept
    involves x only at indices <= m < len(x), so only known samples enter.
    """
    x = np.asarray(x, dtype=float)
    y = np.asarray(y, dtype=float)
    count = precursor + tail
    size = next_fast_len(len(x) + count + 16)
    X = rfft(x, size)
    mask = np.zeros(size)
    # `margin` drops the last received samples too: a path earlier than the alignment (another
    # microphone, or a direct path before a stronger reflection) brings payload into them.
    mask[precursor:len(x) - margin] = 1.0
    obs = np.zeros(size)
    obs[precursor:len(x) - margin] = y[:len(x) - precursor - margin]
    power = np.abs(X) ** 2
    smooth = np.convolve(power, np.ones(51) / 51, mode="same")
    ridge = ridge_rel * float(np.median(smooth))

    def adjoint(z):
        return irfft(rfft(z) * X.conj(), size)[:count]

    def normal(h):
        return adjoint(mask * irfft(rfft(h, size) * X, size)) + ridge * h

    def precondition(h):
        return irfft(rfft(h, size) / (smooth + ridge), size)[:count]

    op = LinearOperator((count, count), matvec=normal, dtype=float)
    pre = LinearOperator((count, count), matvec=precondition, dtype=float)
    h, _ = cg(op, adjoint(mask * obs), M=pre, maxiter=maxiter, rtol=1e-7)
    fit = mask * irfft(rfft(h, size) * X, size)
    resid = float(np.sum((fit - mask * obs) ** 2) / max(1.0, mask.sum()))
    sig = float(np.sum((mask * obs) ** 2) / max(1.0, mask.sum()))
    return h, resid, sig


def to_receiver_clock(x, ppm):
    """x as a receiver whose clock is offset by `ppm` records it: x read at t / (1 + ppm 1e-6).

    `ppm` follows the decoder's convention (resampling a capture by +ppm removes the offset), so
    the known waveform is read at the inverse scale. Windowed sinc, 32 taps.
    """
    x = np.asarray(x, dtype=float)
    if ppm == 0:
        return x
    n = len(x)
    t = np.arange(n) / (1.0 + ppm * 1e-6)
    base = np.floor(t).astype(np.int64)
    frac = t - base
    half = 16
    out = np.zeros(n)
    for k in range(-half + 1, half + 1):
        idx = base + k
        ok = (idx >= 0) & (idx < n)
        u = frac - k
        w = np.sinc(u) * (0.5 + 0.5 * np.cos(np.pi * u / half))
        out[ok] += x[idx[ok]] * w[ok]
    return out


def band_mask(n, lo, hi, edge=200.0, sr=SR):
    f = np.arange(n // 2 + 1) * sr / n
    m = np.zeros_like(f)
    m[(f >= lo) & (f <= hi)] = 1.0
    for a, b, rising in ((lo - edge, lo, True), (hi, hi + edge, False)):
        sel = (f > a) & (f < b)
        t = (f[sel] - a) / (b - a)
        m[sel] = 0.5 - 0.5 * np.cos(np.pi * (t if rising else 1 - t))
    return m


def best_window(energy, length):
    """Start of the `length`-long window with the largest summed energy."""
    if length >= len(energy):
        return 0
    c = np.concatenate([[0.0], np.cumsum(energy)])
    sums = c[length:] - c[:-length]
    return int(np.argmax(sums))


def design(h, precursor, lo, hi, target_len, lam, filt_len, sr=SR):
    """The shortening filter for response h (delays [-precursor, len(h) - precursor)).

    Returns dict(w, first_delay, target_start, target_len, shortening_db, noise_enhancement_db,
    filt_len). w[k] has delay first_delay + k. The target window is in the same delay units.
    """
    h = np.asarray(h, dtype=float)
    n = next_fast_len(4 * (len(h) + max(filt_len, len(h))))
    start = best_window(h ** 2, target_len)
    c = np.zeros_like(h)
    c[start:start + target_len] = h[start:start + target_len]
    # Put delay 0 at index 0 (negative delays wrap to the end).
    H = rfft(np.roll(np.pad(h, (0, n - len(h))), -precursor))
    C = rfft(np.roll(np.pad(c, (0, n - len(c))), -precursor))
    B = band_mask(n, lo, hi, sr=sr)
    ref = float(np.mean(np.abs(H[B > 0.5]) ** 2))
    W = B * C * np.conj(H) / (np.abs(H) ** 2 + lam * ref)
    w_full = irfft(W, n)
    if filt_len >= n:
        filt_len = n
    # Choose the filt_len-long circular window with most energy, as delays.
    e = np.concatenate([w_full ** 2, w_full ** 2])
    s = best_window(e[:n + filt_len - 1], filt_len) % n
    idx = (s + np.arange(filt_len)) % n
    w = w_full[idx].copy()
    taper = max(1, filt_len // 40)
    ramp = 0.5 - 0.5 * np.cos(np.pi * (np.arange(taper) + 0.5) / taper)
    w[:taper] *= ramp
    w[-taper:] *= ramp[::-1]
    first_delay = s if s <= n // 2 else s - n
    # Achieved figures with the truncated filter.
    wpad = np.zeros(n)
    for k, d in enumerate(first_delay + np.arange(filt_len)):
        wpad[d % n] += w[k]
    Wt = rfft(wpad)
    G = Wt * H
    g = irfft(G, n)  # combined response, delay 0 at index 0
    delays = np.arange(n)
    delays[delays > n // 2] -= n
    tstart = start - precursor
    inside = (delays >= tstart) & (delays < tstart + target_len)
    e_in = float(np.sum(g[inside] ** 2))
    e_out = float(np.sum(g[~inside] ** 2))
    band = B > 0.5
    ne = float(np.mean(np.abs(Wt[band]) ** 2) * np.mean(np.abs(H[band]) ** 2)
               / max(1e-30, np.mean(np.abs(G[band]) ** 2)))
    return dict(w=w, first_delay=int(first_delay), target_start=int(tstart), target_len=int(target_len),
                shortening_db=10 * np.log10(max(e_in, 1e-30) / max(e_out, 1e-30)),
                noise_enhancement_db=10 * np.log10(max(ne, 1e-30)), filt_len=int(filt_len))


def design_multi(hs, noises, precursor, lo, hi, target_len, lam, filt_len, sr=SR):
    """One filter per microphone whose outputs are summed into one channel.

    W_m = B C conj(H_m) / s_m / (sum_m |H_m|^2 / s_m + lam * mean_band(sum_m |H_m|^2 / s_m)), s_m
    the microphone's fit residual power; C is the target window of the strongest microphone's
    response. With one microphone this is design(). Returns (list of per-mic dicts as design()
    returns, summary dict) where the summary holds the combined figures.
    """
    hs = [np.asarray(h, dtype=float) for h in hs]
    L = max(len(h) for h in hs)
    n = next_fast_len(4 * (L + max(filt_len, L)))
    strongest = int(np.argmax([np.sum(h ** 2) for h in hs]))
    href = hs[strongest]
    start = best_window(href ** 2, target_len)
    c = np.zeros_like(href)
    c[start:start + target_len] = href[start:start + target_len]
    Hs = [rfft(np.roll(np.pad(h, (0, n - len(h))), -precursor)) for h in hs]
    C = rfft(np.roll(np.pad(c, (0, n - len(c))), -precursor))
    B = band_mask(n, lo, hi, sr=sr)
    s = [max(v, 1e-30) for v in noises]
    P = sum(np.abs(H) ** 2 / sm for H, sm in zip(Hs, s))
    ref = float(np.mean(P[B > 0.5]))
    Ws = [B * C * np.conj(H) / sm / (P + lam * ref) for H, sm in zip(Hs, s)]
    filt_len = min(filt_len, n)
    # One delay window for all microphones, where their summed energy is largest.
    w_full = [irfft(W, n) for W in Ws]
    e = sum(w ** 2 for w in w_full)
    ee = np.concatenate([e, e])
    st = best_window(ee[:n + filt_len - 1], filt_len) % n
    idx = (st + np.arange(filt_len)) % n
    taper = max(1, filt_len // 40)
    ramp = 0.5 - 0.5 * np.cos(np.pi * (np.arange(taper) + 0.5) / taper)
    first_delay = st if st <= n // 2 else st - n
    out = []
    G = np.zeros(n // 2 + 1, dtype=complex)
    Wts = []
    for w_f, H in zip(w_full, Hs):
        w = w_f[idx].copy()
        w[:taper] *= ramp
        w[-taper:] *= ramp[::-1]
        wpad = np.zeros(n)
        np.add.at(wpad, (first_delay + np.arange(filt_len)) % n, w)
        Wt = rfft(wpad)
        Wts.append(Wt)
        G += Wt * H
        out.append(dict(w=w, first_delay=int(first_delay), filt_len=int(filt_len)))
    g = irfft(G, n)
    delays = np.arange(n)
    delays[delays > n // 2] -= n
    tstart = start - precursor
    inside = (delays >= tstart) & (delays < tstart + target_len)
    e_in, e_out = float(np.sum(g[inside] ** 2)), float(np.sum(g[~inside] ** 2))
    band = B > 0.5
    # Noise enhancement: output noise (independent across microphones, each of power s_m) over
    # output signal, relative to the best single microphone's input ratio.
    noise_out = sum(np.mean(np.abs(Wt[band]) ** 2) * sm for Wt, sm in zip(Wts, s))
    sig_out = np.mean(np.abs(G[band]) ** 2)
    best_in = max(np.mean(np.abs(H[band]) ** 2) / sm for H, sm in zip(Hs, s))
    ne = noise_out / max(sig_out, 1e-30) * best_in
    summary = dict(target_start=int(tstart), target_len=int(target_len),
                   shortening_db=10 * np.log10(max(e_in, 1e-30) / max(e_out, 1e-30)),
                   noise_enhancement_db=10 * np.log10(max(ne, 1e-30)), filt_len=int(filt_len),
                   strongest_mic=strongest)
    return out, summary


def apply_multi(rx, filters):
    """Sum over microphones of each filtered channel; returns one channel (1 x samples)."""
    z = sum(apply(ch, d["w"], d["first_delay"]) for ch, d in zip(rx, filters))
    return np.asarray(z)[None, :]


def shortening_ratio_db(h, precursor, target_len):
    """Energy of h inside its best target window over the energy outside, in dB (no filter)."""
    h = np.asarray(h, dtype=float)
    s = best_window(h ** 2, target_len)
    e_in = float(np.sum(h[s:s + target_len] ** 2))
    e_out = float(np.sum(h ** 2)) - e_in
    return 10 * np.log10(max(e_in, 1e-30) / max(e_out, 1e-30))


def apply(y, w, first_delay):
    """z[n] = sum_k w[k] y[n - first_delay - k], same length as y (zeros outside y)."""
    y = np.asarray(y, dtype=float)
    full = np.convolve(y, w) if len(w) < 64 else _fftconv(y, w)
    # full[m] = sum_k w[k] y[m - k]; z[n] = full[n - first_delay]
    z = np.zeros(len(y))
    lo = max(0, first_delay)
    for n0 in (lo,):
        src = n0 - first_delay
        count = min(len(y) - n0, len(full) - src)
        if count > 0 and src >= 0:
            z[n0:n0 + count] = full[src:src + count]
    if first_delay > 0:
        z[:first_delay] = 0.0
    return z


def _fftconv(a, b):
    n = next_fast_len(len(a) + len(b) - 1)
    return irfft(rfft(a, n) * rfft(b, n), n)[:len(a) + len(b) - 1]
