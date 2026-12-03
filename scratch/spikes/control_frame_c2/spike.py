#!/usr/bin/env python3
"""Comparison 2: a compact control frame. Simulated through measured links (PREREGISTRATION.md).

  spike.py run --split dev|score [--trials N] [--workers W] [--no-fa] [--out DIR]
  spike.py report RESULTS_DIR

Every trial sends one message of one candidate through one measured link (impulse response
at absolute gain, retained room tone at a random offset, a clock offset from PPM_SET, random
lead-in), then runs that candidate's blind receiver over the whole received stream. Trial i of
a cell uses the same lead-in, clock offset, room-tone offset and message for every candidate,
so candidates are compared on paired channel realizations. Rows are written to trials.jsonl as
each finishes, with progress and an estimate of time left; nothing depends on worker count or
order (each trial's randomness comes from its own seed).
"""
import argparse
import hashlib
import json
import math
import os
import platform
import sys
import time
from collections import defaultdict
from fractions import Fraction
from multiprocessing import Pool
from pathlib import Path

import numpy as np
from scipy import signal

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

SR = 48000
PEAK = 0.5
PPM_SET = (-60, -30, -8, 0, 8, 30, 60)
MASTER_SEED = 2026120202
ATTENUATIONS = (0, 10)
SIZES = (16, 64)
CANDIDATES = ("compact-ofdm", "mfsk-s240", "mfsk-s360", "hopped-mfsk", "frame-bearer")
# Per transmission, from the live link (docs/LIVE_LINK.md): 0.1 s lead-in, 0.05 s tail and the
# 0.5 s turn guard before the other side may answer.
OVERHEAD_S = 0.65
DEADLINES_S = (5.0, 10.0, 20.0)
PRIMARY_DEADLINE_S = 10.0
SEQUENCES = 150
TRANSACTIONS = {"beacon-reply": (16, 16), "grant-receipt": (16, 64)}

_CH = {}


def links(split):
    import channels
    if split not in _CH:
        inv = {}
        _CH[split] = (channels.dev_links(inv) if split == "dev" else channels.score_links(inv), inv)
    return _CH[split]


def sessions(split):
    import channels
    return channels.DEV_SESSIONS if split == "dev" else channels.SCORE_SESSIONS


def direction(link):
    return "m2p" if link.endswith("m2p") else "p2m"


def airtime(cand, size, d):
    import bearer
    import clib_core
    import compact_ofdm
    import hopped_mfsk
    if cand == "compact-ofdm":
        return compact_ofdm.G.frame_samples(16 if size <= 16 else 64) / SR
    if cand.startswith("mfsk-"):
        return clib_core.frame_samples(cand.split("-")[1].upper(), size) / SR
    if cand == "hopped-mfsk":
        return hopped_mfsk.frame_samples(16 if size <= 16 else 64) / SR
    return bearer.frame_samples(d) / SR


def tx(cand, msg, d):
    import bearer
    import clib_core
    import compact_ofdm
    import hopped_mfsk
    if cand == "compact-ofdm":
        w = compact_ofdm.encode(msg)
    elif cand.startswith("mfsk-"):
        w = clib_core.encode(cand.split("-")[1].upper(), msg)
    elif cand == "hopped-mfsk":
        w = hopped_mfsk.encode(msg)
    else:
        w = bearer.encode(msg, d)
    return np.asarray(w, float) * (PEAK / np.max(np.abs(w)))


def rx(cand, y, d):
    """Every payload the candidate's blind receiver delivers from y."""
    import bearer
    import clib_core
    import compact_ofdm
    import hopped_mfsk
    if cand == "compact-ofdm":
        return [p for _, p in compact_ofdm.Receiver().receive(y)]
    if cand.startswith("mfsk-"):
        r = clib_core.Receiver(cand.split("-")[1].upper())
        r.push(y)
        out = [m["payload"] for m in r.messages]
        r.close()
        return out
    if cand == "hopped-mfsk":
        return [p for _, p in hopped_mfsk.Receiver().receive(y)]
    p = bearer.decode(y, d)
    return [] if p is None else [p]


def seed(*parts):
    return int.from_bytes(hashlib.sha256(json.dumps([MASTER_SEED, *parts]).encode()).digest()[:8], "big")


