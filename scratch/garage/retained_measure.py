"""The C measurements against the Python references on retained real captures (replay evidence).

These are recordings made on 2026-11-10, -11 and -30 and kept in the garage archive. They are
read, never copied into the repository. Replaying them through the C core and through the
Python references and comparing the outputs field by field is retained-replay evidence that the
port computes what the references compute on real recordings; it is not new over-the-air
evidence.

This is a separate tier from the checkout-only research suites: its name does not match
pytest's test_*.py pattern, so `./scripts/test-research.sh` runs it only when asked with
`--retained`, and then it fails, rather than skips, if the archive is missing. The archive is
$CYRINX_GARAGE_ARCHIVE, else $CYRINX_GARAGE_ARTIFACTS (where retain.py writes), else
~/dev/cyrinx-artifacts/garage. Run as a script to print the per-recording table:

    CYRINX_MEASURE_PATH=... .venv/bin/python scratch/garage/retained_measure.py
"""

import glob
import json
import os
import sys

import numpy as np
import pytest

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)
sys.path.insert(0, os.path.join(os.path.dirname(_HERE), "hw20k"))

import acquire  # noqa: E402
import band_spread as B  # noqa: E402
import delay_spread as ds  # noqa: E402
import freqresp as F  # noqa: E402
import measure_c as M  # noqa: E402
import retain  # noqa: E402

ARCHIVE = os.path.expanduser(os.environ.get("CYRINX_GARAGE_ARCHIVE") or os.environ.get(retain.ENV_VAR)
                             or retain.DEFAULT_DIR)
BANDS = [(300, 23000), (300, 1000), (1000, 2000), (2000, 4000), (4000, 8000), (8000, 12000),
         (12000, 16000), (16000, 20000), (20000, 23000)]
CLIP = 0.99
HORIZON_MS = 500.0
SUPPORT = {M.SUPPORT_OK: acquire.SUPPORT_OK,
           M.SUPPORT_RECORDING_ENDED_EARLY: acquire.SUPPORT_RECORDING_ENDED_EARLY}


def _files(pattern):
    return sorted(glob.glob(os.path.join(ARCHIVE, pattern)))


@pytest.fixture(scope="module", autouse=True)
def _require_archive():
    """This tier is run on request; a missing archive or library is a failure, not a skip."""
    assert os.path.isdir(ARCHIVE) and _files("crosscal-*.npz"), f"retained-capture archive absent at {ARCHIVE}"
    M.load()


def _expected_validity(x):
    """The state the recording itself calls for, derived from the PCM, not from the C result."""
    if not np.all(np.isfinite(x)):
        return M.INVALID_NONFINITE
    if len(x) < 8192:
        return M.INVALID_TOO_SHORT
    if not np.any(x):
        return M.INVALID_SILENT
    if np.any(np.abs(x) >= CLIP):
        return M.INVALID_CLIPPED
    return M.VALID


def _sweep_amp(path):
    """The sweep amplitude the recording was made at, from its companion JSON."""
    with open(path[:-4] + ".json") as fh:
        return float(json.load(fh)["sweep_amp"])


def sweep_links():
    """(name, capture, room tone, sweep amplitude) for every retained sweep recording with a room tone."""
    for path in _files("selfcal-*.npz"):
        z = np.load(path)
        yield os.path.basename(path)[:-4] + " mac self", z["capture"], z["room_tone"], _sweep_amp(path)
    for path in _files("crosscal-*.npz"):
        z = np.load(path)
        base, amp = os.path.basename(path)[:-4], _sweep_amp(path)
        if "mac_to_phone_capture_all_mics" in z.files:
            for mic in range(z["mac_to_phone_capture_all_mics"].shape[1]):
                yield (f"{base} mac->phone mic{mic}", z["mac_to_phone_capture_all_mics"][:, mic],
                       z["mac_to_phone_tone_all_mics"][:, mic], amp)
        else:
            yield f"{base} mac->phone", z["mac_to_phone_capture"], z["mac_to_phone_tone"], amp
        yield f"{base} phone->mac", z["phone_to_mac_capture"], z["phone_to_mac_tone"], amp


def _rel(a, b):
    return abs(a - b) / max(abs(b), 1e-300)


