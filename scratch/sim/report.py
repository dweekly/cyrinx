"""Tables from the study rows. Every title says SIMULATED."""
import gzip
import json
from collections import defaultdict

from channel import SR
from study import ECHOES, MOTIONS, ON_TIME, RATIOS, SPEEDS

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


def rooms(rows):
    names = {m: "still" if m[0] == "still" else f"{m[0]} {speed_name(m[1])}" for m in MOTIONS}
    by = {(r["cell"]["profile"], (r["cell"]["motion"], r["cell"]["speed"]), r["cell"]["seed"]): r for r in rows}
    profiles, seeds = sorted({k[0] for k in by}), sorted({k[2] for k in by})
    whole = {k: r["ok"] == r["blocks"] for k, r in by.items()}
    table(f"Whole frames in {len(seeds)} random rooms", ["Profile", *names.values()], [
        [p, *(sum(whole[p, m, s] for s in seeds) for m in names)] for p in profiles])
    table("Blocks in the same rooms", ["Profile", *names.values()], [
        [p, *(f"{100 * sum(by[p, m, s]['ok'] for s in seeds) / sum(by[p, m, s]['blocks'] for s in seeds):.0f}%"
              for m in names)] for p in profiles])
    still = MOTIONS[0]
    table("Of the rooms where the frame arrives whole when still, how many also deliver it moving",
          ["Profile", "Whole when still", *list(names.values())[1:]], [
              [p, sum(whole[p, still, s] for s in seeds),
               *(sum(whole[p, m, s] and whole[p, still, s] for s in seeds) for m in MOTIONS[1:])] for p in profiles])
    edges = (-99, -5, 0, 5, 10, 15, 99)
    ratio = {s: by[profiles[0], still, s]["direct_to_reverberant_db"] for s in seeds}
    for p in profiles:
        out = []
        for low, high in zip(edges, edges[1:], strict=False):
            mine = [s for s in seeds if low <= ratio[s] < high and whole[p, still, s]]
            label = f"under {high}" if low == -99 else f"over {low}" if high == 99 else f"{low} to {high}"
            out.append([label, len(mine), *(sum(whole[p, m, s] for s in mine) for m in MOTIONS[1:])])
        table(f"Profile {p}: whole frames by direct sound over reverberation, rooms that work when still",
              ["dB", "Rooms", *list(names.values())[1:]], out)


def devices(rows, flat):
    """The `rooms` rows are the same rooms with a speaker and microphone that treat all frequencies alike."""
    cells = defaultdict(dict)
    for r in rows + flat:
        c = r["cell"]
        cells[c["profile"], c["motion"], c["speed"], c.get("devices", "flat")][c["seed"]] = r["ok"] == r["blocks"]
    out = []
    for p, motion, speed in sorted({k[:3] for k in cells if k[3] != "flat"}, key=lambda k: (k[0], k[2])):
        pairs = [cells[p, motion, speed, d] for d in ("flat", "mac2pixel", "pixel2mac")]
        out.append([p, "still" if motion == "still" else f"{motion} {speed_name(speed)}",
                    *(f"{sum(c.values())}/{len(c)}" for c in pairs)])
    table("Whole frames in the random rooms, by speaker and microphone",
          ["Profile", "Movement", "Flat", "Mac to Pixel", "Pixel to Mac"], out)


def mics(rows, one):
    """The `rooms` rows are the same frames heard by the first microphone alone."""
    whole = lambda some: {(r["cell"]["profile"], r["cell"]["motion"], r["cell"]["speed"], r["cell"]["seed"]):
                          r["ok"] == r["blocks"] for r in some}
    single, double = whole(one), whole(rows)
    out = []
    for p, motion, speed in sorted({k[:3] for k in double}, key=lambda k: (k[0], k[2])):
        keys = [k for k in double if k[:3] == (p, motion, speed)]
        out.append([p, "still" if motion == "still" else f"{motion} {speed_name(speed)}",
                    sum(single[k] for k in keys), sum(double[k] for k in keys),
                    sum(single[k] and not double[k] for k in keys), len(keys)])
    table("Whole frames in the random rooms, with one microphone and with two",
          ["Profile", "Movement", "One", "Two", "Lost by adding the second", "Of"], out)


