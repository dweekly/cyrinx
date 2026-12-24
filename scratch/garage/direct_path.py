#!/usr/bin/env python3
"""How strong is the direct sound against the strongest reflection, per ordered device pair?

Method, fixed before any scored run: docs/research/direct-path-ranging-2026-12-23.md.

One run: both phones make one continuous recording each. Inside it the Mac and the two phones play the
same seven sweeps once, each in its own 5-second slot, and the Mac also plays a timing probe before
the first slot and after the last, plus one sweep from each of its speakers alone. So one run holds
four ordered pairs, each phone's recording of itself and the phones' two-way distance. The Mac only
plays: its microphone could not be opened from the session that ran this.

  direct_path.py plan  --out plan.json [--seed N] [--repeats 10]
  direct_path.py record --plan plan.json --dir DIRECTORY
  direct_path.py score DIRECTORY
"""
import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import time

import numpy as np
from scipy.signal import hilbert

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(HERE))
import harness  # noqa: E402
import pair_matrix as pm  # noqa: E402
import rangefind  # noqa: E402

SR = 48000
PHONES = ("pixel", "moto")
DEVICES = ("mac",) + PHONES
BANDS = {"frame": (2000.0, 16000.0), "down": (16000.0, 2000.0), "wide": (300.0, 18000.0), "low": (300.0, 5000.0)}
CELLS = [("frame", 4096), ("frame", 16384), ("wide", 4096), ("wide", 16384), ("low", 4096), ("low", 16384),
         ("down", 4096)]          # `down` is the frame sweep reversed: a control for harmonic distortion
PROBE = ("frame", 4096)
AMP = 0.5                         # the desk profiles' amplitude
GAP = int(0.250 * SR)
SLOT0, SLOT = 0.5, 5.0            # seconds from phone play start
TX_SECONDS = 14.5
PROBE_AT = (-1.2, 15.9)           # Mac timing probes, seconds from phone play start
SOLO_AT = {"left": 15.2, "right": 15.55}
PRE_MS, POST_MS = 5000, 3500
VOLUMES = {"found": {"pixel": 25, "moto": 15}, "lower": {"pixel": 13, "moto": 8}}
SELF_M = 0.02                     # assumed phone speaker to own microphone, as rangefind.py
C = rangefind.speed_of_sound(20.0)  # assumed temperature
LOOKBACK = int(0.030 * SR)
FRACTIONS = (0.05, 0.10, 0.20)
FLOOR_NOISE = 6.0
MAIN_LOBE = {"frame": 12, "down": 12, "wide": 10, "low": 35}   # samples
MIN_SNR_DB = 26.0                 # below this the 0.05 threshold is under the noise test
GUARDS = {"p11_p12": 4096, "p14": 8192}
LATE = 7                          # samples, 5 cm: a rule this much later than the first arrival is late
GROSS = int(0.0015 * SR)          # 1.5 ms, about 50 cm: it took a reflection, not the early group
EARLY, ECHO = int(0.001 * SR), int(0.002 * SR)   # early group: 1 ms from the first arrival; echoes: after 2 ms
MICS = {"pixel": (0, 1), "moto": (0,)}   # the Moto delivers one microphone on both channels


def chirp(cell):
    """The codec's cyrinx_make_chirp: linear, 128-sample raised-cosine ramps."""
    band, n = cell
    f0, f1 = BANDS[band]
    t = np.arange(n) / SR
    w = np.sin(2 * np.pi * (f0 * t + 0.5 * (f1 - f0) * t * t / (n / SR)))
    ramp = 0.5 - 0.5 * np.cos(np.pi * np.arange(128) / 128)
    w[:128] *= ramp
    w[-128:] *= ramp[::-1]
    return w


