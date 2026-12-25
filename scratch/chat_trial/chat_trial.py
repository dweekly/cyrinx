#!/usr/bin/env python3
"""Two-phone trial of the chat app over sound: text, contact card and picture, each way.

Modelled on scratch/garage/chat_smoke.py in the cyrinx checkout. In each run one phone sends a text,
the app's made-up contact card and a picture, and the other only receives. The script does no signal
processing: it starts both apps, waits, collects each app's own result, and compares the two.

A run passes only when both apps passed AND the two results agree: exactly one text, one card and one
picture went out and arrived, the envelope SHA-256 of text and card are equal at both ends, the picture
has the same id at both ends, each phone was connected to the other one and stayed connected until the
last item ended, and nothing ended later than --seconds. The times are compared through each phone's
clock offset, measured over adb before and after the run; if those two disagree the times are marked bad.

What it changes on a phone, all put back after each run: the property debug.cyrinx.chat.live, the chat
app's microphone permission (if it was not granted before), the test picture and result file (removed once
they are safely here), and a display that was asleep. The chat app itself stays installed. Volumes are
read, never set. It holds the bench audio lock the whole time.

An end can also be an iPhone (`iphone`, through devicectl), a simulator (`sim1`, `sim2`), the Mac app (`mac`) or
`chat-live-peer` (`peer`, texts only); see apple_ends.py. Nothing can be deleted from an iPhone that way, so results
and pictures stay in the app's Documents there.

--bar is another trial: N cold runs of one short text each way, the two ends taking turns to start first. A run
passes when both texts are confirmed within 60 s of the second app's start. Every run is a row in bar.csv; none is
repeated. A text reported delivered that is not in the other end's result, or that is there with another hash,
fails the whole series (bar.py).

Usage:
  chat_trial.py --apk APK                 show the plan; touches no phone
  chat_trial.py --apk APK --run           do it: 3 runs each way, alternating
      [--runs 3] [--directions pixel-moto,moto-pixel] [--seconds 420] [--picture FILE] [--outdir DIR]
  chat_trial.py --score RUN_FOLDER        judge a kept run again; touches no phone
  chat_trial.py --bar --directions iphone-pixel --iphone NAME --ios-app APP --apk APK \\
      --room NAME --distance TEXT --commit ID [--runs 10] [--run]
  chat_trial.py --bar --dry-run           pretend phones, good and bad series; checks that the bad ones fail

Exit status: 0 only when every planned run passed. With --bar: 0 when 9 of 10 runs passed, all 10 were done and
nothing broke the series; 2 when all that is missing is that 10 runs were planned; else 1.
"""
import argparse
import contextlib
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

import apple_ends
from apple_ends import Stop
import bar

HERE = Path(__file__).resolve().parent
ADB = os.path.expanduser("~/Library/Android/sdk/platform-tools/adb")
PICTURE = next((p for p in (HERE / "trial-picture.jpg", HERE.parents[1] / "Apps/Chat/fixtures/picture-16x12.jpg") if p.is_file()),
               HERE / "trial-picture.jpg")
PICTURE_BYTES = {"small": 5361, "medium": 10817, "large": 32451}  # ChatPictureImages.Size
MAC_PICTURE_BYTES = {"small": 10321, "medium": 20737, "large": 31153}
# Seconds from a sound being handed out to its being counted as heard. Seen on the phones: 0.9 to 1.7, bulk 4.4 to 4.9.
CONTROL_S, BULK_S = (0.3, 2.6), (1.2, 7.0)  # a short data sound lasts 1.4 s, a long one 4.2 s
LOCK = "/private/tmp/cyrinx-android-audio.lock"  # the same lock as scratch/hw20k/harness.py
OUTDIR = "~/dev/cyrinx-artifacts/garage"         # the same place as scratch/garage/retain.py
PHONES = {"pixel": "38291JEHN00306", "moto": "ZT4226T9HB"}
PKG = "com.dweekly.cyrinx.chat.app"
ACTIVITY = f"{PKG}/.LiveLaunch"
PROP = "debug.cyrinx.chat.live"
MIC = "android.permission.RECORD_AUDIO"
TAG = "CyrinxChat"
LINGER = 90       # the app stays this long after its part is done
SLACK = 60        # beyond session and linger, before the script gives up on an app
KINDS = ["text", "card", "picture"]
APPLE = ("iphone", "sim1", "sim2", "mac", "peer")
BAR_ENDS_S = {"first": bar.LIMIT_S + 20, "second": bar.LIMIT_S + 5}  # a session's length, from its own start
BAR_GAP = 2       # seconds between the two starts
SETTLE = 2        # before asking whether the displays stayed on


# ---------------- one phone ----------------

