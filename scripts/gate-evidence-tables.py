#!/usr/bin/env python3
"""Print the Markdown tables of docs/research/gate-evidence-2026-12-01.md from the retained runs.

Reads the JSON written by scripts/gate-evidence-mac.sh (OUT_DIR/mac) and by
scripts/check-android-stream.py --parts gatebench,soak,render (OUT_DIR/android/check-*.json),
and summarizes the Time Profiler trace OUT_DIR/mac/rx-p12-1ch.trace through `xctrace export`.

Usage: gate-evidence-tables.py OUT_DIR
"""
import glob
import json
import math
import collections
import statistics
import subprocess
import sys
from pathlib import Path
import xml.etree.ElementTree as ET

MIB = 2 ** 20


def percentile(values, p):
    """Nearest rank, as the benches use."""
    ordered = sorted(values)
    return ordered[max(0, math.ceil(p / 100 * len(ordered)) - 1)]


def mac(out):
    print("### Mac receiver\n")
    print("| Profile | Channels | Runs | Median RTF | RTF at p95 time | Slowest RTF | Push allocator calls | "
          "Worker allocations / frame | Worker MiB allocated / frame | Context MiB | Peak resident MiB | "
          "Duplicate / missing / reordered |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|")
    for profile in (3, 9, 12, 14):
        for channels in (1, 2):
            path = out / "mac" / f"rx-p{profile}-{channels}ch.json"
            if not path.exists():
                continue
            d = json.loads(path.read_text())
            runs = d["runs_in_order"]
            bad = [sum(r[k] for r in runs) for k in ("duplicates", "missing", "reordered")]
            print(f"| {profile} | {channels} | {d['repeats']} | {d['rtf_median']:.1f}x | {d['rtf_at_p95_time']:.1f}x | "
                  f"{d['rtf_slowest']:.1f}x | {d['push_allocator_calls_total']} | "
                  f"{d['worker_allocations_per_frame_median_run']:.0f} | "
                  f"{d['worker_bytes_per_frame_median_run'] / MIB:.1f} | {runs[0]['context_bytes'] / MIB:.2f} | "
                  f"{d['peak_resident_bytes'] / MIB:.0f} | {bad[0]} / {bad[1]} / {bad[2]} |")
    soak = out / "mac" / "rx-soak-p12-1000.json"
    if soak.exists():
        d = json.loads(soak.read_text())
        run = d["runs_in_order"][0]
        samples = ", ".join(f"{x / MIB:.0f}" for x in run["footprint_every_100_frames_bytes"])
        print(f"\nMac soak, profile 12 mono: {run['delivered']} delivered of {d['frames']}, {run['complete']} with every "
              f"block valid, duplicates {run['duplicates']}, missing {run['missing']}, reordered {run['reordered']}; "
              f"{d['audio_s']:.0f} s of audio at {d['rtf_median']:.1f}x; push allocator calls "
              f"{d['push_allocator_calls_total']}; footprint every 100 frames (MiB): {samples}.")
    print("\n### Mac transmitter render, null sink\n")
    print("| Profile | Buffer | Calls | Median ns | p95 ns | p99.9 ns | Max ns | Deadline ms | Max / deadline | "
          "Render allocator calls | Underrun samples | Messages |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|")
    for profile in (3, 12):
        for buffer in (256, 512):
            path = out / "mac" / f"tx-p{profile}-b{buffer}.json"
            if not path.exists():
                continue
            d = json.loads(path.read_text())
            print(f"| {profile} | {buffer} | {d['render_calls']} | {d['render_ns_median']} | {d['render_ns_p95']} | "
                  f"{d['render_ns_p999']} | {d['render_ns_max']} | {d['deadline_ns'] / 1e6:.2f} | "
                  f"{d['max_over_deadline']:.5f} | {d['render_allocator_calls']} | {d['underrun_samples']} | "
                  f"{d['messages_completed']} |")