def items(spec, tx):
    """Everything one device plays: (tag, cell, seconds from phone play start, output channels)."""
    out, at = [], SLOT0 + SLOT * spec["tx_order"].index(tx)
    start = int(at * SR)
    for c in spec["cell_order"]:
        c = tuple(c)
        out.append((f"{c[0]}/{c[1]}", c, start, (1, 1)))
        start += c[1] + GAP
    if tx == "mac":
        out.append(("probe0", PROBE, int(PROBE_AT[0] * SR), (1, 1)))
        out.append(("left", PROBE, int(SOLO_AT["left"] * SR), (1, 0)))
        out.append(("right", PROBE, int(SOLO_AT["right"] * SR), (0, 1)))
        out.append(("probe1", PROBE, int(PROBE_AT[1] * SR), (1, 1)))
    return sorted(out, key=lambda i: i[2])


def wave(spec, tx, zero, total):
    """Stereo signal of `total` samples whose sample 0 is `zero` samples from phone play start."""
    out = np.zeros((total, 2), np.float32)
    for _, cell, at, ch in items(spec, tx):
        w = chirp(cell) * AMP
        for k in (0, 1):
            if ch[k]:
                out[at - zero:at - zero + len(w), k] = w
    return out


# ---------------- record ----------------

def phone_volumes():
    out = {}
    for p in PHONES:
        r = pm.adb(pm.SERIALS[p], "shell", "cmd", "audio", "get-stream-volume", "3").stdout
        out[p] = int(re.search(r"-> (\d+)", r).group(1))
    return out


def set_phone_volumes(level):
    for p in PHONES:
        pm.adb(pm.SERIALS[p], "shell", "cmd", "audio", "set-volume", "3", str(VOLUMES[level][p]))
    got = phone_volumes()
    if got != VOLUMES[level]:
        raise RuntimeError(f"phone volume not realized: wanted {VOLUMES[level]}, read {got}")
    return got


def one_run(folder, spec):
    from cold_start import wait_for_load
    folder.mkdir(parents=True, exist_ok=False)
    facts = {"spec": spec, "load_gate": wait_for_load(), "started": time.time()}
    begins, errors, lines, frames = {}, [], {}, {}
    ready = {p: threading.Event() for p in PHONES}
    together = threading.Barrier(2)

    def phone(p):
        serial = pm.SERIALS[p]
        name = f"dp-{p}-{time.time_ns()}.pcm"
        try:
            pcm = (wave(spec, p, 0, int(TX_SECONDS * SR)) * 32767).astype("<i2")
            local = folder / f"tx-{p}.pcm"
            pcm.tofile(local)
            remote = f"/data/local/tmp/{name}"
            if pm.adb(serial, "push", str(local), remote).returncode != 0:
                raise RuntimeError("push failed")
            local.unlink()        # rebuilt exactly from the plan; its hash is kept
            facts[f"tx_sha256_{p}"] = hashlib.sha256(pcm.tobytes()).hexdigest()
            pm.prepare(serial)
            together.wait(30)
            pm.am(serial, name, "playrec_pcm", path=remote, out_name=name, sample_rate_hz=SR,
                  input_channels=2, output_channels=2, pre_roll_ms=PRE_MS, post_roll_ms=POST_MS,
                  source="unprocessed")
            begin = pm.logline(serial, name, "playrec_pcm begin:", 15)
            begins[p] = time.time()
            ready[p].set()
            lines[p] = [begin, pm.logline(serial, name, "playrec_pcm done:", TX_SECONDS + 40)]
            lines[p] += [ln for ln in pm.adb(serial, "logcat", "-d", "-s", harness.TAG).stdout.splitlines()
                         if f"request={name} " in ln and ("timing" in ln or "phase=start" in ln)]
            pm.pull(serial, name, folder / f"rx-{p}.pcm")
            frames[p] = (folder / f"rx-{p}.pcm").stat().st_size // 4
            want = int((PRE_MS + POST_MS) * SR / 1000) + int(TX_SECONDS * SR)
            if frames[p] != want:
                raise RuntimeError(f"recording has {frames[p]} frames, expected {want}")
            pm.adb(serial, "shell", "rm", "-f", remote)
            pm.adb(serial, "shell", "run-as", harness.PKG, "rm", "-f", f"files/{name}")
        except Exception as e:  # noqa: BLE001  (a failed end is a counted, recorded failure)
            errors.append(f"{p}: {type(e).__name__}: {e}")
            ready[p].set()

    threads = [threading.Thread(target=phone, args=(p,)) for p in PHONES]
    for t in threads:
        t.start()
    for p in PHONES:
        ready[p].wait(40)
    if len(begins) == 2 and not errors:
        # `begins` is late by at most one 0.5 s log poll; the slots leave about 1.9 s between blocks.
        t0 = float(np.mean(list(begins.values()))) - 0.25 + PRE_MS / 1000
        now = time.time()
        zero = int((now + 0.25 - t0) * SR)
        w = wave(spec, "mac", zero, int((PROBE_AT[1] + 0.3) * SR) - zero)
        facts.update(mac_play_host=now, mac_zero=zero, mac_tx_sha256=hashlib.sha256(w.tobytes()).hexdigest())
        try:
            harness.mac_play(w, block=True)
        except Exception as e:  # noqa: BLE001
            errors.append(f"mac: {type(e).__name__}: {e}")
    for t in threads:
        t.join()
    facts.update(errors=errors, phone_begin_host=begins, phone_log=lines, frames=frames,
                 load_end=os.getloadavg()[0], ended=time.time())
    return facts