def stream(link_key, ch, att, x, s):
    """Received stream for transmitted samples x on one measured link (C3-11's construction)."""
    rng = np.random.default_rng(s)
    lead = int(rng.integers(int(0.25 * SR), int(0.75 * SR)))
    ppm = int(rng.choice(PPM_SET))
    off = int(rng.integers(1 << 30))
    full = np.concatenate([np.zeros(lead), x, np.zeros(SR)])
    y = signal.fftconvolve(full, ch["ir"])[:len(full)] * 10 ** (-att / 20)
    tone = ch["tone"]
    if len(tone):
        o = off % len(tone)
        y = y + np.tile(tone, -(-(len(y) + o) // len(tone)))[o:o + len(y)]
    if ppm:
        exact = Fraction(1_000_000 + ppm, 1_000_000)
        padded = -(-len(y) // exact.denominator) * exact.denominator
        y = signal.resample(np.concatenate([y, np.zeros(padded - len(y))]),
                            padded * exact.numerator // exact.denominator)[:int(round(len(full) * exact))]
    return y, ppm, lead


def run_trial(task):
    split, link_key, att, size, i, cands = task
    ch = links(split)[0][link_key]
    d = direction(link_key)
    s = seed(split, link_key, att, size, i)
    msg = np.random.default_rng([s, 7]).integers(0, 256, size, dtype=np.uint8).tobytes()
    rows = []
    for cand in cands:
        t0 = time.perf_counter()
        y, ppm, lead = stream(link_key, ch, att, tx(cand, msg, d), s)
        got = rx(cand, y, d)
        rows.append(dict(split=split, link=link_key, direction=d, att=att, size=size, trial=i, candidate=cand,
                         ppm=ppm, delivered=msg in got, wrong=sum(1 for p in got if p != msg),
                         receptions=len(got), airtime_s=airtime(cand, size, d),
                         sec=round(time.perf_counter() - t0, 3)))
    return rows


# --------------------------------------------------------------------------- false acquisition
def bearer_scan(x, d):
    """The frame bearer over long audio, every half frame (the preregistered stride). Each window
    holds one frame plus one stride plus 1 s, so a frame starting anywhere lies wholly inside some
    window, and a last window is aligned to the end of the audio (amendment after review round 2:
    run 2's windows of one frame plus 1 s left blind intervals between starts; run 1 also stepped
    by half the window). Returns the start of each window that delivered a control message."""
    import bearer
    stride = bearer.frame_samples(d) // 2
    n = bearer.frame_samples(d) + stride + SR
    starts = list(range(0, max(1, len(x) - n + 1), stride))
    if len(x) > n and starts[-1] != len(x) - n:
        starts.append(len(x) - n)
    return [a for a in starts if bearer.decode(x[a:a + n], d) is not None]


def fa_task(task):
    corpus, cand, d = task
    import channels
    c311 = channels.c311()  # the C3-11 corpora, unchanged
    import bearer
    total, deliveries, detections = 0, 0, 0
    t0 = time.perf_counter()
    for x in c311.fa_segments(corpus):
        x = np.asarray(x, float)
        total += len(x)
        if cand == "frame-bearer":
            deliveries += len(bearer_scan(x, d))
        elif cand.startswith("mfsk-"):
            import clib_core
            r = clib_core.Receiver(cand.split("-")[1].upper())
            r.push(x)
            deliveries += len(r.messages)
            detections += int(r.snapshot().detections)
            r.close()
        else:
            import compact_ofdm
            import hopped_mfsk
            rcv = compact_ofdm.Receiver() if cand == "compact-ofdm" else hopped_mfsk.Receiver()
            deliveries += len(rcv.receive(x))
            detections += rcv.detections
    return dict(corpus=corpus, candidate=cand, direction=d, seconds=total / SR, deliveries=deliveries,
                detections=detections, sec=round(time.perf_counter() - t0, 1))


FA_CORPORA = ("synthesized-white", "synthesized-pink", "retained-room-tone", "retained-bulk-ofdm")


def fa_tasks():
    out = []
    for corpus in FA_CORPORA:
        for cand in CANDIDATES:
            for d in (("m2p", "p2m") if cand == "frame-bearer" else ("any",)):
                out.append((corpus, cand, d if d != "any" else "m2p"))
    return out


# --------------------------------------------------------------------------- run
def harness_hashes():
    files = sorted(HERE.glob("*.py")) + [HERE.parents[0] / "bootstrap_bearer_c3_11" / "spike.py",
                                         HERE.parents[1] / "hw20k" / "rs16.py"]
    return {str(p.relative_to(HERE.parents[2])): hashlib.sha256(p.read_bytes()).hexdigest() for p in files}


def run(a):
    import clib_core
    clib_core.lib()  # build once; workers inherit the path through the environment
    fa_inputs = {}
    if not a.no_fa:
        import channels
        c311 = channels.c311()
        absent = c311.missing_inputs()
        _, fa_meta = c311.fa_tasks()
        gaps = c311.fa_inventory_gaps(fa_meta)
        if abs(fa_meta["retained_bulk_ofdm_s"] - c311.FA_EXPECTED_S["retained-bulk-ofdm"]) > 1.0 / SR:
            gaps.append(f"retained bulk OFDM {fa_meta['retained_bulk_ofdm_s']:.3f} s of "
                        f"{c311.FA_EXPECTED_S['retained-bulk-ofdm']:.3f} s")
        if absent or gaps:
            raise SystemExit(f"false-acquisition corpora incomplete, refusing to score: {absent + gaps}")
        for stem in c311.CROSSCAL + [c311.SELFCAL] + c311.LADDERS:
            fa_inputs[Path(c311.npz(stem)).name] = channels.sha256(c311.npz(stem))
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    out = Path(a.out) / f"{a.split}-{stamp}"
    out.mkdir(parents=True)
    chans, inv = links(a.split)
    meta = {k: {kk: (vv if not isinstance(vv, np.ndarray) else len(vv)) for kk, vv in v.items()} for k, v in chans.items()}
    (out / "manifest.json").write_text(json.dumps(dict(
        split=a.split, trials=a.trials, inputs=inv, links=meta, harness=harness_hashes(), master_seed=MASTER_SEED,
        fa_inputs=fa_inputs, candidates=CANDIDATES, peak=PEAK, ppm_set=PPM_SET, attenuations=ATTENUATIONS, sizes=SIZES,
        overhead_s=OVERHEAD_S, python=sys.version, numpy=np.__version__, machine=platform.platform(),
        started_utc=stamp), indent=1, default=float))
    tasks = [(a.split, lk, att, size, i, CANDIDATES) for lk in sorted(chans) for att in ATTENUATIONS
             for size in SIZES for i in range(a.trials)]
    started = time.time()
    done = 0
    print(f"{len(tasks)} trials x {len(CANDIDATES)} candidates on {a.workers} workers -> {out}", flush=True)
    with Pool(a.workers) as pool, open(out / "trials.jsonl", "w") as fh:
        for rows in pool.imap_unordered(run_trial, tasks, chunksize=2):
            for r in rows:
                fh.write(json.dumps(r) + "\n")
            fh.flush()
            done += 1
            if done % 50 == 0 or done == len(tasks):
                el = time.time() - started
                print(f"[{done}/{len(tasks)}] elapsed {el / 60:.1f} min, about {el / done * (len(tasks) - done) / 60:.1f} "
                      f"min left", flush=True)
        if not a.no_fa:
            fat = fa_tasks()
            with open(out / "false_acquisition.jsonl", "w") as fa:
                for i, r in enumerate(pool.imap_unordered(fa_task, fat)):
                    fa.write(json.dumps(r) + "\n")
                    fa.flush()
                    print(f"[false acquisition {i + 1}/{len(fat)}] {r}", flush=True)
    (out / "done.json").write_text(json.dumps(dict(seconds=time.time() - started)))
    report(out)


# --------------------------------------------------------------------------- report
def wilson(k, n, z=1.959963984540054):
    if n == 0:
        return (float("nan"), float("nan"))
    p = k / n
    d = 1 + z * z / n
    c = (p + z * z / (2 * n)) / d
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return (max(0.0, c - h), min(1.0, c + h))


def sequences(out_pool, back_pool, t_round, limit, give_up_s=None):
    """Observed transaction sequences, each consuming fresh trials in order.

    A round is one request and one reply: a lost request costs the same time as a lost reply,
    because the initiator waits for the reply's slot before retrying. A sequence ends when a
    round delivers both, or as failed (inf) once its elapsed time would pass give_up_s (the
    longest deadline reported), so a candidate that fails often is charged its failures rather
    than dropping out. Sequences stop when either pool is exhausted; an unfinished last sequence
    is not counted."""
    give_up_s = max(DEADLINES_S) if give_up_s is None else give_up_s
    times = []
    i = j = 0
    while len(times) < limit:
        rounds = 0
        while True:
            if (rounds + 1) * t_round > give_up_s + 1e-9:
                times.append(float("inf"))
                break
            if i >= len(out_pool) or j >= len(back_pool):
                return times
            ok_out = out_pool[i]
            i += 1
            ok_back = back_pool[j] if ok_out else False
            if ok_out:
                j += 1
            rounds += 1
            if ok_out and ok_back:
                times.append(rounds * t_round)
                break
    return times


def order_statistic(times, q):
    """The empirical q-quantile (the ceil(q n)-th smallest), inf when it is a sequence that ran
    past the deadline: no interpolation between censored values."""
    if not times:
        return float("nan")
    t = sorted(times)
    return t[max(0, int(np.ceil(q * len(t))) - 1)]


def finite(obj):
    """JSON-safe: an infinite time (a sequence that ran past 20 s) or an undefined figure is null."""
    if isinstance(obj, dict):
        return {k: finite(v) for k, v in obj.items()}
    if isinstance(obj, (list, tuple)):
        return [finite(v) for v in obj]
    if isinstance(obj, float) and not np.isfinite(obj):
        return None
    return obj


def fmt_s(v):
    return "-" if v != v else (">20" if v == float("inf") else f"{v:.2f}")


def report(out):
    out = Path(out)
    import gzip
    plain = out / "trials.jsonl"
    fh = open(plain) if plain.exists() else gzip.open(str(plain) + ".gz", "rt")  # retained runs are gzipped
    rows = [json.loads(line) for line in fh]
    split = rows[0]["split"]
    by = defaultdict(list)
    for r in rows:
        by[(r["candidate"], r["link"], r["att"], r["size"])].append(r)
    for v in by.values():
        v.sort(key=lambda r: r["trial"])
    lines = [f"# Comparison 2 run `{out.name}` ({split} split)", "",
             "Simulated: every message passed through a measured impulse response with retained room tone and a "
             "clock offset. Not an over-the-air result.", ""]
    summary = {}
    links_ = sorted({r["link"] for r in rows})
    lines += ["## Delivery per message, by link (delivered / trials)", "",
              "| Candidate | Size | Airtime s | " + " | ".join(f"{lk} {att} dB" for lk in links_ for att in ATTENUATIONS) +
              " | Wrong payloads |", "|---|---:|---:|" + "---:|" * (len(links_) * len(ATTENUATIONS)) + "---:|"]
    for cand in CANDIDATES:
        for size in SIZES:
            cells, wrong, air = [], 0, None
            for lk in links_:
                for att in ATTENUATIONS:
                    rs = by.get((cand, lk, att, size), [])
                    k = sum(r["delivered"] for r in rs)
                    wrong += sum(r["wrong"] for r in rs)
                    cells.append(f"{k}/{len(rs)}")
                    summary[f"delivery/{cand}/{size}/{lk}/{att}"] = dict(delivered=k, trials=len(rs))
                    if rs:
                        air = air or {}
                        air[direction(lk)] = rs[0]["airtime_s"]
            airs = "/".join(f"{air[d]:.2f}" for d in sorted(air)) if air else "-"
            lines.append(f"| {cand} | {size} | {airs} | " + " | ".join(cells) + f" | {wrong} |")
            summary[f"wrong/{cand}/{size}"] = wrong
    lines += ["", "Airtime is m2p/p2m where they differ (frame bearer: profile 12 / profile 14).", ""]

    lines += ["## Transactions (observed sequences of fresh trials)", "",
              f"Each transmission also costs {OVERHEAD_S} s (live link lead-in, tail and turn guard). "
              f"Up to {SEQUENCES} sequences per cell. Primary endpoint: completed within {PRIMARY_DEADLINE_S:.0f} s, "
              "with the Wilson 95% interval on the observed fraction.", "",
              "| Candidate | Transaction | Session | Initiator | Att dB | Round s | Sequences | Median s | p90 s | "
              + " | ".join(f"within {d:.0f} s" for d in DEADLINES_S) + " | Wilson 95% (primary) |",
              "|---|---|---|---|---:|---:|---:|---:|---:|" + "---:|" * len(DEADLINES_S) + "---|"]
    for cand in CANDIDATES:
        for tname, (s_out, s_back) in TRANSACTIONS.items():
            for sess, (m2p, p2m) in sorted(sessions(split).items()):
                for init in ("mac", "phone"):
                    fwd, back = (m2p, p2m) if init == "mac" else (p2m, m2p)
                    for att in ATTENUATIONS:
                        po = by.get((cand, fwd, att, s_out), [])
                        pb = by.get((cand, back, att, s_back), [])
                        if not po or not pb:
                            continue
                        t_round = po[0]["airtime_s"] + pb[0]["airtime_s"] + 2 * OVERHEAD_S
                        times = sequences([r["delivered"] for r in po], [r["delivered"] for r in pb], t_round,
                                          SEQUENCES)
                        n = len(times)
                        within = [sum(t <= d + 1e-9 for t in times) for d in DEADLINES_S]
                        k = within[DEADLINES_S.index(PRIMARY_DEADLINE_S)]
                        lo, hi = wilson(k, n)
                        med = order_statistic(times, 0.5)
                        p90 = order_statistic(times, 0.9)
                        lines.append(f"| {cand} | {tname} | {sess} | {init} | {att} | {t_round:.2f} | {n} | {fmt_s(med)} | "
                                     f"{fmt_s(p90)} | " + " | ".join(f"{w}/{n}" for w in within) +
                                     f" | {lo:.3f} to {hi:.3f} |")
                        summary[f"txn/{cand}/{tname}/{sess}/{init}/{att}"] = dict(
                            round_s=t_round, sequences=n, median_s=med, p90_s=p90,
                            within={str(d): w for d, w in zip(DEADLINES_S, within)}, wilson=[lo, hi])
    lines.append("")
    fa_path = out / "false_acquisition.jsonl"
    if fa_path.exists():
        fa = [json.loads(line) for line in open(fa_path)]
        lines += ["## False acquisition on negative audio", "",
                  "| Corpus | Candidate | Direction | Audio h | Detections | Deliveries |", "|---|---|---|---:|---:|---:|"]
        for r in sorted(fa, key=lambda r: (r["corpus"], r["candidate"], r["direction"])):
            lines.append(f"| {r['corpus']} | {r['candidate']} | {r['direction'] if r['candidate'] == 'frame-bearer' else '-'} "
                         f"| {r['seconds'] / 3600:.2f} | {r['detections'] if r['candidate'] != 'frame-bearer' else '-'} | "
                         f"{r['deliveries']} |")
            summary[f"fa/{r['corpus']}/{r['candidate']}/{r['direction']}"] = dict(seconds=r["seconds"],
                                                                                  deliveries=r["deliveries"])
        lines.append("")
    (out / "REPORT.md").write_text("\n".join(lines))
    (out / "summary.json").write_text(json.dumps(finite(summary), indent=1, allow_nan=False))
    print("\n".join(lines[:40]))


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--split", choices=("dev", "score"), required=True)
    r.add_argument("--trials", type=int, default=300)
    r.add_argument("--workers", type=int, default=max(1, (os.cpu_count() or 2) - 2))
    r.add_argument("--no-fa", action="store_true")
    r.add_argument("--out", default=str(HERE / "results"))
    p = sub.add_parser("report")
    p.add_argument("results")
    a = ap.parse_args()
    if a.cmd == "run":
        if a.split == "score" and a.trials != 300:
            print("note: the preregistered scored run uses --trials 300", flush=True)
        run(a)
    else:
        report(a.results)


if __name__ == "__main__":
    main()