def _expected_sweep_validity(x, min_len):
    """The state a sweep recording or room tone calls for, from its own samples."""
    if not np.all(np.isfinite(x)):
        return M.INVALID_NONFINITE
    if not np.any(x):
        return M.INVALID_SILENT
    if np.all(x == x[0]):
        return M.INVALID_NO_VARIATION
    if np.any(np.abs(x) >= CLIP):
        return M.INVALID_CLIPPED
    if len(x) < min_len:
        return M.INVALID_TOO_SHORT
    return M.VALID


def ir_rows():
    """One row per link: the C impulse response and noise floor against acquire/delay_spread."""
    rows, sounders, inverses = [], {}, {}
    for name, capture, tone, amp in sweep_links():
        if amp not in sounders:
            sounders[amp], inverses[amp] = M.Sounder(amp), F.make_ess(amp=amp)[1]
        sounder, inv = sounders[amp], inverses[amp]
        cap = np.asarray(capture, np.float32).astype(np.float64)
        ton = np.asarray(tone, np.float32).astype(np.float64)
        out, ir = sounder.impulse_response(cap, ton, horizon_samples=int(HORIZON_MS * 48), pre_tap_samples=240)
        row = {"link": name, "sweep_amp": amp, "c_validity": out.validity,
               "c_noise_validity": out.noise_validity,
               "expected_validity": _expected_sweep_validity(cap, len(inv)),
               "expected_noise_validity": _expected_sweep_validity(ton, len(inv) + 1)}
        if row["expected_noise_validity"] == M.VALID:
            noise = ds.NoiseReference.from_pcm(ton, inv, F.SR)
            row.update(noise_power_c=out.noise_power, noise_power_py=noise.power,
                       noise_power_rel=_rel(out.noise_power, noise.power))
        if row["expected_validity"] != M.VALID:
            rows.append(row)
            continue
        ref = acquire.deconvolve(cap, inv, F.SR, horizon_ms=HORIZON_MS)
        row.update(
            peak_offset_c=int(out.peak_offset), peak_offset_py=int(ref.peak_idx),
            ir_length_c=int(out.ir_length), ir_length_py=len(ref.ir),
            support_c=SUPPORT[out.support], support_py=ref.support,
            ir_max_abs_diff_rel=float(np.max(np.abs(ir - ref.ir)) / np.max(np.abs(ref.ir)))
            if len(ir) == len(ref.ir) else None,
            peak_to_noise_db_c=out.peak_to_noise_db)
        rows.append(row)
    return rows


def passive_rows():
    """Passive measurement of every retained room tone against freqresp._welch."""
    rows = []
    for name, _, tone, _ in sweep_links():
        x = np.asarray(tone, np.float32).astype(np.float64)
        out = M.passive([x], BANDS, clip_threshold=CLIP)
        c = out.channels[0]
        row = {"recording": name + " room tone", "expected": _expected_validity(x), "validity": c.validity}
        if row["expected"] == M.VALID:
            f, psd = F._welch(x, nfft=8192)
            w = np.hanning(8192)
            m = np.full(len(f), 2.0)
            m[0] = m[-1] = 1.0
            want = [float((m[(f >= lo) & (f <= hi)] * psd[(f >= lo) & (f <= hi)]).sum() / (8192 * (w ** 2).sum()))
                    for lo, hi in BANDS]
            row.update(rms_dbfs=c.rms_dbfs, rms_rel=_rel(c.rms, float(np.sqrt(np.mean(x ** 2)))),
                       band_power_max_rel=max(_rel(c.band_power[i], want[i]) for i in range(len(BANDS))),
                       band_power_db=[round(c.band_power_db[i], 2) for i in range(len(BANDS))])
        rows.append(row)
    return rows


def two_channel_recordings():
    """(name, phone, (frames, 2) array) for every two-channel phone recording in the archive."""
    for path in _files("rangefind-*.npz"):
        z = np.load(path)
        for key in sorted(k for k in z.files if k.startswith("phone#")):
            yield f"{os.path.basename(path)[:-4]} [{key}]", z[key]
    for path in _files("speakermatrix-*.npz"):
        yield f"{os.path.basename(path)[:-4]} [phone]", np.load(path)["phone"]
    for path in _files("crosscal-*.npz"):
        z = np.load(path)
        for key in ("mac_to_phone_capture_all_mics", "mac_to_phone_tone_all_mics"):
            if key in z.files:
                yield f"{os.path.basename(path)[:-4]} [{key}]", z[key]


