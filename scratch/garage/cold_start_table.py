#!/usr/bin/env python3
"""Markdown tables of scored cold-start attempts (cold_start.py), from their retained attempt.json files.

Usage: cold_start_table.py BLOCK [DIRECTORY]   e.g. cold_start_table.py b1
Prints one row per attempt in label order, then one summary row per cell. A planned attempt with
no attempt.json is printed as "no record" so that it still counts in the denominator.
"""
import json
from pathlib import Path
import sys

PLAN = {c: 5 for c in "ABCDEFGHIJ"}
LOAD_LIMIT = 24.0
PAIRS = {"A": "Mac with Pixel", "B": "Mac with Moto", "C": "Pixel with Moto",
         "D": "Mac with Pixel", "E": "Mac with Moto", "F": "Pixel with Moto",
         "G": "Mac with Pixel, MFSK 240 ms", "H": "Mac with Moto, MFSK 240 ms",
         "I": "Mac with Pixel, MFSK 120 ms", "J": "Mac with Moto, MFSK 120 ms"}
VOLUME = {c: "as found" for c in "ABCGHIJ"} | {c: "lower" for c in "DEF"}


def fmt(v):
    return "-" if v is None else f"{v:.1f}"


def main():
    block = sys.argv[1]
    cells_planned = sys.argv[3] if len(sys.argv) > 3 else "ABCDEF"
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
    for cell in cells_planned:
        for i in range(1, PLAN[cell] + 1):
            label = f"{block}-{cell}{i}"
            row = cells.setdefault(cell, {"pass": 0, "planned": PLAN[cell], "receipts": [], "stages": [],
                                          "clean": [0, 0], "loaded": [0, 0], "unlogged": [0, 0]})
            if label not in found:
                print(f"| {cell}{i} | {PAIRS[cell]} | {VOLUME[cell]} | no record | | | | | | | |")
                row["stages"].append("no record")
                continue
            name, f = found[label]
            ok = f.get("pass")
            row["pass"] += bool(ok)
            load = (f.get("load_start") or [None])[0]
            bucket = "unlogged" if load is None else "loaded" if load > LOAD_LIMIT else "clean"
            row[bucket][0] += bool(ok)
            row[bucket][1] += 1
            tag = "" if bucket != "loaded" else f" (under load {load:.0f})"
            first = True
            for d, v in f["directions"].items():
                lead = (f"| {cell}{i} | {PAIRS[cell]} | {VOLUME[cell]} | {'pass' if ok else 'FAIL'}{tag} " if first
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
    # Provenance: every attempt must have run the same binaries from an unmodified tree.
    tools = {f.get("mac_tool", {}).get("sha256") for _, f in found.values()} - {None}
    apks = {f.get(k, {}).get("installed_package_apk_sha256") for _, f in found.values()
            for k in ("pixel_provenance", "moto_provenance")} - {None}
    revisions = {f.get("revision") for _, f in found.values()}
    dirty = [lab for lab, (_, f) in found.items() if f.get("tree_dirty")]
    print(f"Provenance over {len(found)} attempts: Mac tool {sorted(tools)}; installed APK {sorted(apks)}; "
          f"commits {sorted(revisions)}; modified Sources/Examples/Apps in {dirty or 'none'}.")
    for cell_set, name in (("ABC", "as found"), ("DEF", "lower")):
        found_t, receipts = [], []
        for lab, (_, f) in found.items():
            if lab.split("-")[1][0] in cell_set:
                for v in f["directions"].values():
                    if v["t_receiver_found_peer"] is not None:
                        found_t.append(v["t_receiver_found_peer"])
                    if v["t_receipt"] is not None:
                        receipts.append(v["t_receipt"])
        if receipts:
            print(f"Volume {name}: peer found at {min(found_t):.1f} to {max(found_t):.1f} s (median "
                  f"{sorted(found_t)[len(found_t) // 2]:.1f}); receipts at {min(receipts):.1f} to "
                  f"{max(receipts):.1f} s (median {sorted(receipts)[len(receipts) // 2]:.1f}), "
                  f"{len(receipts)} receipts.")
    print()
    # Audio health as each end reported it: capture overflows and timestamp gaps, receiver ring
    # overflows, render underruns, capture errors; the passive Mac recorder's status callbacks;
    # and the Mac's load average where it was logged.
    print("| Attempt | Result | Mac capture overflows / gaps | Mac receiver overflows | Mac underrun samples "
          "| Phone receiver overflows | Phone underrun samples | Phone capture errors | Recorder flags "
          "| Load at start, end |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for lab, (_, f) in sorted(found.items()):
        s = f.get("summaries", {})
        mac = s.get("mac", {})
        phones = [v for k, v in s.items() if k != "mac"]

        def ph(key):
            return ", ".join(str(p.get(key, "-")) for p in phones) or "-"
        load = f.get("load_start"), f.get("load_end")
        load_s = "not logged" if load[0] is None else f"{load[0][0]:.0f}, {load[1][0]:.0f}" if load[1] else f"{load[0][0]:.0f}"
        print(f"| {lab.split('-', 1)[1]} | {'pass' if f.get('pass') else 'FAIL'} | "
              f"{mac.get('capture_overflow_calls', '-')} / {mac.get('capture_timestamp_gaps', '-')} | "
              f"{mac.get('receiver_overflows', '-')} | {mac.get('render_underruns', '-')} | "
              f"{ph('snapshot_receiver_overflows')} | {ph('snapshot_render_underruns')} | {ph('capture_errors')} | "
              f"{f.get('mac_recording', {}).get('status_flags', '-')} | {load_s} |")
    print()
    print(f"| Cell | Pair | Volume | Passed by 90 s, all | Load at start <= {LOAD_LIMIT:.0f} | Load above {LOAD_LIMIT:.0f} "
          "| Load not logged | Slowest receipt (s) | Failures |")
    print("|---|---|---|---:|---:|---:|---:|---:|---|")
    for cell, row in cells.items():
        slow = max(row["receipts"]) if row["receipts"] else None

        def frac(b):
            return "-" if not row[b][1] else f"{row[b][0]} of {row[b][1]}"
        print(f"| {cell} | {PAIRS[cell]} | {VOLUME[cell]} | {row['pass']} of {row['planned']} | {frac('clean')} | "
              f"{frac('loaded')} | {frac('unlogged')} | {fmt(slow)} | {'; '.join(row['stages']) or 'none'} |")


if __name__ == "__main__":
    main()
