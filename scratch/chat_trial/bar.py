"""Judges a series of cold runs of one short text each way (chat_trial.py --bar). Reads kept files only."""
import csv, hashlib, json, statistics
from pathlib import Path
from apple_ends import read_result

SERIES, NEEDED = 10, 9  # the bar for 3.0: 9 of 10 runs. Another number of runs is no series; nothing is scaled.
LIMIT_S = 60  # both texts confirmed within this time of the second app's start
ROLES = ("first", "second")


def envelope(message_id, sender_id, sequence, text):
    """Chat envelope v1 (Apps/Chat/ENVELOPE.md)."""
    body, sender = text.encode(), bytes.fromhex(sender_id)
    return (bytes([1, 1, 0]) + bytes.fromhex(message_id) + bytes([len(sender)]) + sender
            + int(sequence).to_bytes(8, "big") + len(body).to_bytes(2, "big") + body)


def began(result, phone):
    """When that end's session began, by this Mac's clock; None if its clock is unknown or jumped."""
    before, after = phone.get("clock_before"), phone.get("clock_after")
    if not before or not after or "started_unix_ms" not in result:
        return None
    if abs(after["offset_s"] - before["offset_s"]) > (before["round_trip_s"] + after["round_trip_s"]) / 2 + 0.1:
        return None
    return result["started_unix_ms"] / 1000 - (before["offset_s"] + after["offset_s"]) / 2


def score(folder):
    """One run. `problems` fail the run; `broken` fail the whole series."""
    folder = Path(folder)
    facts = json.loads((folder / "facts.json").read_text())
    plan, phones = facts["plan"], facts["phones"]
    ends = {r: read_result(folder / f"{r}.result.json") for r in ROLES}
    second_start = phones["second"].get("started_mac_s")
    problems, undelivered, changed, unchecked, confirmed, connected = [], [], [], [], {}, {}
    if facts.get("stopped"):
        problems.append(f"not finished: {facts['stopped']}")
    problems += facts.get("errors") or []
    for role, other in (ROLES, ROLES[::-1]):
        me, end, there = plan[role], ends[role], ends[other]
        confirmed[role] = connected[role] = None
        if not end:
            problems.append(f"{me}: no usable result")
            continue
        zero = began(end, phones[role])
        def after_start(seconds):
            return None if None in (zero, seconds, second_start) else zero + seconds - second_start
        connected[role] = after_start(end.get("connected_s"))
        messages = end.get("messages") or []
        sent = [m for m in messages if m["direction"] == "outgoing"]
        arrived = {m["message_id"]: m for m in there.get("messages") or [] if m["direction"] == "incoming"}
        if len(sent) != 1:
            problems.append(f"{me}: sent {len(sent)} texts instead of one"
                            + (f" ({end.get('failure') or end.get('error')})" if end.get("failure") or end.get("error") else ""))
        for m in sent:
            got, short = arrived.get(m["message_id"]), m["message_id"][:8]
            asked = plan["text"][role]
            if end.get("local_wire_id") and hashlib.sha256(envelope(
                    m["message_id"], end["local_wire_id"], m.get("sequence", 0), asked)).hexdigest() != m.get("envelope_sha256"):
                changed.append(f"{me}: text {short} is not the text it was told to send")
            if got and (not m.get("envelope_sha256") or m["envelope_sha256"] != got.get("envelope_sha256")):
                changed.append(f"{me}: text {short} arrived changed at the {plan[other]}")
            if m["status"] != "delivered":
                problems.append(f"{me}: its text is {m['status']}" + (f" ({m['failure_reason']})" if m.get("failure_reason") else ""))
                continue
            if not there:
                unchecked.append(f"{me}: text {short} is reported delivered, but the {plan[other]} left no result to compare")
            elif not got:
                undelivered.append(f"{me}: text {short} is reported delivered, but is not in the result of the {plan[other]}")
            at = after_start(next((i["ended_s"] for i in end.get("timeline") or [] if i["id"] == m["message_id"]), None))
            confirmed[role] = at
            if at is None:
                problems.append(f"{me}: the time of its receipt is unknown")
            elif at > LIMIT_S:
                problems.append(f"{me}: confirmed only after {at:.1f} s")
        strangers = set(arrived) - {m["message_id"] for m in sent}
        if strangers:
            problems.append(f"{plan[other]}: received {len(strangers)} texts that the {me} did not send")
    problems += unchecked
    broken = undelivered + changed
    verdict = {"run": plan["run"], "first": plan["first"], "second": plan["second"], "pass": not problems and not broken,
               "connected_s": connected, "confirmed_s": confirmed, "problems": problems, "broken": broken,
               "undelivered": undelivered, "changed": changed, "unchecked": unchecked,
               "volume": {plan[r]: phones[r].get("volume_after") or (phones[r].get("before") or {}).get("volume") for r in ROLES},
               "app_sha256": {plan[r]: phones[r].get("apk_sha256") for r in ROLES}, "folder": str(folder)}
    (folder / "verdict.json").write_text(json.dumps(verdict, indent=1) + "\n")
    return verdict


