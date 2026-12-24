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

`pair` sends one full frame of generated payload in the direction given, between the Mac's
cyrinx-air-send / cyrinx-air-receive (release builds under .build/release) and the phone. It
passes when both ends finished without error and the frame received has the SHA-256 of the one
sent. `link` passes when each end holds exactly the other's text, both have their receipts and
the Mac's tool ended without error. Every launch carries a fresh request id, and only a result
with that id is accepted. Every run writes a summary under artifacts/ios-stream/<run> (not
tracked).
"""

import argparse
import contextlib
import hashlib
import json
import os
import secrets
import shutil
import struct
import subprocess
import sys
import time
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
BUNDLE = "com.dweekly.cyrinx.hil.ios"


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


def parse_result(path):
    """The result in the file, or None when there is none that can be read yet."""
    try:
        return json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return None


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
        return parse_result(path)


class Phone:
    """A phone over USB through devicectl (ios_harness.py's mechanism)."""

    def __init__(self, identifier):
        self.identifier = identifier  # devicectl takes the phone's name or its identifier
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
        return parse_result(local)


def start(backend, scratch, env):
    """Launch one command and return the request id its result will carry."""
    if isinstance(backend, Phone):
        backend.clear_result(scratch)
    else:
        backend.clear_result()
    request = uuid.uuid4().hex
    backend.launch({**env, "CYRINX_REQUEST": request})
    return request


def finish(backend, scratch, name, request, timeout):
    """Wait for the result of that request; raise unless the command did all it was asked."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        time.sleep(2)
        result = backend.read_result(scratch) if isinstance(backend, Phone) else backend.read_result()
        if result and result.get("request") == request:
            (scratch / f"{name}.result.json").write_text(json.dumps(result, indent=2))
            if not result.get("ok"):
                raise RuntimeError(f"{name} failed: {result.get('err')}")
            return result
    raise TimeoutError(f"{name}: no result within {timeout} s (a Release build refuses commands and writes none)")


def command(backend, scratch, env, timeout):
    return finish(backend, scratch, env["CYRINX_CMD"], start(backend, scratch, env), timeout)


@contextlib.contextmanager
def phone_quiet_on_error(backend, scratch):
    """If the block fails, replace the phone's running command by one that does nothing, so it
    does not play or record after the bench lock is released."""
    try:
        yield
    except BaseException:
        with contextlib.suppress(Exception):
            start(backend, scratch, {"CYRINX_CMD": "noop"})
        raise


@contextlib.contextmanager
def mac_process(cmd, log):
    """A Mac tool running beside the phone's command. It is ended on the way out if it still
    runs, so it cannot play or record after the bench lock is released."""
    with open(log, "w") as out:
        process = subprocess.Popen(cmd, stdout=out, stderr=subprocess.STDOUT)
        try:
            yield process
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def printed_hashes(text):
    return [line.split("sha256=")[1].split()[0] for line in text.splitlines() if "sha256=" in line]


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
    ok = rx["frame_sha256"] == tx["frame_sha256"] and expected == generated
    print(f"roundtrip: sent {tx['frame_sha256']}\n  decoded {rx['frame_sha256']}\n  host generator agrees: "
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

    tool = mac_tool("cyrinx-air-send" if args.direction == "m2i" else "cyrinx-air-receive")
    scratch = scratch_dir(f"pair-{args.direction}")
    seed = secrets.randbits(63)  # new for every run, so no other sender's frame can match
    code = 0
    with (H.exclusive_android_audio_lock(f"ios_stream pair {args.direction}"),
          phone_quiet_on_error(backend, scratch)):
        if args.direction == "m2i":
            # More than any profile's frame holds: one full frame of it is sent.
            source = scratch / "payload.bin"
            source.write_bytes(payload(seed, 0, 1 << 16))
            request = start(backend, scratch, {"CYRINX_CMD": "stream_rx", "CYRINX_PROFILE": str(args.profile),
                                               "CYRINX_SECONDS": str(args.seconds), "CYRINX_OUT": "m2i"})
            time.sleep(4)  # session up and capturing before the Mac plays
            sent = run([tool, "--profile", str(args.profile), "--speakers", args.speakers,
                        "--file", str(source), "--frames", "1"], timeout=120)
            (scratch / "mac-send.txt").write_text(sent.stdout + sent.stderr)
            result = finish(backend, scratch, "stream_rx", request, timeout=args.seconds + 60)
            sent_sha, got = printed_hashes(sent.stdout), result.get("frame_sha256", [])
        else:
            log = scratch / "mac-receive.txt"
            with mac_process([tool, "--profile", str(args.profile), "--seconds",
                              str(args.seconds), "--out", str(scratch / "mac-rx")], log) as receiver:
                time.sleep(2)
                result = command(backend, scratch, {"CYRINX_CMD": "stream_tx", "CYRINX_SINK": "speaker",
                                                    "CYRINX_PROFILE": str(args.profile), "CYRINX_FRAMES": "1",
                                                    "CYRINX_SEED": str(seed), "CYRINX_SPEAKERS": args.speakers,
                                                    "CYRINX_OUT": "i2m"}, timeout=120)
                code = receiver.wait(timeout=args.seconds + 60)
            sent_sha, got = result.get("frame_sha256", []), printed_hashes(log.read_text())
    ok = code == 0 and bool(sent_sha) and all(s in got for s in sent_sha)
    summary = {"direction": args.direction, "profile": args.profile, "seed": seed, "mac_exit": code,
               "sent": sent_sha, "received": got,
               "pass": ok, "phone": {k: result.get(k) for k in ("route", "session", "timing", "state")}}
    (scratch / "summary.json").write_text(json.dumps(summary, indent=2))
    print(json.dumps(summary, indent=2))
    return 0 if ok else 1


def link(backend, args):
    if not isinstance(backend, Phone):
        raise SystemExit("link plays and records sound: phone backend only")
    import harness as H

    tool = mac_tool("cyrinx-air-link")
    scratch = scratch_dir("link")
    log = scratch / "mac-link.txt"
    with H.exclusive_android_audio_lock("ios_stream link"), phone_quiet_on_error(backend, scratch):
        with mac_process([tool, "--send-text", args.mac_text, "--speakers", args.speakers,
                          "--seconds", str(args.seconds), "--out", str(scratch / "mac")], log) as mac:
            result = command(backend, scratch, {"CYRINX_CMD": "link", "CYRINX_SECONDS": str(args.seconds),
                                                "CYRINX_SPEAKERS": args.speakers,
                                                "CYRINX_SEND_TEXT": args.phone_text, "CYRINX_OUT": "link"},
                             timeout=args.seconds + 120)
            code = mac.wait(timeout=args.seconds + 120)
    summary = link_summary(scratch / "mac", code, result, args.mac_text, args.phone_text)
    (scratch / "summary.json").write_text(json.dumps(summary, indent=2))
    print(json.dumps(summary, indent=2))
    return 0 if summary["pass"] else 1


def link_summary(mac_dir, mac_exit, phone, mac_text, phone_text):
    """Whether each end holds exactly the other's text and both got their receipts."""
    def digest(data):
        return hashlib.sha256(data).hexdigest()

    path = mac_dir / "summary.json"
    mac = json.loads(path.read_text()) if path.exists() else {}
    mac_has = [digest(p.read_bytes()) for p in sorted(mac_dir.glob("received-*.bin"))]
    checks = {
        "mac_tool_ended_well": mac_exit == 0,
        "mac_has_phone_text": digest(phone_text.encode()) in mac_has,
        "phone_has_mac_text": digest(mac_text.encode()) in phone.get("claimed_sha256", []),
        "mac_receipt": mac.get("outbound_outcome") == "receipt-confirmed",
        "phone_receipt": phone.get("outbound_outcome") == "receipt-confirmed",
    }
    return {"pass": all(checks.values()), **checks, "mac_exit": mac_exit, "timing": phone.get("timing")}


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
