#!/usr/bin/env python3
"""Acoustic smoke test of the live chat: the Android chat app and the Mac chat client, both on the
live link, send each other one chat message over sound, and each end reports every message's
envelope SHA-256 and delivery state.

The phone runs the chat app's debug build in live mode (`-e chat.simulated false` with the bench
extras chat.live.sendText / chat.live.result / chat.live.seconds); the Mac runs either
`chat-live-peer` (default: the Mac app's ChatModel and live adapter without a window, launched from
this terminal so it uses the terminal's microphone permission) or the Mac chat app itself
(`--mac-client app`, launch arguments -chat.simulated false -chat.speakers ... -chat.live.*). The
host does no signal processing: it starts both, waits, pulls both result files and compares
hashes. It also rebuilds each sent envelope from the requested text, the message id, the sender id
and the sequence the sender reported, so a pass proves the requested text is what was hashed.

Exit status 0 only when both messages were delivered (sender status `delivered`, which the adapter
gives only for the peer's receipt over the same bytes) and the receiver holds an envelope with the
same hash.

It takes the bench audio lock, names every run uniquely, retains everything under
scratch/garage/retain.py's directory (outside the checkout), grants the chat app the microphone
permission with `pm grant` (there is nobody to tap the dialog), sets the shell-only property
debug.cyrinx.chat.live to 1 for the run (the chat app's trusted-launch gate) and back to 0, and
never touches the HIL app. No
volume is changed unless --mac-volume is given; then the Mac's output is set, read back and
restored.

Usage:
  chat_smoke.py --serial 38291JEHN00306 [--speakers both|left|right] [--seconds 180]
                [--mac-client cli|app] [--mac-text TEXT] [--phone-text TEXT]
                [--mac-volume PCT] [--outdir DIR] [--skip-build]
"""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import harness  # noqa: E402
import retain  # noqa: E402

CHAT_PKG = "com.dweekly.cyrinx.chat.app"
# The debug-only, shell-only alias: the one entry point that may start live mode.
CHAT_ACT = f"{CHAT_PKG}/.LiveLaunch"
CHAT_TAG = "CyrinxChat"
LIVE_PROP = "debug.cyrinx.chat.live"
LIVE_PACKAGE = ROOT / "Apps/Chat/apple/CyrinxChatLive"
ANDROID_DIR = ROOT / "Apps/Chat/android"
APPLE_DIR = ROOT / "Apps/Chat/apple"


def unique(folder, name):
    path = Path(folder) / name
    if path.exists():
        raise SystemExit(f"refusing to reuse a name: {path}")
    return path


def checked(args, label, **kw):
    result = harness.adb(args, **kw)
    if result.returncode != 0:
        raise RuntimeError(f"{label} failed: {result.stderr}")
    return result


def build_mac_cli():
    subprocess.run(["swift", "build", "-c", "release", "--package-path", str(LIVE_PACKAGE), "--product",
                    "chat-live-peer"], check=True)
    path = subprocess.run(["swift", "build", "-c", "release", "--package-path", str(LIVE_PACKAGE),
                           "--show-bin-path"], check=True, capture_output=True, text=True).stdout.strip()
    return Path(path) / "chat-live-peer"


def build_mac_app():
    derived = ROOT / ".build/chat-smoke-xcode"
    subprocess.run(["xcodebuild", "-project", str(APPLE_DIR / "CyrinxChat.xcodeproj"), "-scheme", "CyrinxChat-macOS",
                    "-configuration", "Release", "-derivedDataPath", str(derived), "build"], check=True,
                   stdout=subprocess.DEVNULL)
    return derived / "Build/Products/Release/CyrinxChat-macOS.app/Contents/MacOS/CyrinxChat-macOS"


def build_android():
    subprocess.run(["./gradlew", "--no-daemon", ":app:assembleDebug"], cwd=ANDROID_DIR, check=True)
    return ANDROID_DIR / "app/build/outputs/apk/debug/app-debug.apk"


def chat_log(marker):
    """The chat app's log lines that contain `marker`."""
    out = checked(["logcat", "-d", "-s", CHAT_TAG], "logcat query").stdout
    return [line for line in out.splitlines() if marker in line]