def pair_rows():
    rows = []
    for name, both in two_channel_recordings():
        both = np.asarray(both, np.float32)
        out = M.passive([both[:, 0], both[:, 1]], [(300, 23000)], clip_threshold=CLIP)
        p = out.pair
        a, b = both[:, 0].astype(np.float64), both[:, 1].astype(np.float64)
        da, db = a - a.mean(), b - b.mean()
        rows.append({"recording": name, "duplication": p.duplication, "validity": p.validity,
                     "zero_lag_correlation": p.zero_lag_correlation,
                     "numpy_correlation": float(np.dot(da, db) / np.sqrt(np.dot(da, da) * np.dot(db, db))),
                     "best_lag": p.best_lag, "residual_fraction": p.residual_fraction,
                     "differing_samples": int(p.differing_samples),
                     "numpy_differing_samples": int(np.count_nonzero(a != b))})
    return rows


def test_retained_impulse_responses_match_the_python_reference():
    rows = ir_rows()
    assert len(rows) >= 15
    for row in rows:
        # Each validity follows from its own recording's samples, never from the C result.
        assert row["c_validity"] == row["expected_validity"], row
        assert row["c_noise_validity"] == row["expected_noise_validity"], row
        if row["expected_noise_validity"] == M.VALID:
            assert row["noise_power_rel"] < 1e-9, row
        if row["expected_validity"] == M.VALID:
            assert row["peak_offset_c"] == row["peak_offset_py"], row
            assert row["ir_length_c"] == row["ir_length_py"], row
            assert row["support_c"] == row["support_py"], row
            assert row["ir_max_abs_diff_rel"] < 1e-9, row
    # The archive as of 2026-12-01: one link (2026-11-10 after-level-drop, phone->Mac) recorded
    # all zeros, capture and room tone; every other capture and tone is measurable.
    refused = [r["link"] for r in rows if r["expected_validity"] != M.VALID]
    assert refused == [l for l in refused if "after-level-drop" in l and "phone->mac" in l] and len(refused) == 1


def test_retained_room_tones_match_the_python_spectrum():
    rows = passive_rows()
    assert len(rows) >= 15
    for row in rows:
        assert row["validity"] == row["expected"], row
        if row["expected"] == M.VALID:
            assert row["rms_rel"] < 1e-9 and row["band_power_max_rel"] < 1e-9, row
    # One retained room tone is all zeros (2026-11-10 after-level-drop, phone->Mac).
    assert sum(r["expected"] == M.INVALID_SILENT for r in rows) == 1


def test_retained_phone_channels_are_classified():
    """The Moto G's two channels carry one microphone; the Pixel 7a's are two microphones."""
    rows = pair_rows()
    moto = [r for r in rows if r["recording"].startswith("rangefind-moto")]
    pixel = [r for r in rows if not r["recording"].startswith("rangefind-moto")]
    assert len(moto) == 3 and len(pixel) >= 20
    for row in moto:
        assert row["duplication"] == M.CHANNELS_DUPLICATE, row
    for row in pixel:
        assert row["duplication"] == M.CHANNELS_DISTINCT, row
    for row in rows:
        assert row["validity"] == M.VALID, row
        assert row["zero_lag_correlation"] == pytest.approx(row["numpy_correlation"], abs=1e-9)
        assert row["differing_samples"] == row["numpy_differing_samples"]


STATUS = {ds.OK: M.VALID, ds.NOISE_LIMITED: M.NOISE_LIMITED, ds.WINDOW_LIMITED: M.WINDOW_LIMITED,
          ds.UNRESOLVED_AT_HORIZON: M.UNRESOLVED_AT_HORIZON, ds.UNSUPPORTED_FIT: M.UNSUPPORTED_FIT}
