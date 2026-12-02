"""NumPy port of the legacy D-CSS control bearer, for the C3-11 spike only.

Ported from Sources/Cyrinx/VDSPPHY.swift (DCSSModem) and
Sources/Cyrinx/AcousticPHY.swift (AcousticPHYLink.encode, decodeAvailableLocked,
findBestPreambleLock, makePreambleBlock). The Kotlin peer is
Apps/HIL/android/app/src/main/java/com/dweekly/cyrinxhil/AcousticPhyLink.kt.

The arithmetic and every decision constant follow the Swift code. Two things
differ, both stated in the preregistration:

- the body carries message || CRC32 so that a corrupted body is rejected; the
  legacy runtime gets that from the Cyrinx frame CRC32C one layer up;
- the receiver resumes its coarse preamble scan where the previous call stopped
  instead of rescanning the whole buffer from sample 0 on every call. Rescanning
  positions that already failed cannot change their outcome, except near the
  end of the buffer where the fine and peak windows were clipped, so the resume
  point backs off by those windows. Buffer drops and trims follow the Swift code
  exactly, which keeps the coarse grid where the Swift code would put it.
"""

import zlib

import numpy as np

SR = 48000
SYMBOL_SAMPLES = 256
SYMBOL_BINS = 256
HEADER_BYTES = 7
MAGIC = (0xAC, 0x51)
FRAME_MAX_BYTES = 2048
SYNC_THRESHOLD = 0.52          # runtimeSyncThreshold() default
COARSE_STEP = 8
FINE_HALF = 8
PEAK_WINDOW = 48
HEADER_SHIFT_MAX = 32
TRIM_MAX = 72000               # trimUnlockedBufferForResync
TRIM_KEEP = 48000
ZC_ROOT = 29
ZC_LENGTH = 127
CHIP_SPAN = 4

LEGACY_BAND = (18500.0, 23500.0)


def crc16_ccitt(data):
    crc = 0xFFFF
    for byte in data:
        crc ^= byte << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


def base_chirp(f0, f1, sr=SR, n=SYMBOL_SAMPLES):
    t = np.arange(n) / sr
    k = (f1 - f0) / (n / sr)
    return np.sin(2.0 * np.pi * (f0 * t + 0.5 * k * t * t))


def symbol_table(f0, f1):
    base = base_chirp(f0, f1)
    idx = (np.arange(SYMBOL_SAMPLES)[None, :] + np.arange(SYMBOL_BINS)[:, None]) % SYMBOL_SAMPLES
    return base[idx]                       # row s = base circularly shifted by s


def preamble_block(f0, f1, sr=SR):
    n = np.arange(ZC_LENGTH, dtype=np.float64)
    phase_zc = -np.pi * ZC_ROOT * n * (n + 1.0) / ZC_LENGTH
    zc = np.exp(1j * phase_zc)
    phase_off = np.repeat(np.angle(zc), CHIP_SPAN)
    centre = 0.5 * (f0 + f1)
    t = np.arange(len(phase_off)) / sr
    return np.sin(2.0 * np.pi * centre * t + phase_off)


def preamble(f0, f1):
    blk = preamble_block(f0, f1)
    return np.concatenate([blk, blk])


def _prefix(payload):
    n = min(len(payload), 0xFFFF)
    return bytes([n >> 8, n & 0xFF]) + bytes(payload[:n])


def modulate_symbols(data, table):
    return table[np.frombuffer(bytes(data), dtype=np.uint8).astype(np.int64) % SYMBOL_BINS].reshape(-1)


def demodulate_bytes(samples, table):
    n = len(samples) // SYMBOL_SAMPLES
    if n == 0:
        return None
    win = np.asarray(samples[:n * SYMBOL_SAMPLES], dtype=np.float64).reshape(n, SYMBOL_SAMPLES)
    scores = np.abs(win @ table.T)
    sym = np.argmax(scores, axis=1).astype(np.uint8)
    if n < 2:
        return None
    length = (int(sym[0]) << 8) | int(sym[1])
    if n < 2 + length:
        return None
    return bytes(sym[2:2 + length])