def seconds(value):
    return "" if value is None else f"{value:.1f}"


def both(v):
    """When the later of the two texts was confirmed."""
    times = v["confirmed_s"].values()
    return None if None in times else max(times)


def write_csv(path, verdicts):
    with open(path, "w", newline="") as out:
        table = csv.writer(out)
        table.writerow(["run", "first", "second", "pass", "first_connected_s", "second_connected_s", "first_confirmed_s",
                        "second_confirmed_s", "both_confirmed_s", "first_volume", "second_volume", "problems", "series_breakers"])
        for v in verdicts:
            table.writerow([v["run"], v["first"], v["second"], v["pass"], *(seconds(v["connected_s"][r]) for r in ROLES),
                            *(seconds(v["confirmed_s"][r]) for r in ROLES), seconds(both(v)),
                            v["volume"][v["first"]], v["volume"][v["second"]], "; ".join(v["problems"]), "; ".join(v["broken"])])


def show_run(v):
    print(f"run {v['run']:2}  {v['first']} then {v['second']}: {'PASS' if v['pass'] else 'FAIL'}  confirmed "
          + ", ".join(f"{v[r]} {seconds(v['confirmed_s'][r]) or '-'} s" for r in ROLES)
          + "  connected " + ", ".join(f"{seconds(v['connected_s'][r]) or '-'}" for r in ROLES) + " s", flush=True)
    for word, lines in (("", v["problems"]), ("SERIES FAILS: ", v["broken"])):
        for line in lines:
            print(f"        {word}{line}")


def judged(verdicts, planned):
    """Whether the bar was met (None: not a series that can meet it), and that in one line."""
    passed = sum(v["pass"] for v in verdicts)
    lost, changed, unchecked = (sum(len(v[k]) for v in verdicts) for k in ("undelivered", "changed", "unchecked"))
    found = [f"{lost} false deliveries" if lost else "no false delivery", f"{changed} changed texts" if changed else "no changed text"]
    if unchecked:
        found.append(f"{unchecked} deliveries that could not be checked")
    if len(verdicts) < planned:
        found.append(f"{planned - len(verdicts)} runs not done")
    words = f"{passed} of {planned}, {NEEDED} needed, " + ", ".join(found)
    if lost or changed:
        return False, "NOT MET: " + words
    if planned != SERIES:
        return None, f"NO FULL SERIES: {passed} of {planned} passed, " + ", ".join(found) + f"; the bar is {NEEDED} of {SERIES} runs"
    met = passed >= NEEDED and len(verdicts) == planned
    return met, ("MET: " if met else "NOT MET: ") + words


def summary(verdicts, planned, about, why):
    passed = [v for v in verdicts if v["pass"]]
    times = sorted(both(v) for v in passed)
    broken = [f"run {v['run']}: {b}" for v in verdicts for b in v["broken"]]
    met, verdict = judged(verdicts, planned)
    return {"met": met, "verdict": verdict, "planned": planned, "done": len(verdicts), "passed": len(passed), "stopped": why,
            "both_confirmed_s": times, "median_s": statistics.median(times) if times else None,
            "series_breakers": broken, "changed_apps": len({json.dumps(v["app_sha256"], sort_keys=True) for v in verdicts}) > 1,
            **about, "runs": verdicts}


def show_summary(s):
    print(f"\n{s['passed']} of {s['planned']} runs passed (both texts confirmed within {LIMIT_S} s of the second app's start)")
    if s["done"] < s["planned"]:
        print(f"  {s['planned'] - s['done']} runs were not done; they count as not passed")
    if s["both_confirmed_s"]:
        print("  seconds until both were confirmed, passed runs: " + ", ".join(map(seconds, s["both_confirmed_s"]))
              + f"; middle {seconds(s['median_s'])}")
    for line in s["series_breakers"]:
        print(f"  THE SERIES FAILS: {line}")
    if s["changed_apps"]:
        print("  the apps were not the same in all runs")
    print(f"  room: {s['room']}; distance: {s['distance']}; commit: {s['commit']}")
    if s["stopped"]:
        print(f"  STOPPED: {s['stopped']}")