class Phone:
    health = "chat live health"
    android = True

    def __init__(self, name, apk=None):
        self.name, self.serial, self.apk = name, PHONES[name], apk

    def check(self):
        """Before a --bar series: the installation, which a window on the phone can hold up, is no part of a run."""
        if self.apk:
            if self.in_use():
                raise Stop(f"The chat app is open on the {self.name}: close it there and start the series again.")
            install(self, self.apk, {})

    def in_use(self):
        """Whether the chat app runs. Android also keeps a closed app's idle process (states 16 to 19) for a while."""
        if not self.shell("pidof", PKG).stdout.strip():
            return False
        states = re.findall(r"curProcState=(\d+)", self.shell("dumpsys", "activity", "processes", PKG).stdout)
        return not states or min(map(int, states)) < 16

    # What a trial asks of an end; apple_ends.py has the same for the others.
    def ready(self, args, facts): prepare(self, args.apk, facts)
    def picture_name(self, unique, picture): return f"{unique}.jpg"
    def push_picture(self, picture, name): push_picture(self, picture, name)
    def follow(self, path): return Log(self, path)
    def finish(self, plan, role, log, deadline, facts, folder): finish(self, plan, role, log, deadline, facts, folder)
    def restore(self, facts, files): restore(self, facts, files)

    def start(self, options, log, folder):
        out = self.must("app start", *start_command(options))
        if "Error" in out:
            raise Stop(f"{self.name}: app start failed: {out}")

    def adb(self, *args, text=True, timeout=60, **kw):
        """Every call names the phone."""
        if "input" not in kw:
            kw["stdin"] = subprocess.DEVNULL
        try:
            return subprocess.run([ADB, "-s", self.serial, *args], capture_output=True, text=text, timeout=timeout, **kw)
        except subprocess.TimeoutExpired:
            empty = "" if text else b""
            return subprocess.CompletedProcess(args, 124, empty, "timed out" if text else b"timed out")

    def shell(self, *words, **kw):
        # -T: no terminal, so exit status and bytes arrive as they are.
        return self.adb("shell", "-T", shlex.join(words), **kw)

    def must(self, label, *words, **kw):
        result = self.shell(*words, **kw)
        if result.returncode != 0:
            raise Stop(f"{self.name}: {label} failed: {result.stderr or result.stdout}")
        return result.stdout

    def in_app(self, script, **kw):
        return self.shell("run-as", PKG, "sh", "-c", script, **kw)

    def awake(self):
        return "mWakefulness=Awake" in self.must("power query", "dumpsys", "power")

    def microphone_granted(self):
        out = self.must("package query", "dumpsys", "package", PKG)
        return re.search(re.escape(MIC) + r": granted=true", out) is not None

    def volume(self):
        out = self.shell("cmd", "media_session", "volume", "--stream", "3", "--get").stdout
        found = re.search(r"volume is (\d+ in range \S+)", out)
        return found.group(1) if found else None

    def clock(self, tries=15):
        """Phone clock minus Mac clock, from the quickest of several questions; true within half its round trip."""
        best = None
        for _ in range(tries):
            before = time.time()
            out = self.must("clock query", "date", "+%s%N").strip()
            after = time.time()
            if not re.fullmatch(r"\d{19}", out):
                raise Stop(f"{self.name}: no nanoseconds from date: {out!r}")
            if best is None or after - before < best["round_trip_s"]:
                best = {"offset_s": int(out) / 1e9 - (before + after) / 2, "round_trip_s": after - before}
        return best