def header_bytes(length):
    out = bytearray([MAGIC[0], MAGIC[1], 0, (length >> 8) & 0xFF, length & 0xFF])
    crc = crc16_ccitt(out)
    out += bytes([crc >> 8, crc & 0xFF])
    return bytes(out)


def parse_header(b):
    if b is None or len(b) != HEADER_BYTES:
        return None
    if b[0] != MAGIC[0] or b[1] != MAGIC[1] or b[2] != 0:
        return None
    if crc16_ccitt(b[:5]) != ((b[5] << 8) | b[6]):
        return None
    length = (b[3] << 8) | b[4]
    if length == 0 or length > FRAME_MAX_BYTES:
        return None
    return length


def body_bytes(message):
    return bytes(message) + zlib.crc32(bytes(message)).to_bytes(4, "little")


def check_body(body):
    if body is None or len(body) < 4:
        return None
    msg, crc = body[:-4], body[-4:]
    return msg if zlib.crc32(msg).to_bytes(4, "little") == crc else None


class DCSSConfig:
    def __init__(self, band):
        self.band = band
        self.table = symbol_table(*band)
        self.pre = preamble(*band)
        self.pre_energy = max(1e-7, float(np.sum(self.pre ** 2)))
        self.header_samples = (HEADER_BYTES + 2) * SYMBOL_SAMPLES

    def body_samples(self, body_len):
        return (body_len + 2) * SYMBOL_SAMPLES


def modulate(cfg, message):
    """Frame samples (unscaled; caller sets the peak) for one control message."""
    body = body_bytes(message)
    hdr = _prefix(header_bytes(len(body)))
    return np.concatenate([cfg.pre, modulate_symbols(hdr, cfg.table),
                           modulate_symbols(_prefix(body), cfg.table)])


def frame_samples(cfg, message_len):
    return len(cfg.pre) + cfg.header_samples + cfg.body_samples(message_len + 4)


def genie_decode(cfg, rx, frame_start):
    """Decode with the lock placed at the known frame start (diagnostic).

    Only the preamble search is bypassed: the header shift search and the body
    decode are the receiver's own.
    """
    r = DCSSReceiver(cfg)
    r.buf = np.asarray(rx, dtype=np.float64)
    status, msg, _ = r._decode_after_lock(frame_start)
    return msg if status == "delivered" else None


