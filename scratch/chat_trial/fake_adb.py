#!/usr/bin/env python3
"""Two pretend phones for test_chat_trial.py. FAKE_DIR holds their state, FAKE_MODE says what goes wrong."""
import hashlib, json, os, re, shlex, sys, time
from pathlib import Path
D, MODE = Path(os.environ["FAKE_DIR"]), os.environ.get("FAKE_MODE", "good")
a = sys.argv[1:]
assert a[0] == "-s", f"no serial named: {a}"
serial, a = a[1], a[2:]
P = D / serial
(P / "files").mkdir(parents=True, exist_ok=True)
S = P / "state.json"
st = json.loads(S.read_text()) if S.exists() else {"prop": "0", "mic": False, "awake": False, "apk": None, "running": False, "dates": 0}
if MODE == "busy" and not S.exists(): st.update(apk="old", mic=True, running=True)
if MODE == "old-build" and not S.exists(): st.update(apk="old")
def save():  # in one step: another call may be reading it
    part = P / f"state.{os.getpid()}"
    part.write_text(json.dumps(st)); part.replace(S)
IDS = {"38291JEHN00306": "aabbccdd", "ZT4226T9HB": "11223344"}
OFF = {"38291JEHN00306": 3.2, "ZT4226T9HB": -1.7}
with open(D / "calls.txt", "a") as f: f.write(json.dumps([serial, a]) + "\n")

def log(line):
    with open(P / "log", "a") as f: f.write(line + "\n")

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bar import envelope

def launch(x):
    assert st["prop"] == "1" and st["mic"] and st["awake"] and x["chat.simulated"] == "false"
    st["running"] = True
    name, me, other = x["chat.live.result"], IDS[serial], next(v for k, v in IDS.items() if k != serial)
    if x["chat.live.expect"] == "1":
        save()
        if os.fork(): return
        os.close(1); os.close(2)
        from fake_bar import result
        r = result(D, me, x["chat.live.sendText"], OFF[serial])
        if r: (P / "files" / name).write_text(json.dumps(r))
        log(f"1.0 I CyrinxChat: chat live health: result={name} t=5s lifecycle=2 peers=1 peer=-")
        log(f"1.0 I CyrinxChat: chat live done: result={name} pass=True written=True")
        os._exit(0)
    sending = "chat.live.sendText" in x
    if not sending: assert x["chat.live.expect"] == "3"
    mids = ["01" * 16, "02" * 16]
    if sending:
        assert (P / "files" / x["chat.live.sendPicture"]).exists() and x["chat.live.sendCard"] == "1"
        h = [hashlib.sha256(envelope(mids[0], me, 1, x["chat.live.sendText"])).hexdigest(), "c" * 64]
        (D / "hashes.part").write_text(json.dumps(h)); (D / "hashes.part").replace(D / "hashes")
        messages = [{"direction": "outgoing", "message_id": m, "sequence": i + 1, "envelope_sha256": h[i], "status": "delivered"} for i, m in enumerate(mids)]
        tl = [("text", mids[0], 20, 20.1, 40, "delivered"), ("card", mids[1], 40, 40.1, 60, "delivered"), ("picture", "picture-out-" + "9" * 32, 60, 60.8, 100, "confirmed")]
        if MODE == "text-only": tl, messages = tl[:1], messages[:1]
    else:
        h = ["", ""]  # filled once the sender has started
        messages = None
        tl = [("text", mids[0], None, 30, 31, "delivered"), ("card", mids[1], None, 50, 51, "delivered"), ("picture", "picture-in-" + other + "-" + "9" * 32, None, 70, 90, "received")]
        if MODE == "two-texts": tl[1] = ("text",) + tl[1][1:]
        if MODE == "late": tl[2] = tl[2][:4] + (431.0, "received")
        if MODE == "other-picture": tl[2] = ("picture", "picture-in-" + other + "-" + "8" * 32) + tl[2][2:]
    size = {"small": 5000, "medium": 10000, "large": 30000}[x.get("chat.live.pictureSize", "small")] if sending else 5000
    if MODE == "wrong-size" and sending: size = 9000
    columns = ["t_s", "transmissions", "control_received", "self_frames_gated", "frames_received", "carrier_deferrals"]
    # The sender sends at 20, 30 (never heard) and 40 s (a picture's frame); the receiver answers at 23 s.
    rows = [[0.0, 0, 0, 0, 0, 0], [20.0, 1, 0, 0, 0, 0], [21.2, 1, 1, 1, 0, 0], [24.4, 1, 2, 1, 0, 0], [30.0, 2, 2, 1, 0, 0], [31.2, 2, 3, 2, 0, 0], [40.0, 3, 3, 2, 0, 0]] if sending else \
        [[0.0, 0, 0, 0, 0, 0], [21.4, 0, 1, 0, 0, 0], [23.0, 1, 1, 0, 0, 0], [24.2, 1, 2, 1, 0, 0], [44.5, 1, 2, 1, 1, 0]]
    counters = {"role": 1 if sending else 2, "transmissions": 3 if sending else 1, "control_received": 3 if sending else 2,
                "frames_received": 0 if sending else 1, "self_frames_gated": 2 if sending else 1, "self_frames_by_id": 0}
    result = {"signals": {"columns": columns, "rows": rows}, "pass": True, "started_unix_ms": int((time.time() + OFF[serial]) * 1000), "connected_s": 15.0, "local_wire_id": me,
              "connection_peer": other, "messages": messages, "link_counters": counters,
              "timeline": [dict(zip(("what", "id", "asked_s", "seen_s", "ended_s", "state"), t), direction="outgoing" if sending else "incoming", bytes=size if t[0] == "picture" else None) for t in tl]}
    save()
    if MODE == "never-ends" and not sending: return
    if os.fork(): return
    os.close(1); os.close(2)
    if not sending:
        while not (D / "hashes").exists(): time.sleep(.05)
        h = json.loads((D / "hashes").read_text()); (D / "hashes").unlink()
        if MODE == "hash": h[1] = "d" * 64
        result["messages"] = [{"direction": "incoming", "message_id": m, "envelope_sha256": h[i], "status": "delivered"} for i, m in enumerate(mids)]
    if MODE != "no-file" or sending: (P / "files" / name).write_text(json.dumps(result))
    for t in range(0, 100, 5):
        peer = "-" if t < 15 or (MODE == "reconnect" and t == 45) else other
        log(f"1.0 I CyrinxChat: chat live health: result={name} t={t}s lifecycle=2 peers=1 peer={peer}")
    log(f"1.0 I CyrinxChat: chat live done: result={name} pass=True written=True")
    os._exit(0)