def wait_log(marker, timeout_s):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        lines = chat_log(marker)
        if lines:
            return lines[-1]
        time.sleep(1)
    raise TimeoutError(f"no '{marker}' from the chat app within {timeout_s}s")


def envelope(message_id_hex, sender_hex, sequence, text):
    """Chat envelope v1 (Apps/Chat/ENVELOPE.md), no reply-to."""
    body = text.encode("utf-8")
    sender = bytes.fromhex(sender_hex)
    return (bytes([1, 1, 0]) + bytes.fromhex(message_id_hex) + bytes([len(sender)]) + sender
            + int(sequence).to_bytes(8, "big") + len(body).to_bytes(2, "big") + body)


def direction(sender, receiver, text):
    """One message's fate: the sender's view, the receiver's view, and the envelope check."""
    out = [m for m in sender.get("messages", []) if m.get("direction") == "outgoing"]
    row = {"sender_status": "not sent", "failure_reason": None, "envelope_sha256": None,
           "receiver_state": "missing", "envelope_matches_text": False}
    if not out:
        return row

    def matches(m):
        """Whether this row's envelope is the requested text, rebuilt from the row's own identity."""
        if not (sender.get("local_wire_id") and m.get("message_id")):
            return False
        rebuilt = envelope(m["message_id"], sender["local_wire_id"], m.get("sequence", 0), text)
        return hashlib.sha256(rebuilt).hexdigest() == m.get("envelope_sha256")

    # The requested message, not whichever was sent first: someone may have typed another one.
    m = next((candidate for candidate in out if matches(candidate)), out[0])
    row.update(sender_status=m.get("status"), failure_reason=m.get("failure_reason"),
               envelope_sha256=m.get("envelope_sha256"), link_outcome=m.get("link_outcome"))
    row["envelope_matches_text"] = matches(m)
    incoming = [i for i in receiver.get("messages", []) if i.get("direction") == "incoming"]
    if any(i.get("envelope_sha256") == m.get("envelope_sha256") for i in incoming):
        row["receiver_state"] = "received"
    elif incoming:
        row["receiver_state"] = "other message"
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--serial", required=True, help="the phone")
    parser.add_argument("--speakers", choices=["both", "left", "right"], default="both", help="Mac speakers")
    parser.add_argument("--seconds", type=int, default=180, help="how long each end runs at most")
    parser.add_argument("--mac-client", choices=["cli", "app"], default="cli")
    parser.add_argument("--mac-text", default=None)
    parser.add_argument("--phone-text", default=None)
    parser.add_argument("--mac-volume", type=int, default=None, help="Mac output percent, restored after")
    parser.add_argument("--outdir", default=None, help="default: retain.py's directory")
    parser.add_argument("--skip-build", action="store_true", help="use the existing builds")
    args = parser.parse_args()
    if not 30 <= args.seconds <= 3600:
        raise SystemExit("--seconds must be 30 to 3600")
    stamp = time.strftime("%Y%m%d-%H%M%S")
    mac_text = args.mac_text if args.mac_text is not None else f"chat from the Mac {stamp}"
    phone_text = args.phone_text if args.phone_text is not None else f"chat from the phone {stamp}"
    for text in (mac_text, phone_text):
        # The composers refuse an empty message, so the bench cannot exercise one.
        if not text:
            raise SystemExit("a bench message must not be empty")
        if len(text.encode("utf-8")) > 2048:
            raise SystemExit("a chat message is at most 2048 bytes")
    base = Path(retain.session_dir(args.outdir))
    folder = base / f"chat-smoke-{args.serial}-{stamp}-{os.getpid()}"
    folder.mkdir(parents=False, exist_ok=False)
    run = f"chat-smoke-{time.time_ns()}"
    phone_result_name = f"{run}.json"
    mac_result = unique(folder, "mac.result.json")

    os.environ[harness.ANDROID_SERIAL_ENV] = args.serial
    if args.skip_build:
        mac_tool = (Path(subprocess.run(["swift", "build", "-c", "release", "--package-path", str(LIVE_PACKAGE),
                                         "--show-bin-path"], check=True, capture_output=True,
                                        text=True).stdout.strip()) / "chat-live-peer"
                    if args.mac_client == "cli" else
                    ROOT / ".build/chat-smoke-xcode/Build/Products/Release/CyrinxChat-macOS.app/Contents/MacOS/"
                    "CyrinxChat-macOS")
        apk = None
    else:
        mac_tool = build_mac_cli() if args.mac_client == "cli" else build_mac_app()
        apk = build_android()
    facts = {"run": run, "serial": args.serial, "seconds": args.seconds, "speakers": args.speakers,
             "mac_client": args.mac_client, "mac_text": mac_text, "phone_text": phone_text,
             "revision": subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True,
                                        text=True).stdout.strip(),
             "mac_output_before": harness.mac_get_output_state()}

    with harness.exclusive_android_audio_lock("chat-smoke"):
        if apk is not None:
            checked(["install", "-r", str(apk)], "chat app install")  # -r keeps data; HIL untouched
        facts["phone"] = harness.collect_android_target_provenance(package=CHAT_PKG)
        checked(["shell", "pm", "grant", CHAT_PKG, "android.permission.RECORD_AUDIO"], "microphone grant")
        # Live mode needs this shell-only property (a trusted launch); cleared again below.
        checked(["shell", "am", "force-stop", CHAT_PKG], "chat app stop")  # a fresh session, never HIL
        try:
            checked(["shell", "setprop", LIVE_PROP, "1"], "live-mode property")
            run_ends(args, facts, folder, mac_tool, mac_text, phone_text, phone_result_name, mac_result)
        finally:
            # Whatever happened, the phone ends recording before the lock is released.
            facts["cleanup"] = {
                "chat_app_stop": harness.adb(["shell", "am", "force-stop", CHAT_PKG]).returncode,
                "live_property_cleared": harness.adb(["shell", "setprop", LIVE_PROP, "0"]).returncode,
            }
            if any(facts["cleanup"].values()):
                print(f"WARNING: phone cleanup failed: {facts['cleanup']}", file=sys.stderr)
    facts["mac_output_after"] = harness.mac_get_output_state()
    report(facts, folder, mac_text, phone_text)