class DCSSReceiver:
    """Streaming receiver with the legacy decision logic."""

    def __init__(self, cfg):
        self.cfg = cfg
        self.buf = np.zeros(0)
        self.base = 0                 # absolute index of buf[0]
        self.resume = 0               # coarse scan resumes here (buffer index, on the 8-grid)
        self.locks = 0                # acquisition attempts: a lock, then its header/body outcome
        self._attempt_open = False    # a lock is waiting for samples; refinements are the same attempt
        self.header_ok = 0
        self.deliveries = []          # (message, frame_start_abs, delivered_at_abs)

    # -- buffer helpers -------------------------------------------------
    def _drop(self, n):
        self.buf = self.buf[n:]
        self.base += n
        self.resume = 0

    def _corr(self, lo, hi):
        """Normalized correlation and dot product at start positions lo..hi."""
        pre = self.cfg.pre
        L = len(pre)
        seg = self.buf[lo:hi + L]
        dot = np.correlate(seg, pre, mode="valid") if len(seg) < 4096 else _fft_valid_corr(seg, pre)
        c = np.concatenate([[0.0], np.cumsum(seg * seg)])
        energy = c[L:] - c[:-L]
        norm = np.sqrt(np.maximum(energy * self.cfg.pre_energy, 1e-7))
        return dot / norm, dot

    def _find_lock(self):
        L = len(self.cfg.pre)
        n = len(self.buf)
        if n < L:
            return None
        limit = n - L
        lower = 0
        start = max(lower, self.resume)
        start -= start % COARSE_STEP
        if start > limit:
            return None
        rho, _ = self._corr(start, limit)
        coarse = np.arange(start, limit + 1, COARSE_STEP)
        hits = coarse[rho[coarse - start] >= SYNC_THRESHOLD * 0.5]
        # positions whose fine/peak windows could still grow are rescanned next call
        safe = limit - (FINE_HALF + PEAK_WINDOW)
        for cs in hits:
            fs = max(lower, cs - FINE_HALF)
            fe = min(limit, cs + FINE_HALF)
            # rho array covers [start, limit]; fine window may begin before start
            r_f, _ = self._corr(fs, fe)
            best_start, best_corr = cs, rho[cs - start]
            for k, p in enumerate(range(fs, fe + 1)):
                if r_f[k] > best_corr:
                    best_corr, best_start = r_f[k], p
            if best_corr >= SYNC_THRESHOLD:
                final, final_corr = best_start, best_corr
                pe = min(best_start + PEAK_WINDOW, limit)
                if best_start + 1 <= pe:
                    r_p, _ = self._corr(best_start + 1, pe)
                    for k, p in enumerate(range(best_start + 1, pe + 1)):
                        if r_p[k] > final_corr:
                            final_corr, final = r_p[k], p
                return final
        self.resume = max(0, min(int(coarse[-1]) + COARSE_STEP, safe))
        return None

    def _trim(self):
        if len(self.buf) > TRIM_MAX:
            dropped = len(self.buf) - TRIM_KEEP
            self.buf = self.buf[dropped:]
            self.base += dropped
            self.resume = 0

    def _decode_after_lock(self, sync):
        """Legacy header/body handling after a lock at buffer index `sync`.

        Returns (status, message, end): status is "wait" (more samples needed),
        "header_failed" (drop to sync + L/2), "body_failed" or "delivered"
        (drop to end, the end of the body window).
        """
        cfg = self.cfg
        L = len(cfg.pre)
        base_start = sync + L
        if len(self.buf) < base_start + HEADER_SHIFT_MAX + cfg.header_samples:
            return "wait", None, None
        length = None
        h_end = None
        shifts = [0]
        for d in range(1, HEADER_SHIFT_MAX + 1):
            shifts += [-d, d]
        for s in shifts:
            hs = base_start + s
            he = hs + cfg.header_samples
            if hs < 0 or he > len(self.buf):
                continue
            length = parse_header(demodulate_bytes(self.buf[hs:he], cfg.table))
            if length is not None:
                h_end = he
                break
        if length is None:
            return "header_failed", None, sync + L // 2
        b_end = h_end + cfg.body_samples(length)
        if len(self.buf) < b_end:
            return "wait", None, None
        body = demodulate_bytes(self.buf[h_end:b_end], cfg.table)
        msg = check_body(body) if body is not None and len(body) == length else None
        return ("delivered" if msg is not None else "body_failed"), msg, b_end

    # -- public ----------------------------------------------------------
    def ingest(self, chunk):
        self.buf = np.concatenate([self.buf, np.asarray(chunk, dtype=np.float64)])
        out = []
        while True:
            sync = self._find_lock()
            if sync is None:
                self._attempt_open = False
                self._trim()
                break
            if not self._attempt_open:
                self.locks += 1
            status, msg, end = self._decode_after_lock(sync)
            self._attempt_open = status == "wait"
            if status == "wait":
                if sync > 0:
                    self._drop(sync)
                else:
                    self.resume = 0
                break
            if status == "header_failed":
                self._drop(end)
                continue
            self.header_ok += 1
            if status == "delivered":
                rec = (msg, self.base + sync, self.base + len(self.buf))
                self.deliveries.append(rec)
                out.append(rec)
            self._drop(end)
        return out


def _fft_valid_corr(seg, ref):
    n = len(seg) + len(ref)
    nfft = 1 << (n - 1).bit_length()
    r = np.fft.irfft(np.fft.rfft(seg, nfft) * np.conj(np.fft.rfft(ref, nfft)), nfft)
    return r[:len(seg) - len(ref) + 1]
