#!/usr/bin/env python3
"""Post hoc, not part of the decision: how much extra attenuation each candidate tolerates on
the scoring links (the scored run used only 0 and 10 dB, where compact OFDM lost nothing).

Same trial construction as spike.py (same seeds scheme, a different attenuation set and trial
count). Writes one JSON line per trial to OUT and prints a table.

Usage: explore_post_hoc.py OUT [--trials 60] [--workers 10]
"""
import argparse
import json
from collections import defaultdict
from multiprocessing import Pool

import spike

ATT = (20, 30, 40)
CANDS = ("compact-ofdm", "mfsk-s360", "hopped-mfsk", "frame-bearer")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--trials", type=int, default=60)
    ap.add_argument("--workers", type=int, default=10)
    a = ap.parse_args()
    import clib_core
    clib_core.lib()
    chans, _ = spike.links("score")
    tasks = [("score", lk, att, 16, i, CANDS) for lk in sorted(chans) for att in ATT for i in range(a.trials)]
    tab = defaultdict(lambda: [0, 0])
    with Pool(a.workers) as pool, open(a.out, "w") as fh:
        for rows in pool.imap_unordered(spike.run_trial, tasks, chunksize=2):
            for r in rows:
                fh.write(json.dumps(r) + "\n")
                tab[(r["candidate"], r["link"], r["att"])][0] += r["delivered"]
                tab[(r["candidate"], r["link"], r["att"])][1] += 1
    links = sorted(chans)
    print("| Candidate (16 bytes) | " + " | ".join(f"{lk} +{att} dB" for lk in links for att in ATT) + " |")
    print("|---|" + "---:|" * (len(links) * len(ATT)))
    for c in CANDS:
        print(f"| {c} | " + " | ".join(f"{tab[(c, lk, att)][0]}/{tab[(c, lk, att)][1]}" for lk in links for att in ATT)
              + " |")


if __name__ == "__main__":
    main()