# band_spread.py's guards in ms, as the sample counts its guard_ratio_db truncates them to.
BAND_SPREAD_GUARDS = [int(g * 1e-3 * F.SR) for g in B.GUARDS_MS]
BAND_LINKS = 3  # band_spread on every link takes about a minute each; the first of each kind is compared
POLICY_THRESHOLDS = (0.01, 0.1)


def _c_response(sounder, cap, ton, band=None):
    out, ir = sounder.impulse_response(cap, ton, horizon_samples=int(HORIZON_MS * 48), pre_tap_samples=240,
                                       band=band)
    support = out.support
    return out, ir[out.peak_offset:], support


def decay_rows():
    """Delay spread, guard energy and the guard policy on every measurable link, C against Python."""
    rows, sounders = [], {}
    for name, capture, tone, amp in sweep_links():
        if amp not in sounders:
            sounders[amp] = (M.Sounder(amp), F.make_ess(amp=amp)[1])
        sounder, inv = sounders[amp]
        cap = np.asarray(capture, np.float32).astype(np.float64)
        ton = np.asarray(tone, np.float32).astype(np.float64)
        if not np.any(cap):
            continue
        out, tail, support = _c_response(sounder, cap, ton)
        if out.validity != M.VALID or out.noise_validity != M.VALID:
            # No response or no noise floor: nothing to read, and zero noise is not a measurement.
            rows.append({"link": name, "refused": (out.validity, out.noise_validity)})
            continue
        c = M.delay_spread(tail, out.noise_power, support, out.horizon_ms)
        ref = ds.measure(acquire.deconvolve(cap, inv, F.SR, horizon_ms=HORIZON_MS),
                         ds.NoiseReference.from_pcm(ton, inv, F.SR))
        row = {"link": name, "status_c": c.validity, "status_py": STATUS.get(ref.status, ref.status),
               "truncated_c": bool(c.truncated), "truncated_py": ref.truncated}
        worst = 0.0
        for i, db in enumerate(ds.THRESHOLDS_DB):
            r, cr = ref.at(db), c.readings[i]
            row[f"{int(db)}dB_c"] = round(cr.ms, 3) if cr.validity == M.VALID else f"state {cr.validity}"
            row[f"{int(db)}dB_py"] = round(r.ms, 3) if r.usable else r.status
            row[f"{int(db)}dB_state_match"] = cr.validity == STATUS.get(r.status)
            if r.usable and cr.validity == M.VALID:
                worst = max(worst, abs(cr.ms - r.ms), abs(cr.ms_low - r.ms_interval[0]),
                            abs(cr.ms_high - r.ms_interval[1]))
        row["max_ms_diff"] = worst
        energies = M.guard_energy(tail, out.noise_power, BAND_SPREAD_GUARDS)
        ser_diff = 0.0
        for g_ms, e in zip(B.GUARDS_MS, energies):
            want = B.guard_ratio_db(tail, out.noise_power, g_ms, F.SR)
            row[f"ser_{g_ms:g}ms"] = round(e.signal_to_echo_db, 2) if e.ser_validity == M.VALID else None
            if want is not None and e.ser_validity == M.VALID:
                ser_diff = max(ser_diff, abs(e.signal_to_echo_db - want))
            elif (want is None) != (e.ser_validity != M.VALID):
                ser_diff = float("inf")
        row["ser_max_db_diff"] = ser_diff
        default = M.guard_energy(tail, out.noise_power, M.DEFAULT_GUARDS)
        for g, e in zip(M.DEFAULT_GUARDS, default):
            row[f"late_{g}"] = round(e.late_fraction, 4) if e.validity == M.VALID else f"state {e.validity}"
        for t in POLICY_THRESHOLDS:
            p = M.guard_policy(default, support, t)
            row[f"guard@{t:g}"] = p.guard_samples if p.decision == M.GUARD_RECOMMENDED else f"decision {p.decision}"
        rows.append(row)
    return rows