def android(out):
    # Each part comes from the newest report (by modification time) that contains it.
    reports = sorted(glob.glob(str(out / "android" / "check-*.json")), key=lambda p: Path(p).stat().st_mtime)
    if not reports:
        return
    loaded = [(Path(p).name, json.loads(Path(p).read_text())) for p in reports]
    d, sources = {}, {}
    for name, report in loaded:
        for part in ("gatebench", "soak", "render"):
            if part in report:
                d[part] = report[part]
                sources[part] = f"report `{name}`, revision {report['revision'][:7]}, started {report['started']}"
        d["phones"] = report["phones"]
    for part, source in sources.items():
        print(f"- {part}: {source}")
    print("\n### Android receiver\n")
    for serial, phone in d["phones"].items():
        identity = phone.get("identity", {})
        print(f"- {phone['model']} `{serial}`: {identity.get('ro.build.fingerprint')}, SoC "
              f"{identity.get('ro.soc.manufacturer')} {identity.get('ro.soc.model')}, {phone['abi']}")
    print("\n| Phone | Profile | Channels | Runs with correct deliveries | Runs with allocation counts read | Median RTF | RTF at p95 time | Slowest RTF | Median wall RTF | "
          "Worker CPU s (median) | Process CPU s (median) | Capture-thread allocations | Worker allocations / frame | "
          "Peak VmHWM MiB | Native heap alloc MiB (max sample) | Thermal before -> after | Foreground load seen |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    rows = d.get("gatebench", [])
    keys = sorted({(r["model"], r["profile"], r["channels"]) for r in rows}, key=lambda k: (k[0], k[1], k[2]))
    for model, profile, channels in keys:
        group = [r for r in rows if (r["model"], r["profile"], r["channels"]) == (model, profile, channels)]
        rtf = [r["rtf_worker_cpu"] for r in group]
        cpu = [r["worker_cpu_s"] for r in group]
        audio = group[0]["audio_s"]
        slow95 = audio / percentile(cpu, 95)
        heap = max((h["heap_alloc"] for r in group for h in r["process"]["native_heap"]), default=0)
        thermal = sorted({f"{r['before']['thermal']['status']}->{r['thermal_after']['status']}" for r in group})
        busy = sorted({b["name"].split(":")[0] for r in group for b in r["before"]["load"]["busy_over_10_percent"]})
        process_cpu = [r["process"]["process_cpu_s"] for r in group if r["process"]["process_cpu_s"] is not None]
        delivered = sum(not r["parity_failures"] and r["delivery"]["duplicates"] == r["delivery"]["missing"]
                        == r["delivery"]["reordered"] == r["delivery"]["unknown"] == r["delivery"]["gaps"] == 0
                        for r in group)
        read = [r for r in group if r["alloc_probe"]["available"]]
        capture = str(sum(r["capture_allocations"] for r in read)) if read else "not read"
        worker = f"{statistics.median(r['worker_allocations_per_frame'] for r in read):.0f}" if read else "not read"
        print(f"| {model} | {profile} | {channels} | {delivered}/{len(group)} | {len(read)}/{len(group)} | "
              f"{statistics.median(rtf):.1f}x | {slow95:.1f}x | {min(rtf):.1f}x | "
              f"{statistics.median(r['rtf_wall'] for r in group):.1f}x | {statistics.median(cpu):.2f} | "
              f"{statistics.median(process_cpu):.2f} | {capture} | {worker} | "
              f"{max(r['process']['vm_hwm_bytes'] for r in group) / MIB:.0f} | {heap / MIB:.1f} | "
              f"{', '.join(thermal)} | {', '.join(busy) or 'none'} |")
    if d.get("soak"):
        print("\n| Phone | Delivered | Duplicate / missing / reordered / gap | Frames with a lost block | Elapsed s | "
              "Worker RTF | VmRSS MiB, min to max | VmRSS, last third minus middle third | "
              "Native heap allocated MiB, sampled | Capture-thread allocator calls | Worker allocations per frame | "
              "CPU s: worker / capture / app main thread |")
        print("|---|---|---|---|---|---|---|---|---|---|---|---|")
    for r in d.get("soak", []):
        rss = r["process"]["vm_rss_bytes"]
        heap = [h["heap_alloc"] / MIB for h in r["process"]["native_heap"]]
        probe = r["alloc_probe"]
        threads = probe["threads"]
        if probe["available"]:
            capture = str(sum(t["allocations"] + t["frees"] for t in threads if t["thread"].startswith("cyrinx-rx-captu")))
            worker_calls = sum(t["allocations"] for t in threads if t["thread"].startswith("cyrinx-rx-worke"))
            worker_bytes = sum(t["bytes"] for t in threads if t["thread"].startswith("cyrinx-rx-worke"))
            worker = f"{worker_calls / r['frames_sent']:.0f} ({worker_bytes / r['frames_sent'] / MIB:.1f} MiB)"
        else:
            capture = worker = "not read"
        cpu = r["process"]["thread_cpu_s"]
        def thread(prefix):
            return sum(v for k, v in cpu.items() if k.startswith(prefix))
        main = sum(v for k, v in cpu.items() if k.split(":")[1] == str(r["process"]["pid"]))
        dl = r["delivery"]
        print(f"| {r['model']} | {dl['delivered']} of {r['frames_sent']} | {dl['duplicates']} / {dl['missing']} / "
              f"{dl['reordered']} / {dl['gaps']} | {r['incomplete_frames']} | {r['wall_s']:.0f} | "
              f"{r['rtf_worker_cpu']:.1f}x | {min(rss) / MIB:.0f} to {max(rss) / MIB:.0f} | "
              f"{r['rss_last_third_minus_middle_third_bytes'] / MIB:+.1f} MiB | {min(heap):.1f} to {max(heap):.1f} | "
              f"{capture} | {worker} | {thread('cyrinx-rx-worke'):.1f} / {thread('cyrinx-rx-captu'):.1f} / {main:.1f} |")
    if d.get("render"):
        print("\n### Android transmitter writer loop, null sink\n")
        print("| Phone | Profile | Messages completed | Write frames | Deadline ms | Calls with signal | Median us | p95 us | "
              "p99.9 us | Max us, signal | Max us, all calls | Max / deadline, all calls | Writer allocator calls | "
              "Underrun samples | Writer CPU s | Thermal before -> after |")
        print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
        for r in d["render"]:
            t = r["summary"]["render_timing"]
            s = t["signal"]
            report = r["summary"]["report"]
            snap = report.get("snapshot") or {}
            writer = str(r["writer_allocations"]) if r["alloc_probe"]["available"] else "not read"
            print(f"| {r['model']} | {r['profile']} | {r['summary']['completed']} | {t['write_frames']} | "
                  f"{t['deadline_ns'] / 1e6:.2f} | {s['calls']} | {s['median_ns'] / 1e3:.1f} | {s['p95_ns'] / 1e3:.1f} | "
                  f"{s['p999_ns'] / 1e3:.1f} | {s['max_ns'] / 1e3:.1f} | {t['all']['max_ns'] / 1e3:.1f} | "
                  f"{t['all']['max_over_deadline']:.4f} | {writer} | {snap.get('underrunSamples')} | "
                  f"{report['render_cpu_ns'] / 1e9:.2f} | {r['before']['thermal']['status']} -> "
                  f"{r['thermal_after']['status']} |")

def trace_summary(trace):
    """Leaf functions and inclusive C-core entry points over every sample of a Time Profiler trace."""
    if not trace.exists():
        return
    xpath = '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'
    exported = subprocess.run(["xcrun", "xctrace", "export", "--input", str(trace), "--xpath", xpath],
                              capture_output=True, check=True).stdout
    root = ET.fromstring(exported)
    frames = {el.get("id"): el.get("name") for el in root.iter("frame") if el.get("id") and el.get("name")}
    stacks = {bt.get("id"): [f.get("name") or frames.get(f.get("ref"), "?") for f in bt.findall("frame")]
              for bt in root.iter("tagged-backtrace") if bt.get("id")}
    leaf, inclusive, total = collections.Counter(), collections.Counter(), 0
    for row in root.iter("row"):
        bt = row.find("tagged-backtrace")
        stack = stacks.get(bt.get("id") or bt.get("ref")) if bt is not None else None
        if not stack:
            continue
        total += 1
        leaf[stack[0]] += 1
        for name in set(stack):
            if name.startswith(("cyrinx_", "kiss")):
                inclusive[name] += 1
    print(f"\nTime Profiler, {trace.name}: {total} samples")
    for label, counter in (("leaf", leaf), ("inclusive", inclusive)):
        for name, count in counter.most_common(8):
            print(f"- {label} {100 * count / total:.1f}% `{name}`")


def main():
    out = Path(sys.argv[1]).expanduser()
    mac(out)
    trace_summary(out / "mac" / "rx-p12-1ch.trace")
    android(out)


if __name__ == "__main__":
    main()