def run_ends(args, facts, folder, mac_tool, mac_text, phone_text, phone_result_name, mac_result):
    """Both ends, inside the bench lock."""
    if True:
        checked(["shell", "input", "keyevent", "KEYCODE_WAKEUP"], "wake")
        checked(["shell", "wm", "dismiss-keyguard"], "keyguard dismiss")
        checked(["shell", "cmd", "statusbar", "collapse"], "status bar collapse")
        remote = ["am", "start", "-n", CHAT_ACT, "--es", "chat.simulated", "false",
                  "--es", "chat.live.sendText", phone_text, "--es", "chat.live.result", phone_result_name,
                  "--es", "chat.live.seconds", str(args.seconds)]
        checked(["shell", shlex.join(remote)], "chat app start")
        # The app shows over the lock screen in live mode; check the display is awake, since a
        # stopped activity ends its live session after 10 s.
        time.sleep(1.5)
        power = harness.adb(["shell", "dumpsys", "power"]).stdout
        facts["phone_awake_after_start"] = "mWakefulness=Awake" in power
        if not facts["phone_awake_after_start"]:
            print("WARNING: the phone's display is not awake after the launch", file=sys.stderr)
        volume = (harness.temporary_mac_output_state(args.mac_volume) if args.mac_volume is not None
                  else contextlib.nullcontext())
        mac_log = unique(folder, "mac.stdout.txt")
        if args.mac_client == "cli":
            command = [str(mac_tool), "--send-text", mac_text, "--speakers", args.speakers,
                       "--seconds", str(args.seconds), "--result", str(mac_result)]
        else:
            command = [str(mac_tool), "-chat.simulated", "false", "-chat.speakers", args.speakers,
                       "-chat.live.sendText", mac_text, "-chat.live.result", str(mac_result),
                       "-chat.live.seconds", str(args.seconds)]
        facts["mac_command"] = command
        with volume, open(mac_log, "w") as log:
            mac = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, timeout=args.seconds + 90)
        facts["mac_exit"] = mac.returncode
        try:
            facts["phone_done"] = wait_log(f"chat live done: result={phone_result_name} ", args.seconds + 90)
        except TimeoutError as error:
            facts["phone_done"] = f"timeout: {error}"
        # `shell -T` keeps the remote exit status and stderr apart, so an error message can never be
        # saved as the result.
        pulled = harness.adb(["shell", "-T", "run-as", CHAT_PKG, "cat", f"files/{phone_result_name}"], text=False)
        facts["phone_result_pull"] = pulled.returncode
        if pulled.returncode == 0 and pulled.stdout:
            unique(folder, "phone.result.json").write_bytes(pulled.stdout)
        marker = f"result={phone_result_name} "
        unique(folder, "phone.log.txt").write_text("\n".join(chat_log(marker)) + "\n")