def provenance():
    def out(*c):
        return subprocess.run(c, capture_output=True, text=True).stdout.strip()
    f = {"revision": out("git", "-C", str(ROOT), "rev-parse", "HEAD"),
         "tree_dirty": out("git", "-C", str(ROOT), "status", "--porcelain"),
         "script_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
         "python": sys.version.split()[0], "macos": out("sw_vers", "-productVersion"),
         "placement": "as left since 2026-11-30 as far as anyone knows; not inspected today"}
    for p, s in pm.SERIALS.items():
        path = pm.adb(s, "shell", "pm", "path", harness.PKG).stdout.strip().removeprefix("package:")
        f[p] = {"serial": s, "apk_sha256": pm.adb(s, "shell", "sha256sum", path).stdout.split()[0],
                "build": pm.adb(s, "shell", "getprop", "ro.build.fingerprint").stdout.strip(),
                "battery_temperature_c": int(re.search(r"temperature: (\d+)", pm.adb(
                    s, "shell", "dumpsys", "battery").stdout).group(1)) / 10}
    return f


def record(args):
    plan = json.loads(Path(args.plan).read_text())
    base = Path(args.dir)
    base.mkdir(parents=True, exist_ok=False)
    with harness.exclusive_android_audio_lock("direct-path ranging"):
        before = phone_volumes()
        if before != VOLUMES["found"]:
            raise SystemExit(f"phone volumes are not the ones the method names as found: {before}")
        # The Mac's volume is read, never set: the shared-simulator guard on this Mac forbids it.
        session = {"plan": plan, "phone_volumes_before": before, "mac_output_before": harness.mac_get_output_state(),
                   "provenance": provenance(), "runs": []}
        try:
            for spec in plan["runs"]:
                folder = base / f"run-{spec['index']:02d}-{spec['volume']}"
                try:
                    vol = set_phone_volumes(spec["volume"])
                    facts = one_run(folder, spec)
                    facts["phone_volumes_read"] = vol
                except Exception as e:  # noqa: BLE001
                    facts = {"spec": spec, "errors": [f"{type(e).__name__}: {e}"]}
                facts["folder"] = folder.name
                session["runs"].append(facts)
                (base / "session.json").write_text(json.dumps(session, indent=1, default=str) + "\n")
                print(time.strftime("%H:%M:%S"), folder.name, "errors:", facts["errors"] or "none", flush=True)
        finally:
            set_phone_volumes("found")
            session.update(phone_volumes_after=phone_volumes(), mac_output_after=harness.mac_get_output_state())
            (base / "session.json").write_text(json.dumps(session, indent=1, default=str) + "\n")
            print("phones before", before, "after", session["phone_volumes_after"], "mac",
                  session["mac_output_before"], session["mac_output_after"], flush=True)


