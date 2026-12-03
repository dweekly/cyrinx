#!/usr/bin/env python3
"""Drive the iOS HIL app's stream and link commands (StreamCommands.swift, LinkCommands.swift).

The app is launched with CYRINX_* environment variables, runs one command, and writes
result.json plus its outputs to its Documents container, which this script pulls back: with
`xcrun devicectl` for a phone (as ios_harness.py does) or `xcrun simctl` for a simulator. Only
a paired, trusted host with Developer Mode on the phone can launch the app with an
environment, which is the command channel's whole surface.

No sound (any backend):
  ios_stream.py --device D17P probe            # what the audio session grants
  ios_stream.py --simulator UDID roundtrip     # stream_tx to a file, stream_file back, hashes
  ios_stream.py --simulator UDID selftest      # two links in the app, simulated channel

Acoustic bench only, phone backend, under the bench audio lock (harness.py):
  ios_stream.py --device D17P pair --direction m2i --profile 8 --speakers right
  ios_stream.py --device D17P pair --direction i2m --profile 8
  ios_stream.py --device D17P link --seconds 240 --mac-text "hello from the Mac"

`pair` sends one frame of generated payload each way between the Mac's cyrinx-air-send /
cyrinx-air-receive (release builds under .build/release) and the phone, and passes when the
receiver's payload SHA-256 equals the sender's. Every run writes its pulled files and a
summary under artifacts/ios-stream/<run> (not tracked).
"""

import argparse
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
BUNDLE = "com.dweekly.cyrinx.hil.ios"
# devicectl identifiers of the bench phones (`xcrun devicectl list devices`).
DEVICES = {"D17P": "00008150-0011654A1EF0401C", "D15P": "00008130-001C082C04C1401C"}


def run(cmd, timeout=180, check=True):
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if check and result.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd)} failed ({result.returncode}): {result.stderr or result.stdout}")
    return result


def payload(seed, index, length):
    """StreamPayloads.generate in the app; android_stream.payload on the host."""
    out = bytearray()
    counter = 0
    while len(out) < length:
        digest = hashlib.sha256(b"cyrinx-stream-payload-v1" + struct.pack("<QII", seed, index, counter)).digest()
        out += digest[: length - len(out)]
        counter += 1
    return bytes(out)


class Simulator:
    """A simulator the caller created; files are read from the app's data container."""

    def __init__(self, udid):
        self.udid = udid
        self.name = f"simulator {udid}"

    def container(self):
        path = run(["xcrun", "simctl", "get_app_container", self.udid, BUNDLE, "data"]).stdout.strip()
        return Path(path) / "Documents"

    def clear_result(self):
        stale = self.container() / "result.json"
        if stale.exists():
            stale.unlink()

    def launch(self, env):
        child = dict(os.environ)
        child.update({f"SIMCTL_CHILD_{k}": v for k, v in env.items()})
        result = subprocess.run(
            ["xcrun", "simctl", "launch", "--terminate-running-process", self.udid, BUNDLE],
            capture_output=True, text=True, env=child, timeout=60)
        if result.returncode != 0:
            raise RuntimeError(f"simctl launch failed: {result.stderr or result.stdout}")

    def pull(self, name, destination):
        shutil.copyfile(self.container() / name, destination)

    def read_result(self):
        path = self.container() / "result.json"
        return json.loads(path.read_text()) if path.exists() else None


class Phone:
    """A phone over USB through devicectl (ios_harness.py's mechanism)."""

    def __init__(self, identifier):
        self.identifier = DEVICES.get(identifier, identifier)
        self.name = f"device {identifier}"

    def devicectl(self, args, timeout=180):
        return run(["xcrun", "devicectl"] + args, timeout=timeout)

    def clear_result(self, scratch):
        # devicectl cannot delete: overwrite with a placeholder that is not a result.
        placeholder = scratch / "_placeholder.json"
        placeholder.write_text(json.dumps({"stale": True}))
        self.devicectl(["device", "copy", "to", "--device", self.identifier, "--domain-type", "appDataContainer",
                        "--domain-identifier", BUNDLE, "--source", str(placeholder),
                        "--destination", "Documents/result.json"])

    def launch(self, env):
        result = run(["xcrun", "devicectl", "device", "process", "launch", "--device", self.identifier,
                      "--terminate-existing", "--environment-variables", json.dumps(env), BUNDLE],
                     timeout=60, check=False)
        text = result.stdout + result.stderr
        if result.returncode != 0:
            hint = " (unlock the phone; the app must be in the foreground)" if "Locked" in text else ""
            raise RuntimeError(f"devicectl launch failed{hint}: {text.strip()}")

    def pull(self, name, destination):
        if Path(destination).exists():
            Path(destination).unlink()
        self.devicectl(["device", "copy", "from", "--device", self.identifier, "--domain-type",
                        "appDataContainer", "--domain-identifier", BUNDLE, "--source", f"Documents/{name}",
                        "--destination", str(destination)])

    def read_result(self, scratch):
        local = scratch / "_result.json"
        try:
            self.pull("result.json", local)
        except RuntimeError:
            return None
        data = json.loads(local.read_text())
        return None if data.get("stale") else data


