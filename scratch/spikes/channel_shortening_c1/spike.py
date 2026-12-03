#!/usr/bin/env python3
"""Comparison 1 scored run and report (PREREGISTRATION.md).

  spike.py run [--archive DIR] [--out results] [--only S1,S2,S3] [--inputs results/inputs.json]
  spike.py report RESULTS_DIR

`run` checks every input file's SHA-256 (against --inputs when given, and records them), then
writes one JSON line per decode to RESULTS_DIR/rows.jsonl as it goes, printing progress and an
estimate of the time left. Nothing in the pipeline is random; the harness's files are hashed
into RESULTS_DIR/manifest.json. `report` derives REPORT.md and summary.json from rows.jsonl.
"""
import argparse
import hashlib
import json
import os
import platform
import sys
import time
from collections import defaultdict
from pathlib import Path

import numpy as np

import arms
import corpus

HERE = Path(__file__).resolve().parent

# margin (review of run 4): the last 2,400 received samples of the known prefix are not used, so
# payload on a path up to 50 ms earlier than the alignment cannot enter the fit.
OWN = dict(precursor=800, tail=8000, ridge=1e-3, target_len=200, lam=1e-2, filt_len=65536, margin=2400)
PROBE = dict(precursor=1000, tail=12000, ridge=3e-4, target_len=200, lam=1e-2, filt_len=65536)
SENSITIVITY = [("lam", 1e-3), ("lam", 1e-1), ("target_len", 1), ("target_len", "cp-40"), ("filt_len", 1024),
               ("filt_len", 4096), ("filt_len", 16384), ("tail", 4800), ("ridge", 3e-3)]
PROBE_AMORTIZATION = (8, 1)

S1 = dict(down="ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044",
          up="ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242")
S1_SHORT = ["base-qpsk-full-g16", "qpsk-full-g43"]
S1_LONG = ["qpsk-full-g85", "qpsk-full-g171"]
S2_EVENING = "ladder-desk-evening-pass6-down-20261110T222230"
S2_ROTATED = "ladder-desk-rotated-repeat6-down-20261111T102846"
S2_SHORT = ["16qam-full-g16-n4k", "16qam-full-g21"]
S2_LONG_EVENING = ("ladder-desk-evening-repeat4-down-20261110T215057", ["16qam-full-g171-n16k"])
S2_LONG_ROTATED_CONTEXT = ["64qam-r34-full-g171-n16k", "256qam-full-g171-n16k", "256qam-r23-full-g171-n16k",
                           "256qam-r34-full-g171-n16k"]
S3 = ["scrambler-air-20261122-a", "scrambler-air-20261122-c", "scrambler-air-20261122-d"]
S3_LONG_QUOTED = dict(source="docs/research/receiver-tracking-and-acoustic-acks-2026-11-22.md, Paired sparse-record broadcast",
                      archive="sparse-air-20261122-a", note="dense controls 38/38 on each phone, QPSK r1/2, "
                      "16,384-point FFT, 8,192-sample guard, 4.224 s frames, research receiver; quoted, not re-decoded")

# Sessions on each route usable as earlier probes for the age analysis. Speaker-arrangement
# sessions are excluded (the Mac's output routing differs). Times are in the stems.
PROBE_SESSIONS = {
    "mac>pixel": [
        "ladder-desk-2p5ft-down-20261110T174246", S1["down"], "ladder-desk-2p5ft-pass2-down-20261110T175739",
        "ladder-desk-2p5ft-repeat-down-20261110T180727", "ladder-desk-2p5ft-pass3-down-20261110T182348",
        "ladder-desk-2p5ft-repeat3-down-20261110T183024", "ladder-desk-2p5ft-amp0.25-down-20261110T184104",
        "ladder-desk-2p5ft-amp0.125-down-20261110T184346", "ladder-desk-2p5ft-amp0.06-down-20261110T184627",
        "ladder-desk-2p5ft-quiet-amp0.5-down-20261110T184935", "ladder-desk-2p5ft-quiet-amp0.25-down-20261110T185112",
        "ladder-desk-2p5ft-quiet-amp0.125-down-20261110T185249", "ladder-desk-evening-pass4-down-20261110T214416",
        S2_LONG_EVENING[0], "ladder-desk-evening-pass5-down-20261110T221440", S2_EVENING,
        "ladder-desk-evening-repeat6-down-20261110T223143", S2_ROTATED],
    "pixel>mac": ["ladder-desk-2p5ft-up-20261110T174746", S1["up"]],
}
# Sessions on the route left out as probe sources, with the reason (review of run 4 asked for them).
PROBE_SESSIONS_EXCLUDED = {
    "ladder-desk-evening-speakers-down-20261110T231118": "Mac speaker arrangement varied (left, right, delayed)",
    "ladder-desk-evening-speakers2-down-20261110T233205": "Mac speaker arrangement varied (right, both)",
}
FAMILY = {"2p5ft": "afternoon 2.5 ft", "evening": "evening", "rotated": "rotated"}


