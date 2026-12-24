"""Tables from the study rows. Every title says SIMULATED."""
import gzip
import json
from collections import defaultdict

from study import ECHOES, ON_TIME, RATIOS, SPEEDS

RULE_ORDER = ("strongest", "0.50", "0.35", "0.25", "0.15", "two-candidate", "best arrival", "streaming 0.35")


def load(path):
    packed = path.with_name(path.name + ".gz")
    if path.exists():
        text = path.read_text()
    elif packed.exists():
        text = gzip.decompress(packed.read_bytes()).decode()
    else:
        return []
    rows = [json.loads(line) for line in text.splitlines()[1:]]
    if any(r["evidence_class"] != "simulated:synthetic" for r in rows):
        raise ValueError(f"{path}: a row is not labelled simulated:synthetic")
    return rows


def table(title, head, rows):
    print(f"\n### {title} (SIMULATED)\n")
    print("| " + " | ".join(head) + " |")
    print("|" + " --- |" * len(head))
    for row in rows:
        print("| " + " | ".join(str(c) for c in row) + " |")


def speed_name(v):
    return "still" if v == 0 else f"{v * 1000:g} mm/s"


def motion(rows):
    whole = lambda r, k="shipped": r["ok"][k] == r["blocks"]
    for kind in ("echo", "apart", "sway", "together"):
        cells = defaultdict(list)
        for r in rows:
            if r["cell"]["kind"] == kind:
                cells[r["cell"]["profile"], r["cell"]["speed"]].append(whole(r))
        profiles = sorted({p for p, _ in cells})
        table(f"Whole frames, `{kind}` movement, all echo strengths", ["Profile"] + [speed_name(v) for v in SPEEDS],
              [[p] + [f"{sum(cells[p, v])}/{len(cells[p, v])}" for v in SPEEDS] for p in profiles])
    out = []
    for p in profiles:
        line = [p]
        for v in SPEEDS[1:]:
            lost = [g for g in ECHOES if not all(
                whole(r) for r in rows if (r["cell"]["kind"], r["cell"]["profile"], r["cell"]["speed"],
                                           r["cell"]["gain"]) == ("echo", p, v, g))]
            line.append(min(lost) if lost else "none lost")
        out.append(line)
    table("Weakest moving echo, relative to the direct sound, that lost any block", ["Profile"] + [
        speed_name(v) for v in SPEEDS[1:]], out)
    stages = defaultdict(int)
    for r in rows:
        stages[r["stage"]] += 1
    table("What the failures were attributed to", ["Stage", "Conditions"], sorted(stages.items()))
    compare = []
    for p in profiles:
        mine = [r for r in rows if r["cell"]["profile"] == p]
        compare.append([p] + [sum(whole(r, k) for r in mine) for k in ("released", "clock-corrected")] + [len(mine)])
    table("Whole frames by receiver, all movements", ["Profile", "Released", "Clock-corrected", "Of"], compare)


def timing(rows):
    rules = [n for n in RULE_ORDER if n in rows[0]["ok"]]
    for snr in sorted({r["cell"]["snr"] for r in rows}):
        mine = [r for r in rows if r["cell"]["snr"] == snr]
        out = []
        for name in rules:
            errors = [r["lock_error"].get(name) for r in mine] if name in rows[0]["lock_error"] else None
            timing_columns = ["", "", ""] if errors is None else [
                sum(e is not None and e > ON_TIME for e in errors),
                sum(e is not None and e < -ON_TIME for e in errors), sum(e is None for e in errors)]
            out.append([name, *timing_columns, sum(r["ok"][name] == r["blocks"] for r in mine),
                        f"{100 * sum(r['ok'][name] for r in mine) / sum(r['blocks'] for r in mine):.1f}%"])
        table(f"Timing rules at {snr} dB, {len(mine)} conditions", [
            "Rule", "Late", "Early", "No lock", "Whole frames", "Blocks"], out)
    extra = [r for r in rows if len(r["stream_frames"]) > 1]
    print(f"\nThe streaming receiver delivered more than one frame for the one sent in {len(extra)} of {len(rows)} "
          f"conditions; in {sum(r['ok']['streaming 0.35'] == r['blocks'] for r in extra)} of those one was whole, and in "
          f"{sum(r['stream_frames'][0] == 0 for r in extra)} the first had no valid block.")
    top = [r for r in rows if r["cell"]["snr"] == max(q["cell"]["snr"] for q in rows)]
    table("Whole frames by early-to-late ratio, least noise", ["Rule"] + [str(q) for q in RATIOS], [
        [name] + [f"{sum(r['ok'][name] == r['blocks'] for r in top if r['cell']['ratio'] == q)}"
                  f"/{sum(r['cell']['ratio'] == q for r in top)}" for q in RATIOS] for name in rules])
    delays = sorted({r["cell"]["delay"] for r in top})
    table("Whole frames by delay of the later arrival in samples, least noise", ["Rule"] + [str(d) for d in delays], [
        [name] + [f"{sum(r['ok'][name] == r['blocks'] for r in top if r['cell']['delay'] == d)}"
                  f"/{sum(r['cell']['delay'] == d for r in top)}" for d in delays] for name in rules])


def main(folder):
    for name, show in (("motion", motion), ("timing", timing)):
        rows = load(folder / f"{name}.jsonl")
        if rows:
            show(rows)