class Log:
    """Follows the chat app's log into a file for one run; stops only the adb process it started."""

    def __init__(self, phone, path):
        self.path = path
        self.stream = open(path, "w")
        self.process = subprocess.Popen([ADB, "-s", phone.serial, "logcat", "-v", "epoch", "-T", "1", "-s", TAG],
                                        stdout=self.stream, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)

    def lines(self, marker):
        return [line for line in self.path.read_text(errors="replace").splitlines() if marker in line]

    def close(self):
        self.process.terminate()
        try:
            self.process.wait(10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.stream.close()


@contextlib.contextmanager
def audio_lock():
    with open(LOCK, "a+", encoding="utf-8") as stream:
        try:
            fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            stream.seek(0)
            raise Stop(f"the bench audio lock is held: {stream.read().strip()}")
        stream.seek(0)
        stream.truncate()
        stream.write(f"pid={os.getpid()} label=chat-trial\n")
        stream.flush()
        try:
            yield
        finally:
            fcntl.flock(stream.fileno(), fcntl.LOCK_UN)


# ---------------- one run ----------------

def extras(role, plan):
    if plan.get("bar"):
        return {"chat.simulated": "false", "chat.live.result": plan["result"][role], "chat.live.expect": "1",
                "chat.live.seconds": str(BAR_ENDS_S[role]), "chat.live.sendText": plan["text"][role]}
    common = {"chat.simulated": "false", "chat.live.result": plan["result"][role],
              "chat.live.seconds": str(plan["seconds"] + LINGER)}
    if role == "receiver":
        if plan.get("receiver_ends_s"):
            common["chat.live.seconds"] = str(plan["receiver_ends_s"])
        return {**common, "chat.live.expect": "3"}
    return {**common, "chat.live.expect": "0", "chat.live.sendText": plan["text"], "chat.live.sendCard": "1",
            "chat.live.sendPicture": plan["picture_name"], "chat.live.pictureSize": plan["picture_size"],
            "chat.live.pause": str(plan["pause_ms"])}


def start_command(options):
    words = ["am", "start", "-n", ACTIVITY]
    for key, value in options.items():
        words += ["--es", key, value]
    return words


def installed_sha256(phone):
    paths = [line.removeprefix("package:") for line in phone.must("package path", "pm", "path", PKG).splitlines()]
    base = [path for path in paths if path.endswith("/base.apk")]
    if len(base) != 1:
        raise Stop(f"{phone.name}: {len(base)} base APKs installed")
    return phone.must("APK hash", "sha256sum", base[0]).split()[0]


def prepare(phone, apk, facts):
    """Installs and readies one phone. What was there before goes into `facts` first, for `restore`."""
    before = facts["before"] = {
        "awake": phone.awake(),
        "property": phone.must("property query", "getprop", PROP).strip(),
        "volume": phone.volume(),
        "installed": phone.shell("pm", "path", PKG).returncode == 0,
    }
    if before["installed"] and phone.in_use():
        raise Stop(f"{phone.name}: the chat app is running already; someone may be using it")
    before["microphone"] = before["installed"] and phone.microphone_granted()
    install(phone, apk, facts, before["installed"])
    facts["model"] = phone.must("model query", "getprop", "ro.product.model").strip()
    facts["build"] = phone.must("build query", "getprop", "ro.build.fingerprint").strip()
    phone.must("microphone grant", "pm", "grant", PKG, MIC)
    phone.must("live property", "setprop", PROP, "1")
    phone.must("wake", "input", "keyevent", "KEYCODE_WAKEUP")
    # A phone locked with a PIN would show its PIN page over the app; the app shows over the lock screen by itself.
    if not re.search(r"\(current\).*deviceLocked=1", phone.shell("dumpsys", "trust").stdout):
        phone.must("keyguard dismiss", "wm", "dismiss-keyguard")
    phone.must("status bar collapse", "cmd", "statusbar", "collapse")


def install(phone, apk, facts, installed=None):
    if installed is None:
        installed = phone.shell("pm", "path", PKG).returncode == 0
    wanted = hashlib.sha256(Path(apk).read_bytes()).hexdigest()
    # The same build again would gain nothing, and Play Protect may ask about each install.
    facts["install_skipped"] = installed and installed_sha256(phone) == wanted
    if not facts["install_skipped"]:
        result = phone.adb("install", "-r", str(apk), timeout=180)
        if result.returncode != 0:
            raise Stop(f"{phone.name}: install failed: {result.stderr or result.stdout}")
    facts["apk_sha256"] = installed_sha256(phone)
    if facts["apk_sha256"] != wanted:
        raise Stop(f"{phone.name}: the installed APK is not the one given")


def push_picture(phone, picture, name):
    data = Path(picture).read_bytes()
    phone.in_app(f"mkdir -p files && cat > files/{name}", text=False, input=data)
    held = phone.in_app(f"sha256sum files/{name}").stdout.split()
    if not held or held[0] != hashlib.sha256(data).hexdigest():
        raise Stop(f"{phone.name}: the picture did not arrive whole")


def restore(phone, facts, files):
    """Puts back what `prepare` recorded. Every step is tried, whatever happened to the one before."""
    before, done = facts.get("before"), {}
    if before is None:
        return
    if "microphone" in before:  # else it stopped before changing anything
        done["app stopped"] = phone.shell("am", "force-stop", PKG).returncode == 0
        for name in files:
            done[f"removed {name}"] = phone.in_app(f"rm -f files/{name}").returncode == 0
        if not before["microphone"]:
            done["microphone permission"] = phone.shell("pm", "revoke", PKG, MIC).returncode == 0
        phone.shell("setprop", PROP, before["property"])
        done["property"] = phone.shell("getprop", PROP).stdout.strip() == before["property"]
        if not before["awake"]:
            done["display asleep"] = phone.shell("input", "keyevent", "KEYCODE_SLEEP").returncode == 0
    facts["volume_after"] = phone.volume()
    done["volume unchanged"] = facts["volume_after"] == before["volume"]
    facts["restored"] = done


def finish(phone, plan, role, log, deadline, facts, folder):
    """Waits for one app's end, then takes its screenshot, result and log."""
    marker = f"chat live done: result={plan['result'][role]} "
    while time.time() < deadline and not log.lines(marker):
        time.sleep(1)
    done = log.lines(marker)
    facts["done_line"] = done[-1] if done else None
    shot = phone.adb("exec-out", "screencap", "-p", text=False)
    if shot.returncode == 0 and shot.stdout.startswith(b"\x89PNG"):
        (folder / f"{role}.png").write_bytes(shot.stdout)
    else:
        facts["screenshot_error"] = str(shot.stderr)
    facts["awake_at_end"] = phone.awake()
    pulled = phone.shell("run-as", PKG, "cat", f"files/{plan['result'][role]}", text=False)
    if pulled.returncode == 0 and pulled.stdout:
        (folder / f"{role}.result.json").write_bytes(pulled.stdout)
        facts["result_pulled"] = True


def one_run(number, sender, receiver, args, base):
    """One run. In a bar series `sender` is the end that starts first, and both send."""
    stamp = time.strftime("%Y%m%d-%H%M%S")
    unique = f"chat-trial-{time.time_ns()}"
    if args.bar:
        ends = [("first", sender), ("second", receiver)]
        folder = base / f"run{number:02d}-{sender.name}-then-{receiver.name}"
        plan = {"bar": True, "run": number, "first": sender.name, "second": receiver.name, "limit_s": bar.LIMIT_S,
                "text": {role: f"Hello from the {end.name}, run {number}, {stamp}" for role, end in ends}}
    else:
        ends = [("receiver", receiver), ("sender", sender)]  # the receiver starts first
        folder = base / f"run{number:02d}-{sender.name}-to-{receiver.name}"
        plan = {"run": number, "sender": sender.name, "receiver": receiver.name, "seconds": args.seconds,
                "picture_size": args.picture_size, "pause_ms": args.pause, "receiver_ends_s": args.receiver_ends,
                "text": f"Hello from the {sender.name}, {stamp}", "picture_name": sender.picture_name(unique, args.picture),
                "picture_sha256": hashlib.sha256(Path(args.picture).read_bytes()).hexdigest()}
    plan["result"] = {role: f"{unique}-{role}.json" for role, _ in ends}
    folder.mkdir()
    facts = {"plan": plan, "phones": {role: {"serial": end.serial} for role, end in ends}}
    logs, threads = {}, []
    try:
        for role, phone in ends:
            phone.ready(args, facts["phones"][role])
        if not args.bar:
            sender.push_picture(args.picture, plan["picture_name"])
        for role, phone in ends:
            facts["phones"][role]["clock_before"] = phone.clock()
        for role, phone in ends:
            logs[role] = phone.follow(folder / f"{role}.log.txt")
        for role, phone in ends:
            if role == "second":
                time.sleep(BAR_GAP)
            facts["phones"][role]["started_mac_s"] = time.time()
            phone.start(extras(role, plan), logs[role], folder)
        time.sleep(SETTLE)
        for role, phone in ends:
            if phone.android:
                facts["phones"][role]["awake_after_start"] = phone.awake()
        deadline = time.time() + SLACK + (BAR_ENDS_S["first"] if args.bar else args.seconds + LINGER)
        errors = []

        def wait(role, phone):
            try:
                phone.finish(plan, role, logs[role], deadline, facts["phones"][role], folder)
                if role == "receiver" and plan["receiver_ends_s"] and sender.android:
                    # It has said goodbye. What does the sender's screen show, while its app still runs?
                    time.sleep(8)
                    if not logs["sender"].lines(f"chat live done: result={plan['result']['sender']} "):
                        shot = sender.adb("exec-out", "screencap", "-p", text=False)
                        (folder / "sender-after-goodbye.png").write_bytes(shot.stdout)
            except Exception as error:  # noqa: BLE001 - kept with the run, judged as a failure
                errors.append(f"{role}: {error}")
        for role, phone in ends:
            threads.append(threading.Thread(target=wait, args=(role, phone), daemon=True))
            threads[-1].start()
        while any(thread.is_alive() for thread in threads):
            health = {role: (logs[role].lines(phone.health) or [""])[-1] for role, phone in ends}
            shown = "  ".join(f"{role} {(re.search(r't=[0-9]+s', line) or ['-'])[0]}" for role, line in health.items())
            print(f"  run {number}: {shown}", flush=True)
            for thread in threads:
                thread.join(15)
        if errors:
            facts["errors"] = errors
        for role, phone in ends:
            clock = phone.clock()
            if clock:  # an iPhone's comes from its result instead
                facts["phones"][role]["clock_after"] = clock
    except Stop as error:
        facts["stopped"] = str(error)
        raise
    finally:
        for log in logs.values():
            log.close()
        for role, phone in ends:
            # A result that did not reach this Mac stays on the phone.
            mine = [plan["result"][role]] if facts["phones"][role].get("result_pulled") else []
            phone.restore(facts["phones"][role], mine + ([plan["picture_name"]] if role == "sender" else []))
        (folder / "facts.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
    return folder


# ---------------- judging ----------------

def picture_id(row_id):
    """`picture-out-ID` at the sender, `picture-in-SENDER-ID` at the receiver."""
    return row_id.rsplit("-", 1)[-1]


def score(folder):
    """Judges one kept run from its files alone."""
    folder = Path(folder)
    facts = json.loads((folder / "facts.json").read_text())
    plan, phones, problems, ends = facts["plan"], facts["phones"], [], {}

    def need(ok, problem):
        if not ok:
            problems.append(problem)
        return ok

    for role in ("sender", "receiver"):
        try:
            ends[role] = apple_ends.repaired(json.loads((folder / f"{role}.result.json").read_text()))
        except (OSError, ValueError) as error:
            ends[role] = {}
            problems.append(f"{role}: no usable result ({type(error).__name__})")
        need(ends[role].get("pass") is True, f"{role}: the app did not pass "
             f"({ends[role].get('failure') or ends[role].get('error') or 'no reason given'})")
        restored = phones[role].get("restored") or {"nothing": False}
        need((phones[role].get("before") or {}).get("volume"), f"{role}: the volume could not be read")
        need(all(restored.values()), f"{role}: not put back: {[k for k, v in restored.items() if not v]}")
    need(not facts.get("errors"), f"script errors: {facts.get('errors')}")
    sender, receiver = ends["sender"], ends["receiver"]

    # What went out and what came in: exactly one of each, nothing the other way.
    items = {}
    for role, direction, good in (("sender", "outgoing", ("delivered", "delivered", "confirmed")),
                                  ("receiver", "incoming", ("delivered", "delivered", "received"))):
        timeline = ends[role].get("timeline") or []
        need(all(i["direction"] == direction for i in timeline), f"{role}: something went the other way")
        mine = [i for i in timeline if i["direction"] == direction]
        need(sorted(i["what"] for i in mine) == sorted(KINDS), f"{role}: {[i['what'] for i in mine]} instead of one of each")
        for kind, state in zip(KINDS, good):
            item = next((i for i in mine if i["what"] == kind), None)
            items[role, kind] = item
            if item is None:
                continue
            need(item["state"] == state, f"{role}: {kind} is {item['state']}")
            need(item["ended_s"] is not None and item["ended_s"] <= plan["seconds"],
                 f"{role}: {kind} ended at {item['ended_s']} s, limit {plan['seconds']} s")

    # The same bytes at both ends.
    out = {m["message_id"]: m for m in sender.get("messages", []) if m["direction"] == "outgoing"}
    into = {m["message_id"]: m for m in receiver.get("messages", []) if m["direction"] == "incoming"}
    for kind in ("text", "card"):
        a, b = items.get(("sender", kind)), items.get(("receiver", kind))
        if a and b:
            sent, got = out.get(a["id"], {}), into.get(b["id"], {})
            need(a["id"] == b["id"], f"{kind}: different ids")
            need(sent.get("envelope_sha256") and sent.get("envelope_sha256") == got.get("envelope_sha256"),
                 f"{kind}: envelope hashes differ or are missing")
            if kind == "text" and sent.get("envelope_sha256") and sender.get("local_wire_id"):
                rebuilt = bar.envelope(a["id"], sender["local_wire_id"], sent.get("sequence", 0), plan["text"])
                need(hashlib.sha256(rebuilt).hexdigest() == sent["envelope_sha256"], "text: not the text that was asked for")
    a, b = items.get(("sender", "picture")), items.get(("receiver", "picture"))
    if a and b and "picture_size" in plan:
        largest = (MAC_PICTURE_BYTES if plan["sender"] == "mac" else PICTURE_BYTES)[plan["picture_size"]]
        need(a.get("bytes") and a.get("bytes") == b.get("bytes") and a["bytes"] <= largest,
             f"picture: {a.get('bytes')} bytes sent, {b.get('bytes')} received, asked for {plan['picture_size']}")
        need(all((ends[r].get("signals") or {}).get("rows") for r in ends), "signals: missing")
    if a and b:
        need(picture_id(a["id"]) == picture_id(b["id"]), "picture: different ids")

    # One connection, to each other.
    need(sender.get("local_wire_id") and sender.get("local_wire_id") == receiver.get("connection_peer")
         and receiver.get("local_wire_id") and receiver.get("local_wire_id") == sender.get("connection_peer"),
         "the phones were not connected to each other")
    for role in ("sender", "receiver"):
        connected = ends[role].get("connected_s")
        ended = [i["ended_s"] for (r, _), i in items.items() if r == role and i and i["ended_s"] is not None]
        if connected is None or not ended:
            continue
        log = folder / f"{role}.log.txt"
        seen = re.findall(rf"(?:result={re.escape(plan['result'][role])}|chat bench \[[^\]]+\]) t=(\d+)s .* peer=(\S+)", log.read_text(errors="replace"))
        during = {peer for t, peer in seen if connected + 1 < int(t) < max(ended)}
        need(during <= {ends[role].get("connection_peer")}, f"{role}: the connection changed: {sorted(during)}")
        need(seen, f"{role}: no health lines in the log")

    # Times on this Mac's clock.
    clock_ok, uncertainty, zero = True, 0.0, {}
    for role in ("sender", "receiver"):
        before, after = phones[role].get("clock_before"), phones[role].get("clock_after")
        if not before or not after or "started_unix_ms" not in ends[role]:
            clock_ok = False
            continue
        half = (before["round_trip_s"] + after["round_trip_s"]) / 2
        moved = after["offset_s"] - before["offset_s"]
        phones[role]["clock_moved_s"] = moved
        if abs(moved) > half + 0.1:
            clock_ok = False
        uncertainty += abs(moved) / 2 + half / 2
        zero[role] = ends[role]["started_unix_ms"] / 1000 - (before["offset_s"] + after["offset_s"]) / 2
    need(clock_ok, "clock: missing, or a phone's clock changed during the run; do not use times across phones")
    rows = []
    for kind in KINDS:
        a, b = items.get(("sender", kind)), items.get(("receiver", kind))
        # All from `asked` at the sender. A picture is encoded between asked and queued; for text and card
        # `prepare_s` is only the app's 0.1 s look.
        row = {"what": kind, "prepare_s": None, "receiver_seen_s": None, "receiver_ended_s": None, "confirmed_s": None}
        if a and a["asked_s"] is not None:
            for key, value in (("prepare_s", a["seen_s"]), ("confirmed_s", a["ended_s"])):
                row[key] = value - a["asked_s"] if value is not None else None
            if b and clock_ok:
                shift = zero["receiver"] - zero["sender"] - a["asked_s"]
                for key, value in (("receiver_seen_s", b["seen_s"]), ("receiver_ended_s", b["ended_s"])):
                    row[key] = value + shift if value is not None else None
                need(row["receiver_ended_s"] is None or row["receiver_ended_s"] > -uncertainty,
                     f"{kind}: arrived before it was sent; times are wrong")
        rows.append(row)
    gaps = {}
    for before_it, kind in zip(KINDS, KINDS[1:]):
        a, b = items.get(("sender", before_it)), items.get(("sender", kind))
        if a and b and a["ended_s"] is not None and b["asked_s"] is not None:
            # `asked`: when the bench sent it, `sound`: the phone's next sound of any kind handed to the speaker.
            next_sound = next((t for t in handed_over(sender) if t >= b["asked_s"]), None)
            gaps[kind] = {"asked_after_s": b["asked_s"] - a["ended_s"],
                          "sound_after_s": None if next_sound is None else next_sound - a["ended_s"]}
    if clock_ok and all(ends[r].get("signals") for r in ends):
        (folder / "signals.json").write_text(json.dumps(air(ends, zero), indent=1) + "\n")
    verdict = {"picture_size": plan.get("picture_size", "small"), "pause_ms": plan.get("pause_ms", 0),
               "picture_bytes": (items.get(("sender", "picture")) or {}).get("bytes"),
               "opened_by": next((r for r in ends if (ends[r].get("link_counters") or {}).get("role") == 1), None),
               "run": plan["run"], "direction": f"{plan['sender']} to {plan['receiver']}", "pass": not problems,
               "receipt_to_next": gaps, "problems": problems, "connected_s": {r: ends[r].get("connected_s") for r in ends}, "items": rows,
               "across_phones_uncertainty_s": uncertainty if clock_ok else None,
               "volume": {r: (phones[r].get("before") or {}).get("volume") for r in phones},
               "link_counters": {r: ends[r].get("link_counters") for r in ends}}
    (folder / "verdict.json").write_text(json.dumps(verdict, indent=1) + "\n")
    return verdict


def handed_over(end):
    """The times, on the phone's session clock, at which it handed a sound to its speaker."""
    signals, times, last = end.get("signals") or {"columns": [], "rows": []}, [], 0
    for values in signals["rows"]:
        row = dict(zip(signals["columns"], values))
        times += [row["t_s"]] * (row["transmissions"] - last)
        last = row["transmissions"]
    return times


def air(ends, zero):
    """Every sound both phones counted, on the sender's session clock, in order.

    A count is read every 0.02 to 0.1 s. `sent` rises when a sound is handed to the speaker, `heard` once it is
    decoded. `control_received` also counts a phone's OWN control sounds. `self_frames_gated`, where the build
    reports it, says which rises those are; without it a rise is given to the phone's own sound if one fits,
    else to the other phone's. A data sound goes to the latest sound that can have been it. `heard_after_s` null: no rise fits. The totals,
    which leave out own sounds exactly, are the check."""
    sent, heard = {}, {}
    for role, end in ends.items():
        columns, last = end["signals"]["columns"], None
        sent[role], heard[role] = [], []
        for values in end["signals"]["rows"]:
            row = dict(zip(columns, values))
            at = row["t_s"] + zero[role] - zero["sender"]
            for column, into, kind in (("transmissions", sent, None), ("control_received", heard, "control"), ("frames_received", heard, "bulk")):
                rises = row[column] - (last[column] if last else 0)
                own = row["self_frames_gated"] - (last["self_frames_gated"] if last else 0) if "self_frames_gated" in row else None
                for n in range(rises):
                    into[role].append({"at_s": round(at, 2), **({"kind": kind} if kind else {}),
                                       **({"own": n < own} if kind == "control" and own is not None else {})})
            last = row
    events = []
    for role in ends:
        for sound in sent[role]:
            fit = next((h for h in heard[role] if h["kind"] == "control" and not h.get("of") and h.get("own", True)
                        and CONTROL_S[0] <= h["at_s"] - sound["at_s"] <= CONTROL_S[1]), None)
            if fit:
                fit["of"] = "itself"
            sound["own_heard_after_s"] = round(fit["at_s"] - sound["at_s"], 2) if fit else None
    for role in ends:
        other = "receiver" if role == "sender" else "sender"
        data = {}
        for h in heard[other]:
            if h["kind"] == "bulk":
                it = next((i for i in reversed(range(len(sent[role]))) if i not in data and sent[role][i]["own_heard_after_s"] is None
                           and BULK_S[0] <= h["at_s"] - sent[role][i]["at_s"] <= BULK_S[1]), None)
                if it is not None:
                    data[it], h["of"] = h, role
        for i, sound in enumerate(sent[role]):
            fit = data.get(i) or next((h for h in heard[other] if h["kind"] == "control" and not h.get("of") and not h.get("own")
                                       and CONTROL_S[0] <= h["at_s"] - sound["at_s"] <= CONTROL_S[1]), None)
            if fit:
                fit["of"] = role
            events.append({"at_s": sound["at_s"], "from": role, "kind": fit["kind"] if fit else None,
                           "heard_after_s": round(fit["at_s"] - sound["at_s"], 2) if fit else None,
                           "own_heard_after_s": sound["own_heard_after_s"]})
    totals = {}
    for role in ends:
        other = "receiver" if role == "sender" else "sender"
        mine, theirs = ends[role]["link_counters"], ends[other]["link_counters"]
        totals[role] = {"sent": mine["transmissions"], "heard_by_other": theirs["control_received"] + theirs["frames_received"]
                        - theirs["self_frames_gated"] - theirs["self_frames_by_id"]}
    return {"sounds": sorted(events, key=lambda e: e["at_s"]), "totals": totals,
            "unexplained": [{"phone": r, **h} for r in ends for h in heard[r] if not h.get("of") and not h.get("own")]}


def show(verdicts):
    def number(value):
        return "-" if value is None else f"{value:.1f}"
    for v in verdicts:
        uncertainty = v["across_phones_uncertainty_s"]
        print(f"\nrun {v['run']}  {v['direction']}  {'PASS' if v['pass'] else 'FAIL'}  connected after "
              f"{number(v['connected_s'].get('sender'))} s, between the phones +/- "
              + ("unknown" if uncertainty is None else f"{uncertainty:.3f} s"))
        print(f"  {'':8} {'queued':>8} {'seen by receiver':>17} {'complete there':>15} {'confirmed to sender':>20}")
        for i in v["items"]:
            print(f"  {i['what']:8} {number(i['prepare_s']):>8} {number(i['receiver_seen_s']):>17} "
                  f"{number(i['receiver_ended_s']):>15} {number(i['confirmed_s']):>20}")
        print(f"  picture {v.get('picture_size')}, {v.get('picture_bytes')} bytes; pause {v.get('pause_ms')} ms; opened by the {v.get('opened_by')}")
        for problem in v["problems"]:
            print(f"  - {problem}")
    print("Seconds since the sender asked for the item.")


# ---------------- the trial ----------------

def planned(args):
    pairs = [tuple(d.split("-")) for d in args.directions.split(",")]
    for pair in pairs:
        if len(pair) != 2 or pair[0] == pair[1] or not set(pair) <= {*PHONES, *APPLE}:
            raise SystemExit(f"--directions: {'-'.join(pair)} is not SENDER-RECEIVER of {', '.join((*PHONES, *APPLE))}")
        if "peer" in pair and not args.bar:
            raise SystemExit("--directions: peer can only take part in --bar, it sends no card or picture")
    if args.bar:
        if len(pairs) != 1:
            raise SystemExit("--bar needs one pair in --directions")
        return [pairs[0][::1 if n % 2 == 0 else -1] for n in range(args.runs)]
    return [pair for _ in range(args.runs) for pair in pairs]  # alternating, so that a slow change hits both ways


def make_end(name, args):
    if name in PHONES:
        return Phone(name, args.apk if args.bar else None)
    if name == "iphone":
        return apple_ends.IPhone(name, args.iphone, args.ios_app)
    if name.startswith("sim"):
        return apple_ends.Simulator(name, args.sim[int(name[3:]) - 1], args.sim_app)
    return apple_ends.Mac(name, "this Mac", args.mac_app if name == "mac" else args.peer_program)


def begin(args):
    def stop(signum, frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    base = Path(args.outdir).expanduser() / f"chat-{'bar' if args.bar else 'trial'}-{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}"
    base.mkdir(parents=True)
    for source in (Path(__file__), HERE / "apple_ends.py", HERE / "bar.py"):
        shutil.copyfile(source, base / source.name)
    if args.apk:
        shutil.copyfile(args.apk, base / "app.apk")
    print(f"kept in {base}")
    return base


def bench(names):
    """The bench's audio lock, unless every end is a simulator, which nobody hears."""
    return contextlib.nullcontext() if all(name.startswith("sim") for name in names) else audio_lock()


def series(args, pairs, names):
    """--bar: every planned run once, whatever comes of it."""
    base, verdicts, why = begin(args), [], None
    ends = {name: make_end(name, args) for name in names}

    def judge(folder):
        verdicts.append(bar.score(folder))
        bar.show_run(verdicts[-1])
        bar.write_csv(base / "bar.csv", verdicts)
    try:
        with bench(names):
            for end in ends.values():
                end.check()
            for number, (a, b) in enumerate(pairs, 1):
                try:
                    folder = one_run(number, ends[a], ends[b], args, base)
                except (Stop, KeyboardInterrupt):  # a run that was begun is a row
                    judge(next(base.glob(f"run{number:02d}-*")))
                    raise
                judge(folder)
    except Stop as error:
        why = str(error)
    except KeyboardInterrupt:
        why = "interrupted"
    result = bar.summary(verdicts, len(pairs), {"room": args.room, "distance": args.distance, "commit": args.commit}, why)
    (base / "summary.json").write_text(json.dumps(result, indent=1) + "\n")
    bar.show_summary(result)
    print(f"Kept in {base}")
    print(result["verdict"])
    return {True: 0, False: 1, None: 2}[result["met"]]


def needed(args, names):
    """What is missing on the command line for these ends."""
    for name in names:
        if name in PHONES and not (args.apk and args.apk.is_file()):
            raise SystemExit("--apk: no such file")
        path = {"iphone": ("--ios-app", args.ios_app), "sim1": ("--sim-app", args.sim_app), "sim2": ("--sim-app", args.sim_app),
                "mac": ("--mac-app", args.mac_app), "peer": ("--peer-program", args.peer_program)}.get(name)
        if path and not (path[1] and path[1].exists()):
            raise SystemExit(f"{path[0]}: no such file")
        if name == "iphone" and not args.iphone:
            raise SystemExit("--iphone: which one?")
        if name.startswith("sim") and len(args.sim) < int(name[3:]):
            raise SystemExit(f"--sim: no simulator given for {name}")
    if args.bar and not (args.room and args.distance and args.commit):
        raise SystemExit("--bar needs --room, --distance and --commit")


def dry_run(args):
    """Whole series against pretend phones: what they answer is made up, everything else is this script."""
    global ADB, LOCK, BAR_GAP, SETTLE
    kept = ADB, LOCK, BAR_GAP, SETTLE, apple_ends.DEVICECTL, dict(os.environ)
    series = [  # name, number of runs, what goes wrong in run 1, 2, ..., phone, exit status, what the output must say
        ("all good", 10, "", "", 0, "\nMET: 10 of 10, 9 needed, no false delivery, no changed text\n"),
        ("one text not confirmed in time", 10, "good,late", "", 0, "\nMET: 9 of 10, 9 needed, no false delivery, no changed text\n"),
        ("one late and one without a connection", 10, "good,late,no-peer", "", 1, "\nNOT MET: 8 of 10"),
        ("a false \"delivered\"", 10, "good,good,false-delivered", "", 1, "\nNOT MET: 9 of 10, 9 needed, 1 false deliveries, no changed text"),
        ("a changed text", 10, "good,changed", "", 1, "\nNOT MET: 9 of 10, 9 needed, no false delivery, 1 changed texts"),
        ("too few runs, all good", 2, "", "", 2, "\nNO FULL SERIES: 2 of 2 passed"),
        ("too few runs, and a changed text", 2, "changed", "", 1, "\nNOT MET: 1 of 2"),
        ("the app died and left no result", 2, "no-result", "", 2, "1 deliveries that could not be checked"),
        ("iPhone locked", 10, "", "locked", 1, "The iPhone is locked"),
        ("iPhone not reachable", 10, "", "away", 1, "cannot be reached"),
        ("iPhone too quiet", 10, "", "quiet", 1, "volume is 60%"),
        ("iPhone microphone refused", 10, "", "no-microphone", 1, "may not use the iPhone's microphone"),
    ]
    wrong = []
    try:
        for name, number, runs, phone, status, words in series:
            folder = Path(tempfile.mkdtemp(prefix="chat-bar-dry-run-"))
            (folder / "fake.apk").write_bytes(b"apk")
            (folder / "Fake.app").mkdir()
            (folder / "Fake.app/program").write_bytes(b"app")
            os.environ.update(FAKE_DIR=str(folder / "phones"), FAKE_MODE="good", FAKE_RUNS=runs, FAKE_IPHONE=phone)
            (folder / "phones").mkdir()
            ADB, LOCK, BAR_GAP, SETTLE = str(HERE / "fake_adb.py"), str(folder / "lock"), 0, 0
            apple_ends.DEVICECTL = [sys.executable, str(HERE / "fake_devicectl.py")]
            print(f"\n===== DRY RUN, pretend phones: {name} =====", flush=True)
            said = io.StringIO()
            with contextlib.redirect_stdout(said):
                got = main(["--bar", "--run", "--runs", str(number), "--directions", "iphone-pixel", "--iphone", "pretend", "--ios-app",
                            str(folder / "Fake.app"), "--apk", str(folder / "fake.apk"), "--room", "none", "--distance", "none",
                            "--commit", "none", "--outdir", str(folder / "out")])
            print("\n".join(line for line in said.getvalue().splitlines() if not re.match(r"  run \d+: |kept in|Kept in|APK ", line)))
            as_expected = got == status and words in said.getvalue()
            print(f"--> exit {got}: {'as it should be' if as_expected else 'WRONG'}")
            wrong += [] if as_expected else [name]
    finally:
        ADB, LOCK, BAR_GAP, SETTLE, apple_ends.DEVICECTL = kept[:5]
        os.environ.clear()
        os.environ.update(kept[5])
    print(f"\n{len(series) - len(wrong)} of {len(series)} pretend series ended as they should"
          + (f"; WRONG: {', '.join(wrong)}" if wrong else ""))
    return 1 if wrong else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--apk", type=Path)
    parser.add_argument("--run", action="store_true", help="really use the phones; without it only the plan is shown")
    parser.add_argument("--runs", type=int, help="each way, 3 unless given; with --bar altogether, 10 unless given")
    parser.add_argument("--directions", default="pixel-moto,moto-pixel")
    parser.add_argument("--seconds", type=int, default=420, help="limit for the last item; the app also gets its linger")
    parser.add_argument("--picture", type=Path, default=PICTURE, help="a JPEG file; the default is tiny, for tests")
    parser.add_argument("--picture-size", choices=list(PICTURE_BYTES), default="small")
    parser.add_argument("--pause", type=int, default=0, help="milliseconds between one item's end and the next")
    parser.add_argument("--receiver-ends", type=int, default=0, help="end the receiver's session this many seconds after its "
                        "start, so that the sender is still there to hear its goodbye; 0: 90 s after its part is done")
    parser.add_argument("--stop-on-fail", action="store_true", help="no further run after one that did not pass")
    parser.add_argument("--outdir", default=OUTDIR)
    parser.add_argument("--score", type=Path, metavar="RUN_FOLDER")
    parser.add_argument("--bar", action="store_true", help="cold runs of one short text each way")
    parser.add_argument("--dry-run", action="store_true", help="with --bar: pretend phones")
    parser.add_argument("--iphone", metavar="NAME", help="as `xcrun devicectl list devices` has it")
    parser.add_argument("--ios-app", type=Path, help="signed for that iPhone; installed once before the series")
    parser.add_argument("--sim", action="append", default=[], metavar="UDID", help="for sim1; again for sim2")
    parser.add_argument("--sim-app", type=Path)
    parser.add_argument("--mac-app", type=Path)
    parser.add_argument("--peer-program", type=Path, help="chat-live-peer")
    parser.add_argument("--room", help="with --bar: where, for the summary")
    parser.add_argument("--distance", help="with --bar: how far apart and how they lie, for the summary")
    parser.add_argument("--commit", help="with --bar: what the apps were built from, for the summary")
    args = parser.parse_args(argv)
    args.runs = (10 if args.bar else 3) if args.runs is None else args.runs
    if args.dry_run:
        if not args.bar:
            raise SystemExit("--dry-run goes with --bar")
        return dry_run(args)
    if args.score and json.loads((args.score / "facts.json").read_text())["plan"].get("bar"):
        verdict = bar.score(args.score)
        bar.show_run(verdict)
        return 0 if verdict["pass"] else 1
    if args.score:
        verdict = score(args.score)
        show([verdict])
        return 0 if verdict["pass"] else 1
    if not args.picture.is_file() or args.picture.read_bytes()[:3] != b"\xff\xd8\xff":
        raise SystemExit("--picture: not a JPEG file")
    if not 30 <= args.seconds <= 3000 or args.runs < 1:
        raise SystemExit("--seconds must be 30 to 3000 and --runs at least 1")
    if not 0 <= args.pause <= 60000:
        raise SystemExit("--pause must be 0 to 60000")
    pairs = planned(args)
    names = list(dict.fromkeys(name for pair in pairs for name in pair))
    needed(args, names)
    if args.bar:
        print(f"{len(pairs)} cold runs, about {len(pairs) * (BAR_ENDS_S['first'] + 17) / 60:.0f} min: "
              + ", ".join(f"{a} then {b}" for a, b in pairs))
        if not args.run:
            print("Plan only: no phone was touched. Add --run to do it.")
            return 0
        return series(args, pairs, names)
    longest = len(pairs) * (args.seconds + LINGER + SLACK) / 60
    print(f"{len(pairs)} runs, at most about {longest:.0f} min: " + ", ".join(f"{a} to {b}" for a, b in pairs))
    print(f"APK {hashlib.sha256(args.apk.read_bytes()).hexdigest() if args.apk else 'none'}  picture {args.picture} ({args.picture.stat().st_size} bytes)")
    if not args.run:
        plan = {"seconds": args.seconds, "text": "Hello from the SENDER, TIME", "picture_name": "chat-trial-ID.jpg",
                "picture_size": args.picture_size, "pause_ms": args.pause,
                "result": {"sender": "chat-trial-ID-sender.json", "receiver": "chat-trial-ID-receiver.json"}}
        for role in ("receiver", "sender"):
            print(f"{role}: {shlex.join(start_command(extras(role, plan)))}")
        print("Plan only: no phone was touched. Add --run to do it.")
        return 0

    base = begin(args)
    shutil.copyfile(args.picture, base / "sent-picture.jpg")
    ends = {name: make_end(name, args) for name in names}
    verdicts, why = [], None
    try:
        with bench(names):
            for end in ends.values():
                end.check()
            for number, (a, b) in enumerate(pairs, 1):
                folder = one_run(number, ends[a], ends[b], args, base)
                verdicts.append(score(folder))
                show(verdicts[-1:])
                facts = json.loads((folder / "facts.json").read_text())
                if not all(all((p.get("restored") or {"": False}).values()) for p in facts["phones"].values()):
                    raise Stop("a phone was not put back as it was; see the last run")
                if args.stop_on_fail and not verdicts[-1]["pass"]:
                    raise Stop("a run did not pass")
    except Stop as error:
        why = str(error)
    except KeyboardInterrupt:
        why = "interrupted"
    complete = why is None and len(verdicts) == len(pairs)
    (base / "summary.json").write_text(json.dumps(
        {"planned": len(pairs), "stopped": why, "runs": verdicts}, indent=1) + "\n")
    show(verdicts)
    if why:
        print(f"STOPPED: {why}")
    passed = sum(v["pass"] for v in verdicts)
    print(f"{passed} of {len(pairs)} planned runs passed; {len(verdicts)} were done. Kept in {base}")
    return 0 if complete and passed == len(pairs) else 1


if __name__ == "__main__":
    sys.exit(main())