def family(stem):
    for k, v in FAMILY.items():
        if k in stem:
            return v
    return "other"


def emit(fh, row):
    fh.write(json.dumps(row, default=float) + "\n")
    fh.flush()


def harness_manifest():
    files = sorted(p for p in HERE.glob("*.py"))
    files += [HERE.parents[1] / "garage" / n for n in ("desk_receiver.py", "linkprobe.py", "scrambler_air_screen.py",
                                                      "resample_replay.py")]
    files += [HERE.parents[1] / "hw20k" / "clib.py"]
    return {str(p.relative_to(HERE.parents[2])): hashlib.sha256(p.read_bytes()).hexdigest() for p in files}


def decode_row(frame, rx, arm, extra=None):
    out = {}
    for receiver, label in ((1, "clock_corrected"), (0, "released")):
        n, evm, mask = corpus.decode(frame, rx, receiver)
        out[label] = n
        out[label + "_evm"] = evm
        if receiver == 1:
            out["mask"] = "".join("1" if m else "0" for m in mask)
            out["delivered_bits"] = corpus.delivered_bits(mask, frame.app_bytes)
    out["app_bytes"] = frame.app_bytes
    out["band"] = [frame.cfg.f_lo, frame.cfg.f_hi]
    row = dict(arm=arm, key=frame.key, archive=frame.archive, route=frame.route, device=frame.device,
               direction=frame.direction, cell=frame.cell, guard=frame.guard_samples, nfft=frame.nfft,
               blocks=frame.blocks, airtime_s=frame.airtime_s, time=frame.time, mics=int(frame.rx.shape[0]),
               **out)
    if extra:
        row.update(extra)
    return row


def mic0(frame):
    """The frame with only its first microphone."""
    import copy
    f = copy.copy(frame)
    f.rx = frame.rx[:1]
    return f


class Probes:
    """Trained probe filters, cached by (probe key, parameter set, microphones)."""

    def __init__(self):
        self.cache = {}

    def get(self, probe, ppm, params, label):
        k = (probe.key, label, probe.rx.shape[0], round(float(ppm), 6))
        if k not in self.cache:
            self.cache[k] = arms.probe(probe, params, ppm)
        return self.cache[k]


def capture_groups(frames):
    groups = defaultdict(list)
    for f in frames:
        groups[f.extra["capture"]].append(f)
    for g in groups.values():
        g.sort(key=lambda f: f.extra["schedule_index"])
    return groups


def integrity_ladder(frames):
    """Fit SNR of own training on every frame (the waveform-regeneration check)."""
    bad = []
    for f in frames:
        t = arms.train(f.ref_prefix, f.rx[:1], f.cfg, OWN)
        if t.fits[0] < 3.0:
            bad.append((f.key, round(t.fits[0], 2)))
    return bad