def shell(w):
    c = " ".join(w)
    if c == "dumpsys power": print("mWakefulness=" + ("Awake" if st["awake"] else "Asleep"))
    elif w[:3] == ["dumpsys", "activity", "processes"]: print("curProcState=2" if MODE == "busy" else "curProcState=16")
    elif w[:2] == ["dumpsys", "package"]: print(f"  android.permission.RECORD_AUDIO: granted={'true' if st['mic'] else 'false'}, flags=[]")
    elif w[0] == "getprop": print({"debug.cyrinx.chat.live": st["prop"]}.get(w[1], "fake"))
    elif w[0] == "setprop": st["prop"] = w[2]
    elif w[0] == "cmd" and w[1] == "media_session": print("[V] volume is 12 in range [0..25]")
    elif w[0] == "pidof": 
        if MODE == "busy": print("4242")
        elif st["running"]: print("77")
        else: return 1
    elif w[:2] == ["pm", "path"]:
        if not st["apk"]: return 1
        print("package:/data/app/x/base.apk")
    elif w[0] == "sha256sum": print(st["apk"], w[1])
    elif w[:2] == ["pm", "grant"]: st["mic"] = True
    elif w[:2] == ["pm", "revoke"]: st["mic"] = False
    elif w[:2] == ["am", "force-stop"]: st["running"] = False
    elif w[:2] == ["am", "start"]:
        assert w[2:4] == ["-n", "com.dweekly.cyrinx.chat.app/.LiveLaunch"]
        x = w[4:]; launch({x[i + 1]: x[i + 2] for i in range(0, len(x), 3)}); return 0
    elif w[0] == "input": st["awake"] = w[2] == "KEYCODE_WAKEUP"
    elif w[0] == "date":
        st["dates"] += 1
        print(int((time.time() + OFF[serial] + (5 if MODE == "clock" and st["dates"] > 15 else 0)) * 1e9))
    elif w[0] == "run-as" and w[2] == "cat":
        p = P / w[3]
        if not p.exists(): return 1
        sys.stdout.write(p.read_text())
    elif w[0] == "run-as":
        s = w[4]
        if "cat >" in s: (P / s.split("> ")[1]).write_bytes(sys.stdin.buffer.read())
        elif s.startswith("sha256sum"): print(hashlib.sha256((P / s.split()[1]).read_bytes()).hexdigest())
        elif s.startswith("rm -f"): (P / s.split()[2]).unlink(missing_ok=True)
        else: raise SystemExit("unknown " + s)
    elif w[0] == "wm" or w[:2] == ["cmd", "statusbar"]: pass
    else: raise SystemExit("unknown " + c)
    return 0

if a[0] == "install": st["apk"] = hashlib.sha256(Path(a[2]).read_bytes()).hexdigest(); save(); print("Success")
elif a[0] == "exec-out": sys.stdout.buffer.write(b"\x89PNG fake")
elif a[0] == "logcat":
    (P / "log").touch()
    with open(P / "log") as f:
        while True:
            sys.stdout.write(f.read()); sys.stdout.flush(); time.sleep(.1)
elif a[0] == "shell":
    code = shell(shlex.split(a[2])); 
    if not a[2].startswith("am start"): save()
    sys.exit(code)
else: raise SystemExit("unknown")
