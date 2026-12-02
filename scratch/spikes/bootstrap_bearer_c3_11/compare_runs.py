#!/usr/bin/env python3
"""Compare two retained C3-11 run directories (non-deciding): trial rows (everything but per-trial
wall time `sec`), delivery outcomes, chunk-invariance deliveries, false-acquisition totals,
per-constraint changes and required-cell beacon totals.

    compare_runs.py RUN_A RUN_B
"""

import gzip
import json
import sys
from collections import Counter


def load(d):
    with gzip.open(f"{d}/trials.jsonl.gz", "rt") as fh:
        rows = {(r["cell"], r["class"], r["trial"], r["config"]): {k: v for k, v in r.items() if k != "sec"}
                for r in map(json.loads, fh)}
    with open(f"{d}/decision.json") as fh:
        dec = json.load(fh)
    with open(f"{d}/chunk_invariance.json") as fh:
        ci = {(c["cell"], c["trial"], c["config"], c["mode"]): (c["whole"], c["chunked"], c["equal"])
              for c in json.load(fh)}
    with open(f"{d}/false_acquisition.json") as fh:
        fa_doc = json.load(fh)
    fa = {}
    for s in fa_doc["segments"]:                 # summed per corpus and configuration, as report() does
        t = fa.setdefault((s["corpus"], s["config"]), [0.0, 0, 0])
        t[0] += s["seconds"]
        t[1] += s["deliveries"]
        t[2] += s["acq_events"]
    with open(f"{d}/cells.json") as fh:
        req = {c["cell"] for c in json.load(fh) if c["required"]}
    return rows, dec, ci, fa, fa_doc["meta"], req


def beacons(rows, req):
    ok, genie = Counter(), Counter()
    for (cell, cls, _, cfg), r in rows.items():
        if cls == "beacon" and cell in req:
            ok[cfg] += r["ok"]
            genie[cfg] += r["genie_ok"]
    return dict(ok), dict(genie)


def main(a, b):
    A, dA, ciA, faA, mA, reqA = load(a)
    B, dB, ciB, faB, mB, reqB = load(b)
    print(f"rows {len(A)} vs {len(B)}; only in A {len(set(A) - set(B))}, only in B {len(set(B) - set(A))}")
    common = sorted(set(A) & set(B))
    for cfg in sorted({k[3] for k in common}):
        ks = [k for k in common if k[3] == cfg]
        fields = Counter(f for k in ks for f in A[k] if A[k][f] != B[k].get(f))
        print(f"  {cfg:17s} changed rows {sum(A[k] != B[k] for k in ks)}, changed delivery outcomes (ok) "
              f"{sum(A[k]['ok'] != B[k]['ok'] for k in ks)}; by field {dict(fields)}")
    print("identical trial rows:", A == B)
    ci_diff = [k for k in sorted(set(ciA) | set(ciB)) if ciA.get(k) != ciB.get(k)]
    print(f"chunk-invariance records changed: {len(ci_diff)}; `equal` changed: "
          f"{[(k, ciA.get(k, [None] * 3)[2], ciB.get(k, [None] * 3)[2]) for k in ci_diff if ciA.get(k, [None] * 3)[2] != ciB.get(k, [None] * 3)[2]]}")
    for k in sorted(set(faA) | set(faB)):
        if faA.get(k) != faB.get(k):
            print(f"  false acquisition {k} (seconds, deliveries, events): {faA.get(k)} vs {faB.get(k)}")
    print("false-acquisition inventory:", mA, "|", mB)
    print("selected:", dA["selected"], "step", dA["decision_step"], "|", dB["selected"], "step", dB["decision_step"])
    for n in dA["per_config"]:
        pa, pb = dA["per_config"][n], dB["per_config"][n]
        print(f"  {n}: changed {({k: (pa[k], pb[k]) for k in pa if pa[k] != pb[k]})}")
    print("required-cell beacons delivered, genie:", beacons(A, reqA), "|", beacons(B, reqB))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