def run(a):
    unknown = set(a.only.split(",")) - {"S1", "S2", "S3", "DEV"}
    if unknown:
        raise SystemExit(f"unknown session sets {sorted(unknown)}; choose from S1, S2, S3, DEV")
    started = time.time()
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    out = Path(a.out) / f"run-{stamp}"
    out.mkdir(parents=True)
    if a.archive:
        os.environ[corpus.ARCHIVE_ENV] = a.archive
    inventory = {}
    only = set(a.only.split(","))
    print(f"run -> {out}", flush=True)

    # ---- load scoring sessions
    sessions = {}
    if "S1" in only:
        for d, stem in S1.items():
            sessions[f"S1-{d}"] = (corpus.ladder_frames(stem, S1_SHORT, inventory),
                                   corpus.ladder_frames(stem, S1_LONG, inventory))
    if "S2" in only:
        sessions["S2-evening"] = (corpus.ladder_frames(S2_EVENING, S2_SHORT, inventory),
                                  corpus.ladder_frames(S2_LONG_EVENING[0], S2_LONG_EVENING[1], inventory))
        sessions["S2-rotated"] = (corpus.ladder_frames(S2_ROTATED, S2_SHORT, inventory),
                                  corpus.ladder_frames(S2_ROTATED, S2_LONG_ROTATED_CONTEXT, inventory))
    if "S3" in only:
        for name in S3:
            frames = corpus.screen_frames(name, inventory)
            tests = [f for f in frames if f.extra["dense"] or f.scrambler]
            sessions[f"S3-{name[-1]}"] = (tests, [])
    if "DEV" in only:  # the development split, to exercise the harness before the scored run
        for d, stem in (("down", "ladder-desk-2p5ft-down-20261110T174246"), ("up", "ladder-desk-2p5ft-up-20261110T174746")):
            sessions[f"DEV-{d}"] = (corpus.ladder_frames(stem, S1_SHORT, inventory),
                                    corpus.ladder_frames(stem, ["qpsk-full-g171"], inventory))
        frames = corpus.screen_frames("scrambler-air-20261130-a", inventory)
        sessions["DEV-S3-1130"] = ([f for f in frames if f.extra["dense"] or f.scrambler], [])
    probe_frames = defaultdict(list)
    probe_exclusions = []
    if only & {"S1", "S2", "DEV"}:
        for route, stems in PROBE_SESSIONS.items():
            for stem in stems:
                rows = [json.loads(line) for line in open(corpus.archive_dir() / f"{stem}.jsonl")]
                first = next(r for r in rows if "error" not in r)
                fr = corpus.ladder_frames(stem, [first["name"]], inventory)
                run0 = [f for f in fr if f.extra["run"] == first.get("run", 0)]
                # A probe whose rebuilt waveform does not match its recording is not a probe.
                bad = integrity_ladder(run0[:1])
                if bad:
                    probe_exclusions.append(dict(stem=stem, frame=run0[0].key, fit_snr_db=bad[0][1]))
                    continue
                probe_frames[route].append((stem, run0))
    if a.inputs:
        expected = json.loads(Path(a.inputs).read_text())
        wrong = [k for k, v in inventory.items() if expected.get(k) != v]
        if wrong:
            raise SystemExit(f"inputs differ from {a.inputs}: {wrong}")
    (out / "inputs.json").write_text(json.dumps(dict(sorted(inventory.items())), indent=1))
    (out / "manifest.json").write_text(json.dumps(dict(
        harness=harness_manifest(), own=OWN, probe=PROBE, sensitivity=SENSITIVITY, python=sys.version,
        numpy=np.__version__, machine=platform.platform(), started_utc=stamp, args=vars(a)), indent=1))

    # ---- integrity
    integrity = {}
    for name, (tests, longs) in sessions.items():
        if ("S3" in name):
            integrity[name] = "transmission SHA-256 matched (corpus.screen_frames)"
            continue
        bad = integrity_ladder(tests + longs)
        integrity[name] = "ok" if not bad else bad
    integrity["probe sources excluded"] = probe_exclusions + [
        dict(stem=k, reason=v) for k, v in PROBE_SESSIONS_EXCLUDED.items()]
    (out / "integrity.json").write_text(json.dumps(integrity, indent=1))
    excluded = {k for k in sessions if integrity[k] != "ok" and "S3" not in k}
    print("integrity:", integrity, flush=True)

    probes = Probes()
    work = sum(len(t) for n, (t, _) in sessions.items() if n not in excluded)
    done = 0
    with open(out / "rows.jsonl", "w") as fh:
        for name, (tests, longs) in sessions.items():
            if name in excluded:
                emit(fh, dict(arm="excluded", session=name, reason=integrity[name]))
                continue
            for f in longs:
                emit(fh, decode_row(f, f.rx, "A3", dict(session=name)))
            groups = capture_groups(tests)
            for cap, group in groups.items():
                for i, f in enumerate(group):
                    ppm = arms.capture_ppm(group, upto=f)  # frames that have arrived by decode time
                    t0 = time.time()
                    base = dict(session=name, capture=cap, capture_ppm=ppm)
                    emit(fh, decode_row(f, f.rx, "A0", base))
                    z, tr = arms.own(f, OWN)
                    emit(fh, decode_row(f, z, "A1", dict(base, **tr.figures())))
                    # A2 primary: nearest earlier frame in the capture (S3: nearest earlier dense frame).
                    earlier = [g for g in group[:i] if not ("S3" in name) or g.extra.get("dense")]
                    if earlier:
                        pr = earlier[-1]
                        trp = probes.get(pr, ppm, PROBE, "primary")
                        age = f.time - pr.time
                        figs = dict(base, probe=pr.key, age_s=age, probe_airtime_s=pr.airtime_s, **trp.figures())
                        emit(fh, decode_row(f, trp.apply(f), "A2", figs))
                        if not ("S3" in name):
                            for factor, value in SENSITIVITY:
                                v = (f.guard_samples - 40) if value == "cp-40" else value
                                params = dict(PROBE, **{factor: v})
                                trs = probes.get(pr, ppm, params, f"{factor}={v}")
                                emit(fh, decode_row(f, trs.apply(f), "A2-sensitivity",
                                                    dict(figs, factor=factor, value=v, **trs.figures())))
                    else:
                        emit(fh, dict(arm="A2", key=f.key, session=name, untested="no earlier frame in the capture"))
                    if not ("S3" in name):
                        age_rows(fh, f, group[:i], ppm, name, probes, probe_frames)
                    done += 1
                    el = time.time() - started
                    print(f"[{done}/{work}] {f.key} {time.time() - t0:.1f}s; elapsed {el / 60:.1f} min, "
                          f"about {el / done * (work - done) / 60:.1f} min left", flush=True)
    (out / "done.json").write_text(json.dumps(dict(finished_utc=time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()),
                                                   seconds=time.time() - started)))
    report(out)


