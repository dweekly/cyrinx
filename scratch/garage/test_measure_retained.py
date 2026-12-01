"""The C measurements against the Python references on retained real captures (replay evidence).

These are recordings made on 2026-11-10, -11 and -30 and kept in the garage archive
(`~/dev/cyrinx-artifacts/garage`, or $CYRINX_GARAGE_ARCHIVE). They are read, never copied
into the repository. Replaying them through the C core and through the Python references and
comparing the outputs field by field is retained-replay evidence that the port computes what
the references compute on real recordings; it is not new over-the-air evidence.

The tests skip, with the reason, only when the archive is absent. Run as a script to print the
per-field comparison table:

    CYRINX_MEASURE_PATH=... .venv/bin/python scratch/garage/test_measure_retained.py
"""

import glob
import os
import sys

import numpy as np
import pytest

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)
sys.path.insert(0, os.path.join(os.path.dirname(_HERE), "hw20k"))

import freqresp as F  # noqa: E402
import measure_c as M  # noqa: E402

ARCHIVE = os.environ.get("CYRINX_GARAGE_ARCHIVE", os.path.expanduser("~/dev/cyrinx-artifacts/garage"))
BANDS = [(300, 23000), (300, 1000), (1000, 2000), (2000, 4000), (4000, 8000), (8000, 12000),
         (12000, 16000), (16000, 20000), (20000, 23000)]


def _files(pattern):
    return sorted(glob.glob(os.path.join(ARCHIVE, pattern)))


def _require_archive():
    if not os.path.isdir(ARCHIVE) or not _files("crosscal-*.npz"):
        pytest.skip(f"retained-capture archive absent at {ARCHIVE}; set CYRINX_GARAGE_ARCHIVE")
    try:
        M.load()
    except FileNotFoundError as exc:
        pytest.skip(f"C measurement library not built: {exc}")


def sweep_links():
    """(name, capture, room tone) for every retained sweep recording with a room tone."""
    for path in _files("selfcal-*.npz"):
        z = np.load(path)
        yield os.path.basename(path)[:-4] + " mac self", z["capture"], z["room_tone"]
    for path in _files("crosscal-*.npz"):
        z = np.load(path)
        base = os.path.basename(path)[:-4]
        if "mac_to_phone_capture_all_mics" in z.files:
            for mic in range(z["mac_to_phone_capture_all_mics"].shape[1]):
                yield (f"{base} mac->phone mic{mic}", z["mac_to_phone_capture_all_mics"][:, mic],
                       z["mac_to_phone_tone_all_mics"][:, mic])
        else:
            yield f"{base} mac->phone", z["mac_to_phone_capture"], z["mac_to_phone_tone"]
        yield f"{base} phone->mac", z["phone_to_mac_capture"], z["phone_to_mac_tone"]


def _rel(a, b):
    return abs(a - b) / max(abs(b), 1e-300)


def passive_rows():
    """Passive measurement of every retained room tone, plus the channel comparison of every
    two-channel phone recording."""
    rows = []
    for name, _, tone in sweep_links():
        x = np.asarray(tone, np.float32).astype(np.float64)
        out = M.passive([x], BANDS)
        f, psd = F._welch(x, nfft=8192)
        w = np.hanning(8192)
        m = np.full(len(f), 2.0)
        m[0] = m[-1] = 1.0
        want = [float((m[(f >= lo) & (f <= hi)] * psd[(f >= lo) & (f <= hi)]).sum() / (8192 * (w ** 2).sum()))
                for lo, hi in BANDS]
        c = out.channels[0]
        rows.append({"recording": name + " room tone", "validity": c.validity, "rms_dbfs": c.rms_dbfs,
                     "rms_rel": _rel(c.rms, float(np.sqrt(np.mean(x ** 2)))),
                     "band_power_max_rel": max(_rel(c.band_power[i], want[i]) for i in range(len(BANDS))),
                     "band_power_db": [round(c.band_power_db[i], 2) for i in range(len(BANDS))]})
    return rows


def pair_rows():
    rows = []
    sources = [(p, "phone#0") for p in _files("rangefind-*20261130*.npz")]
    sources += [(p, "phone") for p in _files("speakermatrix-*.npz")]
    sources += [(p, "mac_to_phone_tone_all_mics") for p in _files("crosscal-*.npz")]
    for path, key in sources:
        z = np.load(path)
        if key not in z.files:
            continue
        both = np.asarray(z[key], np.float32)
        out = M.passive([both[:, 0], both[:, 1]], [(300, 23000)])
        p = out.pair
        a, b = both[:, 0].astype(np.float64), both[:, 1].astype(np.float64)
        a, b = a - a.mean(), b - b.mean()
        rows.append({"recording": f"{os.path.basename(path)[:-4]} [{key}]", "duplication": p.duplication,
                     "zero_lag_correlation": p.zero_lag_correlation,
                     "numpy_correlation": float(np.dot(a, b) / np.sqrt(np.dot(a, a) * np.dot(b, b))),
                     "best_lag": p.best_lag, "residual_fraction": p.residual_fraction,
                     "differing_samples": int(p.differing_samples)})
    return rows


def test_retained_room_tones_match_the_python_spectrum():
    _require_archive()
    rows = passive_rows()
    measured = [r for r in rows if r["validity"] == M.VALID]
    assert len(measured) >= 10
    for row in measured:
        assert row["rms_rel"] < 1e-9 and row["band_power_max_rel"] < 1e-9, row
    # The all-zero room tone of the after-level-drop phone->Mac link is refused, not measured.
    assert all(r["validity"] in (M.VALID, M.INVALID_SILENT) for r in rows)


def test_retained_phone_channels_are_classified():
    """The Moto G's two channels carry one microphone; the Pixel 7a's are two microphones."""
    _require_archive()
    rows = {r["recording"]: r for r in pair_rows()}
    moto = [r for k, r in rows.items() if k.startswith("rangefind-moto")]
    pixel = [r for k, r in rows.items() if not k.startswith("rangefind-moto")]
    assert moto and pixel
    for row in moto:
        assert row["duplication"] == M.CHANNELS_DUPLICATE, row
    for row in pixel:
        assert row["duplication"] == M.CHANNELS_DISTINCT, row
    for row in rows.values():
        assert row["zero_lag_correlation"] == pytest.approx(row["numpy_correlation"], abs=1e-9)


def _show(title, rows):
    print(f"\n## {title}\n")
    if not rows:
        print("(none)")
        return
    keys = list(dict.fromkeys(k for r in rows for k in r))
    print("| " + " | ".join(keys) + " |")
    print("|" + "---|" * len(keys))
    for r in rows:
        cells = []
        for k in keys:
            v = r.get(k, "")
            cells.append(f"{v:.3g}" if isinstance(v, float) else str(v))
        print("| " + " | ".join(cells) + " |")


if __name__ == "__main__":
    _show("Room tone, C against freqresp._welch", passive_rows())
    _show("Channel comparison", pair_rows())