# ---------------- score ----------------

def fft_len(n):
    return 1 << int(np.ceil(np.log2(n)))


def correlate(rx, ref):
    n = fft_len(len(rx) + len(ref))
    return np.fft.irfft(np.fft.rfft(rx, n) * np.conj(np.fft.rfft(ref, n)), n)[:len(rx)]


def compressed(rx, cell):
    """Band-limited impulse response envelope: spectral division, Hann-weighted over the band. On a
    flat channel its range sidelobes are below 0.05; a coloured speaker or microphone can raise them."""
    ref = chirp(cell)
    n = fft_len(len(rx) + len(ref))
    f = np.fft.rfftfreq(n, 1 / SR)
    lo, hi = sorted(BANDS[cell[0]])
    w = np.where((f > lo) & (f < hi), 0.5 - 0.5 * np.cos(2 * np.pi * (f - lo) / (hi - lo)), 0.0)
    s = np.fft.rfft(ref, n)
    full = np.zeros(n, complex)
    full[:len(f)] = 2 * np.fft.rfft(rx, n) * np.conj(s) / (np.abs(s) ** 2 + 1e-3 * np.max(np.abs(s) ** 2)) * w
    return np.abs(np.fft.ifft(full))[:len(rx)]


def refine(m, k):
    if not 0 < k < len(m) - 1:
        return float(k)
    a, b, c = m[k - 1], m[k], m[k + 1]
    d = a - 2 * b + c
    return float(k + (0.5 * (a - c) / d if d < 0 else 0.0))


def local_maxima(m, lo, hi):
    lo, hi = max(1, lo), min(len(m) - 1, hi)
    i = np.arange(lo, hi)
    return i[(m[i] >= m[i - 1]) & (m[i] >= m[i + 1])]


def earliest(m, peak, level, lead, lookback):
    k = local_maxima(m, peak - lookback, peak - lead + 1)
    k = k[m[k] >= level]
    return int(k[0]) if len(k) else peak


def codec_rule(m, p, guard):
    """PR #231's coarse rule on |correlation|: ratio of the strongest early local maximum, whether the
    noise test passes, and the lag it selects."""
    back = m[max(0, p - guard):p - 24 + 1]
    k = local_maxima(m, p - guard, p - 24 + 1)
    level = max(0.35 * m[p], 8 * np.median(back))
    return (float(m[k].max() / m[p]) if len(k) else 0.0, bool(0.35 * m[p] >= 8 * np.median(back)),
            earliest(m, p, level, 24, guard))


def locate(rx, sched, lo, hi):
    """Shift of a device's schedule in this recording: the one that maximizes the summed, normalized
    matched-filter energy of all its sweeps, microphones added after detection, not before."""
    total = np.zeros(hi - lo)
    cache = {}
    for _, cell, at, _ in sched:
        if cell not in cache:
            cache[cell] = sum(np.abs(hilbert(correlate(rx[:, m], chirp(cell)))) ** 2 for m in range(rx.shape[1]))
        a = lo + at
        seg = cache[cell][max(0, a):max(0, hi + at)]
        seg = np.pad(seg, (max(0, -a), 0))[:hi - lo]
        seg = np.sqrt(np.pad(seg, (0, hi - lo - len(seg))))
        smooth = np.maximum.reduceat(seg, np.arange(0, len(seg), 96)).repeat(96)[:len(seg)]
        total += smooth / (smooth.max() + 1e-30)
    return lo + int(np.argmax(total)), float(total.max() / len(sched))