def band_rows():
    """Per-band signal-to-noise, delay spread and signal-to-echo, C against band_spread.analyse."""
    rows, seen, sounders = [], set(), {}
    for name, capture, tone, amp in sweep_links():
        if amp not in sounders:
            sounders[amp] = (M.Sounder(amp), F.make_ess(amp=amp)[1])
        sounder, inv = sounders[amp]
        kind = name.split(" ", 1)[1].split(" mic")[0]
        cap = np.asarray(capture, np.float32).astype(np.float64)
        ton = np.asarray(tone, np.float32).astype(np.float64)
        if kind in seen or not np.any(cap) or len(seen) >= BAND_LINKS:
            continue
        seen.add(kind)
        for ref in B.analyse(cap, ton, inv, F.SR):
            lo, hi = ref["band_hz"]
            out, tail, support = _c_response(sounder, cap, ton, band=(lo, hi))
            assert out.validity == M.VALID and out.noise_validity == M.VALID, (name, lo, hi)
            c = M.delay_spread(tail, out.noise_power, support, out.horizon_ms)
            energies = M.guard_energy(tail, out.noise_power, BAND_SPREAD_GUARDS)
            row = {"link": name, "band_hz": f"{lo}-{hi}", "snr_db_c": round(out.peak_to_noise_db, 2),
                   "snr_db_py": round(ref["ir_peak_to_noise_db"], 2),
                   "snr_diff_db": abs(out.peak_to_noise_db - ref["ir_peak_to_noise_db"])}
            spread_diff, ser_diff, states_match = 0.0, 0.0, True
            for i, db in enumerate(ds.THRESHOLDS_DB):
                want = ref["spread_ms"][f"{int(db)}dB"]
                got = c.readings[i]
                if (want is None) != (got.validity != M.VALID):
                    states_match = False
                elif want is not None:
                    spread_diff = max(spread_diff, abs(got.ms - want))
            for g_ms, e in zip(B.GUARDS_MS, energies):
                want = ref["guard_ratio_db"][f"{g_ms:g}ms"]
                if (want is None) != (e.ser_validity != M.VALID):
                    states_match = False
                elif want is not None:
                    ser_diff = max(ser_diff, abs(e.signal_to_echo_db - want))
            row.update(spread_max_ms_diff=spread_diff, ser_max_db_diff=ser_diff, states_match=states_match,
                       spread_20db_c=round(c.readings[2].ms, 1) if c.readings[2].validity == M.VALID else None,
                       ser_16ms_c=round(energies[0].signal_to_echo_db, 2) if energies[0].ser_validity == M.VALID
                       else None)
            rows.append(row)
    return rows


def test_retained_delay_spread_matches_the_python_readout():
    rows = decay_rows()
    assert len(rows) >= 15
    assert not [r for r in rows if "refused" in r]  # every non-silent retained link has a response and a floor
    for row in rows:
        assert row["status_c"] == row["status_py"], row
        assert row["truncated_c"] == row["truncated_py"], row
        for db in (-10, -15, -20):
            assert row[f"{db}dB_state_match"], row
        assert row["max_ms_diff"] < 1e-6, row
        assert row["ser_max_db_diff"] < 1e-6, row


def test_retained_bands_match_band_spread():
    rows = band_rows()
    assert len(rows) == BAND_LINKS * len(B.BANDS_HZ)
    for row in rows:
        # The C core masks in the deconvolution's frequency domain, band_spread at the recording's
        # own length; measured on these links the difference is at most a few hundredths.
        assert row["states_match"], row
        assert row["snr_diff_db"] < 0.1, row
        assert row["spread_max_ms_diff"] < 0.5, row
        assert row["ser_max_db_diff"] < 0.1, row


def range_rows():
    """Two-way range per run and phone microphone, C against rangefind.estimate."""
    import rangefind as Rf
    from test_measure_range_parity import c_range, py_lists

    rows = []
    for path in _files("rangefind-*.npz"):
        z = np.load(path)
        with open(path[:-4] + ".json") as fh:
            temp_c = float(json.load(fh)["temp_c"])
        runs = sorted(int(k.split("#")[1]) for k in z.files if k.startswith("mac#"))
        for run in runs:
            mac = np.asarray(z[f"mac#{run}"], np.float64)
            phone = np.asarray(z[f"phone#{run}"], np.float64)
            for mic in range(phone.shape[1]):
                want, detail = Rf.estimate(mac, phone[:, mic], temp_c)
                got, lists = c_range(mac, phone[:, mic], temp_c)
                python = py_lists(mac, phone[:, mic])
                list_diff = max((float(np.max(np.abs(c - p), initial=0.0)) if len(c) == len(p) else float("inf"))
                                for c, p in zip(lists, python))
                rows.append({"recording": f"{os.path.basename(path)[:-4]} run {run} mic {mic}",
                             "distance_m_c": None if got is None or got.validity != M.VALID else got.distance_m,
                             "distance_m_py": want, "pairs_c": 0 if got is None else got.pairs,
                             "pairs_py": detail["pairs"],
                             "spread_m_c": None if got is None else round(got.spread_m, 4),
                             "spread_m_py": detail.get("spread_m"), "arrival_lists_max_diff": list_diff})
    return rows