def held(rows, one, two):
    if not (one and two):
        raise ValueError("the held table needs rooms.jsonl and mics.jsonl beside held.jsonl")
    whole = lambda some, p, motion: sum(r["ok"] == r["blocks"] for r in some
                                        if (r["cell"]["profile"], r["cell"]["motion"]) == (p, motion))
    out = []
    for p in sorted({r["cell"]["profile"] for r in rows}):
        by = [[r for r in rows if r["cell"]["mics"] == m] for m in (1, 2)]
        out.append([p, whole(one, p, "still"), whole(by[0], p, "held"), whole(two, p, "still"), whole(by[1], p, "held")])
    table("Whole frames in 100 random rooms, still and held as at a viewfinder",
          ["Profile", "Still", "Held", "Still, two microphones", "Held, two microphones"], out)


def speaker(rows, clean):
    """The `rooms` rows are the same frames from a speaker that adds nothing."""
    cells = defaultdict(list)
    for r in rows + clean:
        c = r["cell"]
        cells[c["profile"], c["motion"], c["speed"], c.get("speaker_error_db")].append(r["ok"] == r["blocks"])
    errors = sorted({k[3] for k in cells} - {None}, reverse=True)
    out = []
    for p, motion, speed in sorted({k[:3] for k in cells if k[3] is not None}, key=lambda k: (k[0], k[2])):
        out.append([p, "still" if motion == "still" else f"{motion} {speed_name(speed)}",
                    *(f"{sum(c)}/{len(c)}" for c in (cells[p, motion, speed, e] for e in (None, *errors)))])
    table("Whole frames in the random rooms, by the speaker's own error",
          ["Profile", "Movement", "None", *(f"{e} dB below" for e in errors)], out)


def length(rows):
    """Frames cut to fewer data symbols. Blocks per second counts the frame's own sound and nothing between frames."""
    cells = defaultdict(list)
    for r in rows:
        c = r["cell"]
        cells[c["profile"], c["motion"], c["speed"], c["symbols"]].append(r)
    motions = sorted({k[1:3] for k in cells}, key=lambda m: ({"still": 0, "arc": 2}.get(m[0], 1), m[1]))
    names = [m if m in ("still", "held") else f"{m} {speed_name(v)}" for m, v in motions]
    for what, unit, show in (
            ("blocks that arrive", "%", lambda g: f"{100 * sum(r['ok'] for r in g) / sum(r['blocks'] for r in g):.0f}%"),
            ("blocks that arrive per second of sound", "/s",
             lambda g: f"{sum(r['ok'] for r in g) * SR / sum(r['samples'] for r in g):.2f}")):
        out = []
        for p, symbols in sorted({(k[0], k[3]) for k in cells}):
            g = [cells[p, *m, symbols] for m in motions]
            out.append([p, symbols, f"{g[0][0]['samples'] / SR:.2f} s", g[0][0]["blocks"], *map(show, g)])
        table(f"Shorter frames in the random rooms: {what}", ["Profile", "Symbols", "Length", "Blocks", *names], out)


def main(folder):
    for name, show in (("motion", motion), ("timing", timing), ("rooms", rooms)):
        rows = load(folder / f"{name}.jsonl")
        if rows:
            show(rows)
    if rows := load(folder / "devices.jsonl"):
        devices(rows, load(folder / "rooms.jsonl"))
    if rows := load(folder / "mics.jsonl"):
        mics(rows, load(folder / "rooms.jsonl"))
    if rows := load(folder / "held.jsonl"):
        held(rows, load(folder / "rooms.jsonl"), load(folder / "mics.jsonl"))
    if rows := load(folder / "speaker.jsonl"):
        speaker(rows, load(folder / "rooms.jsonl"))
    if rows := load(folder / "length.jsonl"):
        length(rows)