def report(facts, folder, mac_text, phone_text):
    def load(name):
        """A missing or unreadable result is a recorded failure, not a crash."""
        path = folder / name
        if not path.exists():
            facts[f"{name}_error"] = "missing"
            return {}
        try:
            return json.loads(path.read_text())
        except ValueError as error:
            facts[f"{name}_error"] = f"unreadable: {error}"
            return {}

    mac_end, phone_end = load("mac.result.json"), load("phone.result.json")
    rows = {"mac->phone": direction(mac_end, phone_end, mac_text),
            "phone->mac": direction(phone_end, mac_end, phone_text)}
    facts["directions"] = rows
    facts["mac_connected_s"] = mac_end.get("connected_s")
    facts["phone_connected_s"] = phone_end.get("connected_s")
    (folder / "smoke.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
    shutil.copyfile(__file__, folder / Path(__file__).name)

    print(f"{'end':6} {'connected_s':>11} {'wire id':9} {'dropped envelopes'}")
    for name, end in (("mac", mac_end), ("phone", phone_end)):
        connected = end.get("connected_s")
        print(f"{name:6} {'-' if connected is None else f'{connected:.1f}':>11} {str(end.get('local_wire_id')):9} "
              f"{json.dumps(end.get('dropped_envelopes', {}))}")
    # Why an end stopped early, and what its link counted (lifecycle 2 is running).
    for name, end in (("mac", mac_end), ("phone", phone_end)):
        counters = end.get("link_counters") or {}
        keys = ("captured_samples", "rendered_samples", "transmissions", "frames_received", "frames_unparsed",
                "carrier_deferrals", "receiver_overflows")
        print(f"{name:6} failure: {end.get('failure') or end.get('error') or '-'}; start requested "
              f"{end.get('link_start_requested')}, lifecycle {end.get('link_lifecycle')} "
              f"({end.get('link_lifecycle_reason')}), rejections {end.get('link_rejections') or []}; "
              + " ".join(f"{k}={counters.get(k, '-')}" for k in keys))
    print(f"{'direction':11} {'sender state':28} {'receiver':14} {'text ok':7} envelope sha256")
    passed = True
    for name, row in rows.items():
        state = row["sender_status"] + (f"({row['failure_reason']})" if row.get("failure_reason") else "")
        ok = (row["sender_status"] == "delivered" and row["receiver_state"] == "received"
              and row["envelope_matches_text"])
        passed &= ok
        print(f"{name:11} {state:28} {row['receiver_state']:14} {'yes' if row['envelope_matches_text'] else 'no':7} "
              f"{row['envelope_sha256'] or '-'}")
    print(f"mac client exit {facts.get('mac_exit')}")
    # The two messages are not enough: each end must say it passed, the Mac client must exit 0, both
    # results must have been collected and the phone cleanup must have succeeded.
    problems = [f"{name} end did not pass" for name, end in (("mac", mac_end), ("phone", phone_end))
                if end.get("pass") is not True]
    problems += [f"{key}: {value}" for key, value in facts.items() if key.endswith(".json_error")]
    if facts.get("mac_exit") != 0:
        problems.append(f"mac client exit {facts.get('mac_exit')}")
    if facts.get("phone_result_pull") != 0:
        problems.append(f"phone result pull {facts.get('phone_result_pull')}")
    if any((facts.get("cleanup") or {"missing": 1}).values()):
        problems.append(f"phone cleanup {facts.get('cleanup')}")
    for problem in problems:
        print(f"failed: {problem}")
    passed &= not problems
    print(f"retained: {folder}")
    print("result: " + ("PASS" if passed else "FAIL"))
    sys.exit(0 if passed else 1)


if __name__ == "__main__":
    main()
