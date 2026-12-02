#!/usr/bin/env python3
"""Compare two retained C3-11 run directories (non-deciding): per-trial outcome differences,
chunk-invariance and false-acquisition differences, per-constraint changes and required-cell
beacon totals. Per-trial wall time (`sec`) is ignored.

    compare_runs.py RUN_A RUN_B
"""

import gzip
import json
import sys
from collections import Counter

FIELDS = ("ok", "n_deliveries", "wrong", "genie_ok", "start_err", "latency_ms", "acq_events", "ppm")


def load(d):
    with gzip.open(f"{d}/trials.jsonl.gz", "rt") as fh:
        rows = {(r["cell"], r["class"], r["trial"], r["config"]): r for r in map(json.loads, fh)}
    with open(f"{d}/decision.json") as fh:
        dec = json.load(fh)
    with open(f"{d}/chunk_invariance.json") as fh:
        ci = {(c["cell"], c["trial"], c["config"], c["mode"]): c["equal"] for c in json.load(fh)}
    with open(f"{d}/false_acquisition.json") as fh:
        fa = json.load(fh)
    with open(f"{d}/cells.json") as fh:
        req = {c["cell"] for c in json.load(fh) if c["required"]}
    return rows, dec, ci, fa, req


def beacons(rows, req):
    ok, genie = Counter(), Counter()
    for (cell, cls, _, cfg), r in rows.items():
        if cls == "beacon" and cell in req:
            ok[cfg] += r["ok"]
            genie[cfg] += r["genie_ok"]
    return dict(ok), dict(genie)


def main(a, b):
    A, dA, ciA, faA, reqA = load(a)
    B, dB, ciB, faB, reqB = load(b)
    print(f"rows {len(A)} vs {len(B)}; same trial keys: {set(A) == set(B)}")
    diff, ex = Counter(), {}
    for k in sorted(set(A) & set(B)):
        for f in FIELDS:
            if A[k].get(f) != B[k].get(f):
                diff[(f, k[3])] += 1
                ex.setdefault((f, k[3]), []).append((k, A[k].get(f), B[k].get(f)))
    for (f, c), n in sorted(diff.items()):
        print(f"  {f:13s} {c:17s} differs in {n} rows; e.g. {ex[(f, c)][:2]}")
    print("identical trial rows:", not diff)
    print("chunk-invariance differences:", [(k, ciA.get(k), ciB.get(k)) for k in sorted(set(ciA) | set(ciB))
                                            if ciA.get(k) != ciB.get(k)])
    seg = {(s["corpus"], s["config"]): (s["seconds"], s["deliveries"], s["acq_events"]) for s in faB["segments"]}
    for s in faA["segments"]:
        if (s["seconds"], s["deliveries"], s["acq_events"]) != seg.get((s["corpus"], s["config"])):
            print(f"  false acquisition {s['corpus']}/{s['config']}: "
                  f"{(s['seconds'], s['deliveries'], s['acq_events'])} vs {seg.get((s['corpus'], s['config']))}")
    print("false-acquisition inventory:", faA["meta"], "|", faB["meta"])
    print("selected:", dA["selected"], "step", dA["decision_step"], "|", dB["selected"], "step", dB["decision_step"])
    for n in dA["per_config"]:
        pa, pb = dA["per_config"][n], dB["per_config"][n]
        print(f"  {n}: changed {({k: (pa[k], pb[k]) for k in pa if pa[k] != pb[k]})}")
    print("required-cell beacons delivered, genie:", beacons(A, reqA), "|", beacons(B, reqB))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