# The two 2026-11-30 downlink ladder recordings, Mac to each phone, and their six cells.
CLOCK_RECORDINGS = ("ladder-moto-20cm-20261130-down-20261130T230508", "ladder-pixel-63cm-20261130-down-20261130T230901")
CLOCK_CELLS = ("qpsk-full-g85", "16qam-full-g85", "16qam-full-g171", "64qam-full-g171", "qpsk-full-g43",
               "qpsk-full-g64")


def clock_rows():
    """Clock offset of each 2026-11-30 ladder capture, C against the research decoder's estimate."""
    import clib
    import clock_offset

    rows = []
    for stem in CLOCK_RECORDINGS:
        path = os.path.join(ARCHIVE, stem + ".npz")
        z = np.load(path)
        with open(path[:-4] + ".jsonl") as fh:
            cells = [json.loads(line) for line in fh if line.strip()]
        assert sorted(row["name"] for row in cells) == sorted(CLOCK_CELLS), stem
        for row in cells:
            assert row["name"] in z.files, (stem, row["name"])
            cfg = clib.make_cfg(bits_per_bin=row["bits_per_bin"], rate=row["rate"], n_sym=row["n_sym"],
                                f_lo=row["f_lo"], f_hi=row["f_hi"], nfft=row["nfft"], cp=row["cp"], amp=row["amp"],
                                pilot_every=row["pilot_every"])
            rx = np.asarray(z[row["name"]], np.float32)
            got = M.clock_offset_config(cfg, rx)
            research = clock_offset.decode(cfg, rx)
            rows.append({"recording": f"{os.path.basename(path)[:-4]} {row['name']}", "validity": got.validity,
                         "ppm_c": round(got.ppm, 4), "coherence_c": round(got.coherence, 3),
                         "effective_bin_fraction_c": round(got.effective_bin_fraction, 3),
                         "ppm_research": None if research is None else round(research["ppm"], 4),
                         "ppm_ladder_frames": (row.get("blind") or {}).get("ppm")})
    return rows


def test_retained_ranges_match_rangefind():
    rows = range_rows()
    assert len(rows) >= 24
    for row in rows:
        if row["distance_m_py"] is None:
            assert row["distance_m_c"] is None, row
            continue
        assert row["arrival_lists_max_diff"] < 1e-6, row
        assert row["pairs_c"] == row["pairs_py"], row
        assert row["distance_m_c"] == pytest.approx(row["distance_m_py"], abs=1e-9), row


def test_retained_clock_offsets_match_the_research_decoder():
    rows = clock_rows()
    assert len(rows) == len(CLOCK_RECORDINGS) * len(CLOCK_CELLS)
    for row in rows:
        if row["ppm_research"] is None:
            assert row["validity"] == M.NOT_APPLICABLE, row
            continue
        assert row["validity"] == M.VALID, row
        assert row["ppm_c"] == pytest.approx(row["ppm_research"], abs=1e-3), row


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
    _show("Two-way range, C against rangefind.estimate", range_rows())
    _show("Clock offset, C against the research decoder", clock_rows())
    _show("Delay spread, guard energy and policy, C against delay_spread / band_spread", decay_rows())
    _show("Bands, C against band_spread.analyse", band_rows())
    _show("Impulse response and noise floor, C against acquire.deconvolve / NoiseReference", ir_rows())
    _show("Room tone, C against freqresp._welch", passive_rows())
    _show("Channel comparison", pair_rows())