def age_rows(fh, f, earlier_in_capture, ppm, session, probes, probe_frames):
    """A2 on microphone 0 with probes of every available age (PREREGISTRATION.md)."""
    test = mic0(f)
    candidates = []
    if earlier_in_capture:
        candidates.append(("nearest in capture", earlier_in_capture[-1], ppm))
    for stem, frames in probe_frames.get(f.route, []):
        if not frames or not earlier(frames[0], f):
            continue
        pr = frames[0]
        label = "first frame of this session" if stem == f.archive else f"first frame of {family(stem)} session"
        same_capture = pr.extra["capture"] == f.extra["capture"]
        candidates.append((label, pr, arms.capture_ppm(frames, upto=f if same_capture else None)))
    seen = set()
    for label, pr, pppm in candidates:
        if pr.key in seen or not earlier(pr, f):
            continue
        seen.add(pr.key)
        tr = probes.get(mic0(pr), pppm, PROBE, "primary")
        # Recordings within one session file have no timestamp of their own, so elapsed seconds
        # between two of them are unknown (None); their order is in `probe_order`/`order`.
        unknown = pr.archive == f.archive and pr.extra["capture"] != f.extra["capture"]
        age = None if unknown else f.time - pr.time
        emit(fh, decode_row(test, tr.apply(test), "A2-age", dict(
            probe_order=list(pr.order), order=list(f.order),
            session=session, probe=pr.key, probe_label=label, age_s=age, probe_family=family(pr.archive),
            test_family=family(f.archive), probe_band=[pr.cfg.f_lo, pr.cfg.f_hi], **tr.figures())))


def earlier(a, b):
    """Was frame a recorded before frame b? Within one session file by acquisition order (row,
    then frame; ladder rows carry no timestamp of their own); otherwise by session start time."""
    if a.archive == b.archive:
        return a.order < b.order
    return a.session_time < b.session_time


# ------------------------------------------------------------------------------------------ report