def analyse(rx, cell, expect):
    """One sweep in one microphone channel, near sample `expect`."""
    pad = int(0.20 * SR)
    a = max(0, expect - pad)
    x = rx[a:expect + cell[1] + pad]
    h = compressed(x, cell)
    c0 = expect - a
    lo, hi = max(0, c0 - int(0.05 * SR)), c0 + int(0.05 * SR)
    peak = lo + int(np.argmax(h[lo:hi]))
    noise = float(np.sqrt(np.mean(h[max(0, peak - int(0.060 * SR)):max(1, peak - int(0.035 * SR))] ** 2))) + 1e-30
    lead = MAIN_LOBE[cell[0]]
    snr = 20 * np.log10(h[peak] / noise)
    first = [earliest(h, peak, max(f * h[peak], FLOOR_NOISE * noise), lead, LOOKBACK) for f in FRACTIONS]
    k = first[1]
    # Undetected: too little over the noise, or not where the rest of the block says it should be.
    row = dict(valid=bool(snr >= MIN_SNR_DB and abs(peak - c0) <= int(0.045 * SR)), snr_db=round(snr, 1),
               settled=bool(max(first) - min(first) <= 5), t_ref=a + refine(h, k), t_peak=a + refine(h, peak),
               t_005=a + refine(h, first[0]), t_020=a + refine(h, first[2]),
               direct_over_peak=float(h[k] / h[peak]))
    j = local_maxima(h, k + lead, k + int(0.1 * SR))
    j = j[h[j] >= FLOOR_NOISE * noise]
    if len(j):
        r = int(j[np.argmax(h[j])])
        row.update(direct_over_reflection=float(h[k] / h[r]), reflection_lag_ms=(r - k) / SR * 1e3)
    else:
        row.update(direct_over_reflection=None, reflection_lag_ms=None)
    j = local_maxima(h, k + ECHO, k + int(0.1 * SR))
    r = int(j[np.argmax(h[j])]) if len(j) else k
    row.update(early_over_echo=float(h[k:k + EARLY].max() / h[r]), echo_lag_ms=(r - k) / SR * 1e3)
    m = correlate(x, chirp(cell))
    e, m = np.abs(hilbert(m)), np.abs(m)
    p = lo + int(np.argmax(e[lo:hi]))
    q = earliest(e, p, 0.5 * e[p], 1, LOOKBACK)
    row.update(t_env50=a + refine(e, q))              # rangefind.py's rule, on this sweep
    p = lo + int(np.argmax(m[lo:hi]))
    row["t_strongest"] = float(a + p)
    for name, guard in GUARDS.items():
        ratio, clear, q = codec_rule(m, p, guard)
        row.update({f"early_ratio_{name}": ratio, f"noise_ok_{name}": clear, f"t_{name}": float(a + q)})
    return row


def score_run(folder, facts):
    spec = facts["spec"]
    rows, info = [], {}
    for r in PHONES:
        rx = pm.load_rx(folder / f"rx-{r}.pcm").astype(np.float64)[:, list(MICS[r])]
        info[r] = {"room_tone_dbfs": [round(float(20 * np.log10(np.std(rx[SR:3 * SR, m]) + 1e-12)), 1)
                                      for m in range(rx.shape[1])],
                   "clipped": int((np.abs(rx) > 0.999).sum())}
        for t in DEVICES:
            sched = items(spec, t)
            centre = int((PRE_MS / 1000 + 0.15) * SR)
            shift, agree = locate(rx, sched, centre - int(1.2 * SR), centre + int(1.2 * SR))
            info[r][f"from_{t}"] = {"shift_s": round(shift / SR, 3), "agreement": round(agree, 3)}
            for m in range(rx.shape[1]):
                for tag, cell, at, _ in sched:
                    rows.append(dict(run=spec["index"], volume=spec["volume"], tx=t, rx=r, mic=m, tag=tag, at=at,
                                     order=sched.index((tag, cell, at, _)), **analyse(rx[:, m], cell, shift + at)))
    return rows, info


RULES = ("t_ref", "t_env50", "t_p11_p12", "t_p14", "t_strongest")


