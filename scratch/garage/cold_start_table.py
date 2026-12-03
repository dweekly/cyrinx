#!/usr/bin/env python3
"""Markdown tables of scored cold-start attempts (cold_start.py), from their retained attempt.json files.

Usage: cold_start_table.py BLOCK [DIRECTORY]   e.g. cold_start_table.py b1
Prints one row per attempt in label order, then one summary row per cell. A planned attempt with
no attempt.json is printed as "no record" so that it still counts in the denominator.
"""
import json
from pathlib import Path
import sys

PLAN = {c: 5 for c in "ABCDEF"}
PAIRS = {"A": "Mac with Pixel", "B": "Mac with Moto", "C": "Pixel with Moto",
         "D": "Mac with Pixel", "E": "Mac with Moto", "F": "Pixel with Moto"}
VOLUME = {c: "as found" for c in "ABC"} | {c: "lower" for c in "DEF"}


def fmt(v):
    return "-" if v is None else f"{v:.1f}"


def main():
    block = sys.argv[1]
    root = Path(sys.argv[2] if len(sys.argv) > 2 else
                Path.home() / "dev/cyrinx-artifacts/garage/coldstart-20261202")
    found = {}
    for path in sorted(root.glob(f"{block}-*/attempt.json")):
        facts = json.loads(path.read_text())
        found[facts["label"]] = (path.parent.name, facts)
    print("| Attempt | Pair | Volume | Result | Direction | Found peer (s) | Connected (s) | Message in (s) "
          "| Receipt (s) | Stage | Archive |")
    print("|---|---|---|---|---|---:|---:|---:|---:|---|---|")
    cells = {}
    for cell in "ABCDEF":
        for i in range(1, PLAN[cell] + 1):
            label = f"{block}-{cell}{i}"
            row = cells.setdefault(cell, {"pass": 0, "planned": PLAN[cell], "receipts": [], "stages": []})
            if label not in found:
                print(f"| {cell}{i} | {PAIRS[cell]} | {VOLUME[cell]} | no record | | | | | | | |")
                row["stages"].append("no record")
                continue
            name, f = found[label]
            ok = f.get("pass")
            row["pass"] += bool(ok)
            first = True
            for d, v in f["directions"].items():
                lead = (f"| {cell}{i} | {PAIRS[cell]} | {VOLUME[cell]} | {'pass' if ok else 'FAIL'} " if first
                        else "| | | | ")
                print(lead + f"| {d} | {fmt(v['t_receiver_found_peer'])} | {fmt(v['t_receiver_connected'])} | "
                      f"{fmt(v['t_received'])} | {fmt(v['t_receipt'])} | {v['stage']} | "
                      f"{'`' + name + '`' if first else ''} |")
                first = False
                if v["t_receipt"] is not None:
                    row["receipts"].append(v["t_receipt"])
                if v["stage"] != "pass":
                    row["stages"].append(f"{d}: {v['stage']}")
    print()
    print("| Cell | Pair | Volume | Passed by 90 s | Slowest receipt (s) | Failures |")
    print("|---|---|---|---:|---:|---|")
    for cell, row in cells.items():
        slow = max(row["receipts"]) if row["receipts"] else None
        print(f"| {cell} | {PAIRS[cell]} | {VOLUME[cell]} | {row['pass']} of {row['planned']} | {fmt(slow)} | "
              f"{'; '.join(row['stages']) or 'none'} |")


if __name__ == "__main__":
    main()