AGE_BINS = [(0, 10, "under 10 s"), (10, 120, "10 s to 2 min"), (120, 1800, "2 to 30 min"),
            (1800, 6 * 3600, "30 min to 6 h")]


def age_bin(row):
    """The probe's relation to the test frame.

    Ladder rows carry no timestamp, so within one session file only the capture is known: a
    probe from the same capture is about 4 s older; one from another capture of the same session
    is minutes older (not timestamped). Between session files the stems' start times give hours."""
    if row["probe_family"] != row["test_family"]:
        if row["probe_family"] == "evening" and row["test_family"] == "rotated":
            return "evening to rotated (pose change, about 12 h)"
        return f"{row['probe_family']} to {row['test_family']} session"
    if row["probe"].rsplit("/", 1)[0] == row["key"].rsplit("/", 1)[0]:
        return "same capture (about 4 s)"
    if row["probe"].split("/")[0] == row["key"].split("/")[0]:
        return "same session, earlier capture (minutes)"
    for lo, hi, label in AGE_BINS:
        if row["age_s"] is not None and lo <= row["age_s"] < hi:
            return f"earlier session, {label}"
    return "earlier session, over 6 h"


def _rows_file(out):
    """rows.jsonl, or rows.jsonl.gz once a run is retained in the repository."""
    import gzip
    plain = Path(out) / "rows.jsonl"
    return open(plain) if plain.exists() else gzip.open(str(plain) + ".gz", "rt")


def goodput(row, k=None):
    """Application bits delivered (padding blocks count nothing) over airtime, probe charged 1/k."""
    bits = row["delivered_bits"] if "delivered_bits" in row else row["clock_corrected"] * 256 * 8
    air = row["airtime_s"] + (row.get("probe_airtime_s", 0.0) / k if k else 0.0)
    return bits / air