def command(backend, scratch, env, timeout):
    """Launch one command and wait for its result.json."""
    if isinstance(backend, Phone):
        backend.clear_result(scratch)
    else:
        backend.clear_result()
    backend.launch(env)
    deadline = time.time() + timeout
    while time.time() < deadline:
        time.sleep(2)
        result = backend.read_result(scratch) if isinstance(backend, Phone) else backend.read_result()
        if result and result.get("cmd") == env["CYRINX_CMD"]:
            (scratch / f"{env['CYRINX_CMD']}.result.json").write_text(json.dumps(result, indent=2))
            if not result.get("ok"):
                raise RuntimeError(f"{env['CYRINX_CMD']} failed: {result.get('err') or result.get('refused')}")
            return result
    raise TimeoutError(f"{env['CYRINX_CMD']}: no result within {timeout} s")


def scratch_dir(label):
    path = ROOT / "artifacts" / "ios-stream" / f"{time.strftime('%Y%m%d-%H%M%S')}-{label}"
    path.mkdir(parents=True)
    return path


def roundtrip(backend, args):
    scratch = scratch_dir("roundtrip")
    tx = command(backend, scratch, {"CYRINX_CMD": "stream_tx", "CYRINX_SINK": "file", "CYRINX_PROFILE":
                                    str(args.profile), "CYRINX_FRAMES": "3", "CYRINX_SEED": "1",
                                    "CYRINX_OUT": "rt"}, timeout=120)
    rx = command(backend, scratch, {"CYRINX_CMD": "stream_file", "CYRINX_IN": "rt.f32", "CYRINX_PROFILE":
                                    str(args.profile), "CYRINX_OUT": "rtrx"}, timeout=300)
    expected = tx["sha256"]
    generated = [hashlib.sha256(payload(1, i, tx["payload_bytes"])).hexdigest() for i in range(3)]
    ok = rx["frame_sha256"] == expected == generated
    print(f"roundtrip: sent {expected}\n  decoded {rx['frame_sha256']}\n  host generator agrees: "
          f"{generated == expected}\n  {'PASS' if ok else 'FAIL'}")
    return 0 if ok else 1


def selftest(backend, args):
    scratch = scratch_dir("selftest")
    result = command(backend, scratch, {"CYRINX_CMD": "link_selftest", "CYRINX_SECONDS": "300",
                                        "CYRINX_SEND_SIZE": "2000"}, timeout=600)
    print(f"link_selftest: passed={result.get('passed')} simulated={result.get('simulated_seconds')} s "
          f"wall={result.get('wall_seconds'):.1f} s")
    return 0 if result.get("passed") else 1


def probe(backend, args):
    scratch = scratch_dir("probe")
    env = {"CYRINX_CMD": "session_probe", "CYRINX_SPEAKERS": args.speakers}
    result = command(backend, scratch, env, timeout=60)
    print(json.dumps({k: result.get(k) for k in ("route", "session", "notes")}, indent=2))
    return 0


def mac_tool(name):
    path = ROOT / ".build" / "release" / name
    if not path.exists():
        raise SystemExit(f"build it first: swift build -c release --product {name}")
    return str(path)


