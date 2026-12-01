#!/usr/bin/env python3
"""Acoustic smoke test of the live link: a Mac and one Android phone find each other, settle
roles, connect, and each sends the other a short text, with every step decoded and encoded on
the device that captures or plays the audio.

The phone runs the app's debug-only `link` command (the C live link through JNI on
AudioRecord/AudioTrack); the Mac runs `cyrinx-air-link` (the same C link on its default input
and output devices). The host does no signal processing: it starts both, waits, pulls each end's
event log and summary, and compares SHA-256 hashes of what each sent and what the other
delivered. Exit status 0 only when both messages were delivered with matching hashes and both
senders hold a receipt.

It takes the bench audio lock, names every run uniquely, and retains everything under
scratch/garage/retain.py's directory (outside the checkout). No volume is changed unless
--mac-volume is given; then the Mac's output is set, read back and restored.

Usage:
  link_smoke.py --serial 38291JEHN00306 [--seconds 240] [--speakers both|left|right]
                [--channels 2] [--bearer frame|mfsk] [--mac-text TEXT | --mac-file PATH]
                [--phone-text TEXT] [--mac-volume PCT] [--outdir DIR]

Messages go through the session engine's reliable delivery (selective retransmission);
--mac-file sends a file of up to 32,768 bytes from the Mac.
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


def am(request, cmd, **extras):
    # `adb shell` joins its arguments into one remote command line, so the whole command is quoted
    # here: a text extra with spaces must arrive as one value.
    remote = ["am", "start", "-n", harness.ACT, "--es", "cmd", cmd, "--es", "request_id", request]
    for key, value in extras.items():
        flag = "--ei" if isinstance(value, int) and not isinstance(value, bool) else "--es"
        remote += [flag, key, str(value)]
    result = harness.adb(["shell", shlex.join(remote)])
    if result.returncode != 0:
        raise RuntimeError(f"am start {cmd} failed: {result.stderr}")


def unique(folder, name):
    path = Path(folder) / name
    if path.exists():
        raise SystemExit(f"refusing to reuse a name: {path}")
    return path


def pull(name, dest):
    result = harness.adb(["exec-out", "run-as", harness.PKG, "cat", f"files/{name}"], text=False)
    if result.returncode != 0:
        raise RuntimeError(f"pull {name} failed")
    Path(dest).write_bytes(result.stdout)
    return result.stdout


def phone_files(request):
    result = harness.adb(["shell", "run-as", harness.PKG, "ls", "files"])
    if result.returncode != 0:
        raise RuntimeError("cannot list the app's files")
    return [line.strip() for line in result.stdout.splitlines() if line.strip().startswith(request + ".")]


def build_mac_tool():
    subprocess.run(["swift", "build", "-c", "release", "--product", "cyrinx-air-link"], cwd=ROOT, check=True)
    path = subprocess.run(["swift", "build", "-c", "release", "--show-bin-path"], cwd=ROOT, check=True,
                          capture_output=True, text=True).stdout.strip()
    return Path(path) / "cyrinx-air-link"


def end_summary(summary, events):
    """What one end did, from its summary and event log."""
    out = {"role": summary.get("role"), "discovered_ms": summary.get("discovered_ms"),
           "connected_ms": summary.get("connected_ms"), "sent_sha256": summary.get("sent_sha256"),
           "outbound_outcome": summary.get("outbound_outcome"), "inbound": summary.get("inbound", [])}
    if out["discovered_ms"] is None:
        found = [e["t_ms"] for e in events if e.get("kind") == "peer-found"]
        out["discovered_ms"] = found[0] if found else None
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--serial", required=True, help="the phone")
    parser.add_argument("--seconds", type=int, default=240, help="how long each end runs at most")
    parser.add_argument("--speakers", choices=["both", "left", "right"], default="both")
    parser.add_argument("--channels", type=int, choices=[1, 2], default=2, help="phone capture channels")
    parser.add_argument("--bearer", choices=["frame", "mfsk"], default="frame")
    parser.add_argument("--mac-text", default=None)
    parser.add_argument("--mac-file", default=None, help="send this file (up to 32768 bytes) from the Mac")
    parser.add_argument("--phone-text", default=None)
    parser.add_argument("--mac-volume", type=int, default=None, help="Mac output percent, restored after")
    parser.add_argument("--outdir", default=None, help="default: retain.py's directory")
    args = parser.parse_args()
    if args.mac_text is not None and args.mac_file is not None:
        parser.error("give at most one of --mac-text and --mac-file")
    stamp = time.strftime("%Y%m%d-%H%M%S")
    mac_text = args.mac_text or f"hello from the Mac {stamp}"
    mac_bytes = Path(args.mac_file).read_bytes() if args.mac_file else mac_text.encode("utf-8")
    if len(mac_bytes) > 32768:
        parser.error("--mac-file is over the 32768-byte message limit")
    phone_text = args.phone_text or f"hello from the phone {stamp}"
    base = Path(retain.session_dir(args.outdir))
    folder = base / f"link-smoke-{args.serial}-{stamp}-{os.getpid()}"
    folder.mkdir(parents=False, exist_ok=False)
    request = f"link-smoke-{args.serial}-{time.time_ns()}"
    mac_dir = unique(folder, "mac")
    tool = build_mac_tool()
    facts = {"request": request, "serial": args.serial, "seconds": args.seconds, "speakers": args.speakers,
             "channels": args.channels, "bearer": args.bearer, "mac_text": None if args.mac_file else mac_text,
             "mac_file": args.mac_file, "mac_bytes": len(mac_bytes),
             "phone_text": phone_text,
             "revision": subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True,
                                        text=True).stdout.strip(),
             "mac_output_before": harness.mac_get_output_state()}
    with harness.exclusive_android_audio_lock("link-smoke"):
        os.environ[harness.ANDROID_SERIAL_ENV] = args.serial
        facts["phone"] = harness.collect_android_target_provenance()
        harness.android_prepare()
        am(request, "link", out_name=request, seconds=args.seconds, send_text=phone_text, channels=args.channels,
           source="unprocessed", tx_profile=14, rx_profile=12, bearer=args.bearer)
        facts["phone_begin"] = harness.logcat_wait(f"link begin: request={request} ", 30)
        volume = (harness.temporary_mac_output_state(args.mac_volume) if args.mac_volume is not None
                  else contextlib.nullcontext())
        mac_log = unique(folder, "mac.stdout.txt")
        with volume, open(mac_log, "w") as log:
            mac = subprocess.run(
                [str(tool), *(["--send-file", args.mac_file] if args.mac_file else ["--send-text", mac_text]),
                 "--speakers", args.speakers, "--seconds", str(args.seconds),
                 "--bearer", args.bearer, "--tx-profile", "12", "--rx-profile", "14", "--out", str(mac_dir)],
                stdout=log, stderr=subprocess.STDOUT, timeout=args.seconds + 60)
        facts["mac_exit"] = mac.returncode
        facts["phone_done"] = harness.logcat_wait(f"link done: request={request} ", args.seconds + 60)
        for name in phone_files(request):
            pull(name, unique(folder, f"phone.{name[len(request) + 1:]}"))
        unique(folder, "phone.log.txt").write_text(harness.android_request_log(request))
    facts["mac_output_after"] = harness.mac_get_output_state()

    def load(path):
        return json.loads(Path(path).read_text()) if Path(path).exists() else {}

    def events(path):
        p = Path(path)
        # JSON lines split on newline only: str.splitlines would also split on U+0085 and
        # U+2028, which a message's text may contain unescaped.
        return [json.loads(line) for line in p.read_text(encoding="utf-8").split("\n") if line] if p.exists() else []

    mac = end_summary(load(mac_dir / "summary.json"), events(mac_dir / "events.jsonl"))
    phone = end_summary(load(folder / "phone.summary.json"), events(folder / "phone.events.jsonl"))
    facts["mac"] = mac
    facts["phone_summary"] = phone

    def claimed_hashes(paths):
        """SHA-256 of every message the receiver actually claimed and wrote out."""
        return [hashlib.sha256(Path(path).read_bytes()).hexdigest() for path in paths]

    mac_claimed = claimed_hashes(sorted(mac_dir.glob("received-*.bin")))
    phone_claimed = claimed_hashes(sorted(folder.glob("phone.received-*.bin")))

    def delivered(sender, requested, receiver, claimed):
        expected = hashlib.sha256(requested).hexdigest()
        return {"sender_outcome": sender["outbound_outcome"], "expected_sha256": expected,
                "sender_sent_requested_text": sender["sent_sha256"] == expected,
                "receiver_has_it": expected in claimed,
                "receiver_outcomes": [i.get("outcome") for i in receiver["inbound"]]}

    rows = {"mac->phone": delivered(mac, mac_bytes, phone, phone_claimed),
            "phone->mac": delivered(phone, phone_text.encode("utf-8"), mac, mac_claimed)}
    facts["directions"] = rows
    (folder / "smoke.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
    shutil.copyfile(__file__, folder / Path(__file__).name)

    print(f"{'end':6} {'role':10} {'found_ms':>9} {'connected_ms':>12}")
    for name, end in (("mac", mac), ("phone", phone)):
        print(f"{name:6} {str(end['role']):10} {str(end['discovered_ms']):>9} {str(end['connected_ms']):>12}")
    print(f"{'direction':11} {'sender outcome':18} {'receiver':24} {'claimed match':13} expected sha256")
    passed = True
    for direction, row in rows.items():
        ok = (row["receiver_has_it"] and row["sender_sent_requested_text"]
              and row["sender_outcome"] == "receipt-confirmed")
        passed &= ok
        print(f"{direction:11} {str(row['sender_outcome']):18} {','.join(row['receiver_outcomes']) or '-':24} "
              f"{'yes' if row['receiver_has_it'] else 'no':13} {row['expected_sha256']}")
    print(f"mac tool exit {facts['mac_exit']}")
    print(f"retained: {folder}")
    print("result: " + ("PASS" if passed else "FAIL"))
    sys.exit(0 if passed else 1)


if __name__ == "__main__":
    main()