def report(out):
    out = Path(out)
    if not (out / "done.json").exists():
        raise SystemExit(f"{out} has no done.json: the run did not finish, so no scored report is made from it")
    rows = [json.loads(line) for line in _rows_file(out)]
    lines = ["# Comparison 1 scored run", "", f"Run directory `{out.name}`. Retained-replay evidence from recordings; "
             "not an over-the-air run.", ""]
    if any(r.get("arm") in ("A0", "A1", "A2", "A3") and "untested" not in r and "delivered_bits" not in r
           for r in rows):
        lines += ["**Legacy run:** these rows predate the verification mask, so the goodput tables below are "
                  "padded block throughput (every verified block counted as 256 bytes), not delivered "
                  "application bits. Superseded; kept as history.", ""]
    summary = {}
    scored = [r for r in rows if r.get("arm") in ("A0", "A1", "A2") and "untested" not in r]
    short = [r for r in scored if r["guard"] < 4096]

    def pooled(arm, rs):
        sel = [r for r in rs if r["arm"] == arm]
        v = sum(r["clock_corrected"] for r in sel)
        v0 = sum(r["released"] for r in sel)
        n = sum(r["blocks"] for r in sel)
        return v, v0, n, len(sel)

    lines += ["## E1: pooled verified blocks, short-guard frames (guard under 85 ms)", "",
              "| Session | Arm | Frames | Verified, clock-corrected receiver | Verified, released receiver |",
              "|---|---|---:|---:|---:|"]
    sessions = sorted({r["session"] for r in short})
    for s in sessions + ["all"]:
        rs = short if s == "all" else [r for r in short if r["session"] == s]
        for arm in ("A0", "A1", "A2"):
            v, v0, n, fr = pooled(arm, rs)
            if fr:
                lines.append(f"| {s} | {arm} | {fr} | {v}/{n} ({100 * v / n:.1f}%) | {v0}/{n} |")
                summary[f"E1/{s}/{arm}"] = dict(verified=v, released=v0, blocks=n, frames=fr)
    untested = [r for r in rows if r.get("untested")]
    a2keys = {r["key"] for r in short if r["arm"] == "A2"}
    for arm in ("A0", "A1", "A2"):
        v, v0, n, fr = pooled(arm, [r for r in short if r["key"] in a2keys])
        if fr:
            lines.append(f"| all, frames with an A2 result | {arm} | {fr} | {v}/{n} ({100 * v / n:.1f}%) | {v0}/{n} |")
            summary[f"E1/paired/{arm}"] = dict(verified=v, released=v0, blocks=n, frames=fr)
    lines += ["", f"A2 untested frames (no earlier frame in the capture): {len(untested)}.", ""]

    lines += ["## Per frame", "", "| Session | Frame | Guard | A0 | A1 | A2 | A2 age (s) | A2 shortening dB | "
              "A2 noise enh. dB | A1 fit SNR dB |", "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
    by_key = defaultdict(dict)
    for r in scored:
        by_key[r["key"]][r["arm"]] = r
    for key in sorted(by_key, key=lambda k: (by_key[k].get("A0", {}).get("session", ""), k)):
        d = by_key[key]
        a0, a1, a2 = d.get("A0"), d.get("A1"), d.get("A2")
        ref = a0 or a1
        lines.append(
            f"| {ref['session']} | `{key}` | {ref['guard']} | {a0['clock_corrected'] if a0 else '-'}/{ref['blocks']} | "
            f"{a1['clock_corrected'] if a1 else '-'} | {a2['clock_corrected'] if a2 else 'untested'} | "
            f"{a2['age_s']:.1f} | {a2['shortening_db']} | {a2['noise_enhancement_db']} | "
            f"{a1['fit_snr_db']} |" if a2 else
            f"| {ref['session']} | `{key}` | {ref['guard']} | {a0['clock_corrected'] if a0 else '-'}/{ref['blocks']} | "
            f"{a1['clock_corrected'] if a1 else '-'} | untested | - | - | - | {a1['fit_snr_db'] if a1 else '-'} |")

    lines += ["", "## E2: goodput against the long guard as recorded (kbit/s of frame airtime)", "",
              "Delivered application bits (padding counts nothing) over frame airtime. A2 counts the probe's "
              "airtime once per K frames: K = 1 charges a full probe to each tested frame, which matches the S2 "
              "recordings (one probe, one tested frame) while S3 reused one probe for several frames; "
              "K = 8 is a projection no recording tested. A3 rows name the "
              "recording they come from and its microphones: S2-evening's A3 is `evening-repeat4` (microphone 0 "
              "only, about 30 min before the tested frames, same 16-QAM r1/2), the preregistered like-for-like "
              "arm; S2-rotated's A3 rows are other modulations, context only.", "",
              "| Session | Arm / cell | Frames | Median | Minimum |", "|---|---|---:|---:|---:|"]
    a3 = [r for r in rows if r.get("arm") == "A3"]
    for s in sorted({r["session"] for r in short} | {r["session"] for r in a3}):
        for cell in sorted({r["cell"] for r in short if r["session"] == s}):
            for arm, k in (("A0", None), ("A1", None), ("A2", 8), ("A2", 1)):
                rs = [r for r in short if r["session"] == s and r["cell"] == cell and r["arm"] == arm]
                if rs:
                    g = [goodput(r, k) / 1000 for r in rs]
                    lab = f"{arm}{'' if k is None else f' (K={k})'} {cell}"
                    lines.append(f"| {s} | {lab} | {len(g)} | {np.median(g):.2f} | {min(g):.2f} |")
                    summary[f"E2/{s}/{lab}"] = dict(median=float(np.median(g)), minimum=float(min(g)), frames=len(g))
        for cell in sorted({r["cell"] for r in a3 if r["session"] == s}):
            rs = [r for r in a3 if r["session"] == s and r["cell"] == cell]
            g = [goodput(r) / 1000 for r in rs]
            v = sum(r["clock_corrected"] for r in rs)
            n = sum(r["blocks"] for r in rs)
            src = rs[0]["archive"].replace("ladder-desk-", "")
            status = "like-for-like (preregistered)" if s == "S2-evening" else "context only"
            lines.append(f"| {s} | A3 {cell}, `{src}`, {rs[0]['mics']} mic, {status} ({v}/{n} blocks) | {len(g)} | "
                         f"{np.median(g):.2f} | {min(g):.2f} |")
            summary[f"E2/{s}/A3 {cell}"] = dict(median=float(np.median(g)), minimum=float(min(g)), frames=len(g),
                                                verified=v, blocks=n)
    lines += ["", f"S3 long-guard arm, quoted: {S3_LONG_QUOTED}", ""]

    sens = [r for r in rows if r.get("arm") == "A2-sensitivity"]
    if sens:
        lines += ["## A2 sensitivity (one factor at a time from the primary; S1 and S2)", "",
                  "| Factor | Value | Verified | Blocks | Median shortening dB | Median noise enh. dB |",
                  "|---|---|---:|---:|---:|---:|"]
        prim = [r for r in scored if r["arm"] == "A2" and not ("S3" in r["session"])]
        lines.append(f"| primary | - | {sum(r['clock_corrected'] for r in prim)} | {sum(r['blocks'] for r in prim)} | "
                     f"{np.median([r['shortening_db'] for r in prim]):.1f} | "
                     f"{np.median([r['noise_enhancement_db'] for r in prim]):.1f} |")
        for factor, value in sorted({(r["factor"], str(r["value"])) for r in sens}):
            rs = [r for r in sens if r["factor"] == factor and str(r["value"]) == value]
            lines.append(f"| {factor} | {value} | {sum(r['clock_corrected'] for r in rs)} | "
                         f"{sum(r['blocks'] for r in rs)} | {np.median([r['shortening_db'] for r in rs]):.1f} | "
                         f"{np.median([r['noise_enhancement_db'] for r in rs]):.1f} |")
            summary[f"sensitivity/{factor}={value}"] = dict(verified=sum(r['clock_corrected'] for r in rs),
                                                           blocks=sum(r['blocks'] for r in rs))
        lines.append("")

    ages = [r for r in rows if r.get("arm") == "A2-age"]
    if ages:
        lines += ["## A2 by age of the probe (microphone 0 only)", "",
                  "A probe whose band differs from the tested frame's (an 8 to 23 kHz probe for a 0.3 to 23 kHz "
                  "frame) removes the frame's other carriers whatever the room does; those pairs are listed apart.", "",
                  "| Probe relation | Band | Route | Distinct test frames | Probe-frame pairs | Verified | Blocks | Recovery |",
                  "|---|---|---|---:|---:|---:|---:|---:|"]
        groups = defaultdict(list)
        for r in ages:
            if r.get("probe_band") is None or r.get("band") is None:
                same_band = "unknown"
            else:
                same_band = r["probe_band"] == r["band"]
            label = age_bin(r)
            if min(r.get("fit_snr_db") or [99.0]) < 3.0:
                label = "invalid probe (fit below 3 dB: waveform not rebuilt), " + label
            groups[(label, same_band if same_band == "unknown" else ("same" if same_band else "probe narrower"),
                     r["route"])].append(r)
        for (b, band, route), rs in sorted(groups.items()):
            v, n = sum(r["clock_corrected"] for r in rs), sum(r["blocks"] for r in rs)
            uniq = len({r["key"] for r in rs})
            lines.append(f"| {b} | {band} | {route} | {uniq} | {len(rs)} | {v} | {n} | {100 * v / n:.1f}% |")
            summary[f"age/{b}/{band}/{route}"] = dict(verified=v, blocks=n, pairs=len(rs), frames=uniq)
        lines.append("")
    excluded = [r for r in rows if r.get("arm") == "excluded"]
    if excluded:
        lines += ["## Excluded sessions", ""] + [f"- {r['session']}: {r['reason']}" for r in excluded] + [""]
    integrity = json.loads((out / "integrity.json").read_text())
    lines += ["## Integrity checks", "", "```", json.dumps(integrity, indent=1), "```", ""]
    (out / "REPORT.md").write_text("\n".join(lines))
    (out / "summary.json").write_text(json.dumps(summary, indent=1))
    print("\n".join(lines[:60]))


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--archive", default=None)
    r.add_argument("--out", default=str(HERE / "results"))
    r.add_argument("--only", default="S1,S2,S3")
    r.add_argument("--inputs", default=None, help="inputs.json of an earlier run; refuse to run if any input differs")
    p = sub.add_parser("report")
    p.add_argument("results")
    a = ap.parse_args()
    if a.cmd == "run":
        run(a)
    else:
        report(a.results)


if __name__ == "__main__":
    main()