def pair(backend, args):
    if not isinstance(backend, Phone):
        raise SystemExit("pair plays and records sound: phone backend only")
    import harness as H  # the bench audio lock and Mac volume helpers

    scratch = scratch_dir(f"pair-{args.direction}")
    with H.exclusive_android_audio_lock(f"ios_stream pair {args.direction}"):
        if args.direction == "m2i":
            backend.clear_result(scratch)
            backend.launch({"CYRINX_CMD": "stream_rx", "CYRINX_PROFILE": str(args.profile),
                            "CYRINX_SECONDS": str(args.seconds), "CYRINX_OUT": "m2i"})
            time.sleep(4)  # session up and capturing before the Mac plays
            sent = run([mac_tool("cyrinx-air-send"), "--profile", str(args.profile), "--speakers", args.speakers,
                        "--frames", "1"], timeout=120)
            (scratch / "mac-send.txt").write_text(sent.stdout + sent.stderr)
            result = None
            deadline = time.time() + args.seconds + 60
            while time.time() < deadline and not (result and result.get("cmd") == "stream_rx"):
                time.sleep(3)
                result = backend.read_result(scratch)
            if not result:
                raise TimeoutError("stream_rx produced no result")
            sent_sha = [line.split("sha256=")[1].split()[0] for line in sent.stdout.splitlines() if "sha256=" in line]
            got = result.get("frame_sha256", [])
        else:
            mac_out = scratch / "mac-rx"
            receiver = subprocess.Popen([mac_tool("cyrinx-air-receive"), "--profile", str(args.profile),
                                         "--seconds", str(args.seconds), "--out", str(mac_out)],
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            time.sleep(2)
            result = command(backend, scratch, {"CYRINX_CMD": "stream_tx", "CYRINX_SINK": "speaker",
                                                "CYRINX_PROFILE": str(args.profile), "CYRINX_FRAMES": "1",
                                                "CYRINX_SEED": "1", "CYRINX_OUT": "i2m"}, timeout=120)
            output, _ = receiver.communicate(timeout=args.seconds + 60)
            (scratch / "mac-receive.txt").write_text(output)
            sent_sha = result.get("sha256", [])
            got = [line.split("sha256=")[1].split()[0] for line in output.splitlines() if "sha256=" in line]
    ok = bool(sent_sha) and all(s in got for s in sent_sha)
    summary = {"direction": args.direction, "profile": args.profile, "sent": sent_sha, "received": got,
               "pass": ok, "phone": {k: result.get(k) for k in ("route", "session", "timing", "state")}}
    (scratch / "summary.json").write_text(json.dumps(summary, indent=2))
    print(json.dumps(summary, indent=2))
    return 0 if ok else 1


def link(backend, args):
    if not isinstance(backend, Phone):
        raise SystemExit("link plays and records sound: phone backend only")
    import harness as H

    scratch = scratch_dir("link")
    with H.exclusive_android_audio_lock("ios_stream link"):
        mac = subprocess.Popen([mac_tool("cyrinx-air-link"), "--send-text", args.mac_text, "--speakers",
                                args.speakers, "--seconds", str(args.seconds), "--out", str(scratch / "mac")],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        result = command(backend, scratch, {"CYRINX_CMD": "link", "CYRINX_SECONDS": str(args.seconds),
                                            "CYRINX_SEND_TEXT": args.phone_text, "CYRINX_OUT": "link"},
                         timeout=args.seconds + 120)
        output, _ = mac.communicate(timeout=args.seconds + 120)
    (scratch / "mac-link.txt").write_text(output)
    print(json.dumps({k: result.get(k) for k in ("delivered", "outbound_outcome", "inbound", "timing")}, indent=2))
    return 0 if result.get("delivered") else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--device", help="D17P, D15P or a devicectl identifier")
    target.add_argument("--simulator", help="UDID of a simulator you created")
    parser.add_argument("--profile", type=int, default=8)
    parser.add_argument("--speakers", default="both", choices=["both", "left", "right"])
    parser.add_argument("--seconds", type=int, default=40)
    parser.add_argument("--direction", choices=["m2i", "i2m"], default="m2i")
    parser.add_argument("--mac-text", default="hello from the Mac")
    parser.add_argument("--phone-text", default="hello from the iPhone")
    parser.add_argument("action", choices=["probe", "roundtrip", "selftest", "pair", "link"])
    args = parser.parse_args()
    backend = Phone(args.device) if args.device else Simulator(args.simulator)
    actions = {"probe": probe, "roundtrip": roundtrip, "selftest": selftest, "pair": pair, "link": link}
    return actions[args.action](backend, args)


if __name__ == "__main__":
    sys.exit(main())