def clocks(rows):
    """Per run and phone: samples recorded per Mac sample, from two identical probes about 17 s apart,
    and how far the same sweep in the Mac's own block falls from that line (a dropout shows there)."""
    out = {}
    nominal = int(PROBE_AT[1] * SR) - int(PROBE_AT[0] * SR)
    for run in sorted({r["run"] for r in rows}):
        for d in PHONES:
            e = {r["tag"]: r for r in rows if (r["run"], r["tx"], r["rx"], r["mic"]) == (run, "mac", d, 0)}
            p0, p1, mid = e["probe0"], e["probe1"], e[f"{PROBE[0]}/{PROBE[1]}"]
            rate = (p1["t_peak"] - p0["t_peak"]) / nominal
            out[(run, d)] = dict(rate=rate, ppm=round((rate - 1) * 1e6, 2), valid=p0["valid"] and p1["valid"],
                                 mid_residual=round(mid["t_peak"] - p0["t_peak"] - rate * (mid["at"] - p0["at"]), 2))
    return out


def geometry(rows, clock):
    """Per run, sweep and Pixel microphone, each rule: the phones' two-way distance, and how much farther
    the Mac is from the Pixel than from the Moto. The second must lie within the first (triangle)."""
    ix = {(r["run"], r["tag"], r["tx"], r["rx"], r["mic"]): r for r in rows}
    out = []
    for run in sorted({r["run"] for r in rows}):
        kp, km = clock[(run, "pixel")]["rate"], clock[(run, "moto")]["rate"]
        for band, n in CELLS:
            tag = f"{band}/{n}"
            for mic in MICS["pixel"]:
                pp, pm_, mp, mm, xp, xm = (ix[(run, tag, *k)] for k in (
                    ("pixel", "pixel", mic), ("pixel", "moto", 0), ("moto", "pixel", mic), ("moto", "moto", 0),
                    ("mac", "pixel", mic), ("mac", "moto", 0)))
                row = dict(run=run, volume=pp["volume"], tag=tag, mic=mic,
                           valid=all(r["valid"] for r in (pp, pm_, mp, mm, xp, xm)),
                           settled=all(r["settled"] for r in (pp, pm_, mp, mm, xp, xm)))
                for rule in RULES:
                    # Self arrivals always use the first-arrival rule: only the far device's rule is tested.
                    d = C / 2 * ((mp[rule] - pp["t_ref"]) / kp - (mm["t_ref"] - pm_[rule]) / km) / SR + SELF_M
                    # Mac heard at each phone, on one clock tied by both phones' own sweeps.
                    tie = 0.5 * ((pm_["t_ref"] / km - pp["t_ref"] / kp) + (mm["t_ref"] / km - mp["t_ref"] / kp))
                    row[f"d_{rule}"] = float(d)
                    row[f"mac_pixel_minus_moto_{rule}"] = float(C / SR * (xp[rule] / kp - xm[rule] / km + tie))
                out.append(row)
    return out


def score(args):
    base = Path(args.dir)
    session = json.loads((base / "session.json").read_text())
    rows, info, failed = [], {}, []
    for facts in session["runs"]:
        if facts.get("errors"):
            failed.append({"folder": facts.get("folder"), "errors": facts["errors"]})
            continue
        r, b = score_run(base / facts["folder"], facts)
        rows += r
        info[facts["folder"]] = b
    clock = clocks(rows)
    result = {"planned": len(session["plan"]["runs"]), "attempted": len(session["runs"]), "failed": failed,
              "clocks": {f"{k[0]}-{k[1]}": v for k, v in clock.items()}, "recordings": info, "arrivals": rows,
              "geometry": geometry(rows, clock)}
    (base / "score.json").write_text(json.dumps(result, indent=1) + "\n")
    summary(result)


def spread(v, digits=2):
    return "-" if not v else f"{np.median(v):.{digits}f} [{min(v):.{digits}f} to {max(v):.{digits}f}]"


