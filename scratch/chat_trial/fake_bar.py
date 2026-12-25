"""What two pretend ends of a --bar run write. FAKE_RUNS: what goes wrong in run 1, 2, ... (good when absent)."""
import hashlib, json, os, re, time
from bar import envelope
IPHONE = "1f1f1f1f"


def result(folder, me, text, clock_ahead):
    run = int(re.search(r"run (\d+)", text).group(1))
    modes = os.environ.get("FAKE_RUNS", "").split(",")
    mode = (modes[run - 1:run] or ["good"])[0] or "good"
    message = hashlib.sha256(text.encode()).hexdigest()[:32]
    mine = {"id": message, "me": me, "sha": hashlib.sha256(envelope(message, me, 1, text)).hexdigest()}
    part = folder / f"bar-{run}-{me}.part"
    part.write_text(json.dumps(mine)); part.replace(folder / f"bar-{run}-{me}.json")
    end = {"pass": True, "started_unix_ms": int((time.time() + clock_ahead) * 1000), "local_wire_id": me, "messages": [], "timeline": []}
    if mode == "no-peer":
        return {**end, "pass": False, "failure": "no peer heard"}
    if mode == "no-result" and me != IPHONE:
        return None
    for _ in range(400):
        theirs = [p for p in folder.glob(f"bar-{run}-*.json") if me not in p.name]
        if theirs: break
        time.sleep(.05)
    other = json.loads(theirs[0].read_text())
    ended = 75.0 if mode == "late" and me == IPHONE else 14.0
    end.update(connected_s=8.0, connection_peer=other["me"])
    end["messages"] = [{"direction": "outgoing", "message_id": message, "sequence": 1, "status": "delivered", "envelope_sha256": mine["sha"]}]
    if not (mode == "false-delivered" and me != IPHONE):
        end["messages"].append({"direction": "incoming", "message_id": other["id"], "sequence": 1, "status": "delivered",
                                "envelope_sha256": "d" * 64 if mode == "changed" and me != IPHONE else other["sha"]})
    end["timeline"] = [{"what": "text", "id": message, "direction": "outgoing", "asked_s": 8.0, "seen_s": 8.0, "ended_s": ended, "state": "delivered"}]
    return end