def summary(res):
    print(f"runs planned {res['planned']}, attempted {res['attempted']}, failed {len(res['failed'])}")
    for d in PHONES:
        c = [v for k, v in res["clocks"].items() if k.endswith(d)]
        print(f"clock {d}: ppm {spread([v['ppm'] for v in c])}, mid residual samples "
              f"{spread([v['mid_residual'] for v in c])}, invalid {sum(not v['valid'] for v in c)}")
    print("\nLate counts: more than 5 cm / more than 50 cm after the first arrival.")
    print("| Phones | Path | Mic | Sweep | Heard | Settled | First/strongest later | <0.5 | <0.35 | Early group/echo "
          "| <0.5 | <0.35 | Echo lag ms | Codec early ratio (8192) | Ranging 0.5 | PR 4096 | PR 8192 | Strongest |")
    print("|" + "---|" * 18)
    groups = {}
    for r in res["arrivals"]:
        if r["tx"] != r["rx"]:
            tag = "probes" if r["tag"].startswith("probe") else r["tag"]
            groups.setdefault((r["volume"], r["tx"], r["rx"], r["mic"], tag), []).append(r)
    for k, g in sorted(groups.items()):
        ok = [r for r in g if r["valid"]]
        v = [r["direct_over_reflection"] for r in ok if r["direct_over_reflection"] is not None]
        w = [r["early_over_echo"] for r in ok]
        late = [f"{sum(r[t] - r['t_ref'] > LATE for r in ok)}/{sum(r[t] - r['t_ref'] > GROSS for r in ok)}"
                for t in RULES[1:]]
        print(f"| {k[0]} | {k[1]} to {k[2]} | {k[3]} | {k[4]} | {len(ok)}/{len(g)} | {sum(r['settled'] for r in ok)} | "
              f"{spread(v)} | {sum(x < .5 for x in v)} | {sum(x < .35 for x in v)} | {spread(w)} | "
              f"{sum(x < .5 for x in w)} | {sum(x < .35 for x in w)} | {spread([r['echo_lag_ms'] for r in ok], 1)} | "
              f"{spread([r['early_ratio_p14'] for r in ok])} | " + " | ".join(late) + " |")
    for label, key in (("Pixel-Moto two-way distance, cm", "d_"),
                       ("Mac to Pixel minus Mac to Moto, cm", "mac_pixel_minus_moto_")):
        print(f"\n{label}\n| Phones | Pixel mic | Sweep | n | " + " | ".join(RULES) + " |")
        print("|" + "---|" * (4 + len(RULES)))
        groups = {}
        for r in res["geometry"]:
            if r["valid"]:
                groups.setdefault((r["volume"], r["mic"], r["tag"]), []).append(r)
        for k, g in sorted(groups.items()):
            print(f"| {k[0]} | {k[1]} | {k[2]} | {len(g)} | "
                  + " | ".join(spread([r[key + t] * 100 for r in g], 1) for t in RULES) + " |")
    g = [r for r in res["geometry"] if r["valid"]]
    print("\nTriangle check (|difference| at most the phones' distance + 10 cm), violations of", len(g))
    for t in RULES:
        print(f"  {t}: {sum(abs(r['mac_pixel_minus_moto_' + t]) > r['d_t_ref'] + 0.10 for r in g)}")


def plan(args):
    """Repeats of one run per phone volume. Both runs of a repeat share their orders; across repeats every
    sweep moves through every position and the six transmitter orders take turns."""
    rng = np.random.default_rng(args.seed)
    base = rng.permutation(len(CELLS))
    orders = [list(o) for o in itertools.permutations(DEVICES)]
    rng.shuffle(orders)
    runs = []
    for rep in range(args.repeats):
        cells = [list(CELLS[i]) for i in np.roll(base, rep)]
        for v in rng.permutation(list(VOLUMES)):
            runs.append({"index": len(runs), "repeat": rep, "volume": str(v), "tx_order": orders[rep % 6],
                         "cell_order": cells})
    Path(args.out).write_text(json.dumps({"seed": args.seed, "repeats": args.repeats, "runs": runs}, indent=1) + "\n")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--out", required=True)
    p.add_argument("--seed", type=int, default=20261223)
    p.add_argument("--repeats", type=int, default=10)
    p = sub.add_parser("record")
    p.add_argument("--plan", required=True)
    p.add_argument("--dir", required=True)
    p = sub.add_parser("score")
    p.add_argument("dir")
    a = ap.parse_args()
    {"plan": plan, "record": record, "score": score}[a.cmd](a)


if __name__ == "__main__":
    main()
