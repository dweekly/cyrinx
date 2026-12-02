#!/usr/bin/env python3
"""Acoustic smoke transfer of the on-device Android streaming path, in either direction.

  --direction down   The Mac plays frames it rendered with the C batch encoder (the host is the
                     transmitter here, and that side is not on-device); each phone records with
                     AudioRecord and decodes on the phone with the C streaming receiver through
                     JNI (`stream_rx`). The host reads back only payload hashes and bytes.
  --direction up     Each phone transmits on the phone with the C streaming transmitter into
                     AudioTrack (`stream_tx`); the Mac records with its own microphone and decodes
                     with the same C streaming receiver, as its own acoustic endpoint.

Either way the host does no signal processing on the phone's behalf: it generates payloads
(the generator in scripts/android_stream.py, shared with the app) and compares SHA-256 hashes
of what each end delivered. One row per frame: PASS when the delivered payload equals the
transmitted one.

It takes the bench audio lock, names every recording and request uniquely, and retains
everything under scratch/garage/retain.py's directory (outside the checkout). Volume is not
changed unless --mac-volume or --phone-volume is given; then it is set, read back, and restored.

Usage:
  android_stream_smoke.py --direction down --serial 38291JEHN00306 [--serial ZT4226T9HB]
                          [--profile 8] [--frames 3] [--payload-bytes N] [--mac-volume PCT]
  android_stream_smoke.py --direction up --serial 38291JEHN00306 [--phone-volume INDEX]
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import android_stream as stream  # noqa: E402
import harness  # noqa: E402
import retain  # noqa: E402

LEAD, GAP, TAIL = 24000, 12000, 24000
# Default profile. The desk profiles are registered and accepted by --profile; the planned
# defaults are 12 (Mac to phone) and 14 (phone to Mac), not switched until they are measured here.
DEFAULT_PROFILE = {"down": 8, "up": 8}


def am(request, cmd, **extras):
    args = ["shell", "am", "start", "-n", harness.ACT, "--es", "cmd", cmd, "--es", "request_id", request]
    for key, value in extras.items():
        flag = "--ei" if isinstance(value, int) and not isinstance(value, bool) else "--es"
        args += [flag, key, str(value)]
    result = harness.adb(args)
    if result.returncode != 0:
        raise RuntimeError(f"am start {cmd} failed: {result.stderr}")


def pull(name, dest):
    result = harness.adb(["exec-out", "run-as", harness.PKG, "cat", f"files/{name}"], text=False)
    if result.returncode != 0:
        raise RuntimeError(f"pull {name} failed")
    Path(dest).write_bytes(result.stdout)
    return result.stdout


def unique(folder, name):
    path = Path(folder) / name
    if path.exists():
        raise SystemExit(f"refusing to reuse a recording name: {path}")
    return path


def down(codec, profile_id, payloads, serial, folder, args):
    profile = codec.profile(profile_id)
    wave, starts = stream.schedule(codec, profile, payloads, LEAD, GAP, TAIL)
    request = f"smoke-down-{serial}-{time.time_ns()}"
    harness.android_prepare()
    am(request, "stream_rx", action="start", profile=profile_id, channels=2, source="unprocessed",
       out_name=request)
    begin = harness.logcat_wait(f"stream_rx begin: request={request} ", 20)
    time.sleep(1.0)
    if args.mac_volume is not None:
        with harness.temporary_mac_output_state(args.mac_volume):
            harness.mac_play(wave)
    else:
        harness.mac_play(wave)
    time.sleep(2.0 + TAIL / 48000)
    am(request, "stream_rx", action="stop")
    done = harness.logcat_wait(f"stream_rx done: request={request} ", 60)
    events_raw = pull(f"{request}.events.jsonl", unique(folder, f"{request}.events.jsonl"))
    pull(f"{request}.payloads.bin", unique(folder, f"{request}.payloads.bin"))
    pull(f"{request}.summary.json", unique(folder, f"{request}.summary.json"))
    unique(folder, f"{request}.log.txt").write_text("\n".join(harness.android_request_log(request)) + "\n")
    events = [json.loads(line) for line in events_raw.decode().splitlines() if line]
    frames = [e for e in events if e["kind"] == "frame"]
    return {"request": request, "begin": begin, "done": done, "frames": frames,
            "gaps": [e for e in events if e["kind"] == "gap"], "tx_starts": starts,
            "tx_float32_sha256": stream.sha256(wave.astype("<f4").tobytes())}


def up(codec, profile_id, payloads, serial, folder, args):
    profile = codec.profile(profile_id)
    frame_samples, _ = codec.sizes(profile)
    duration = (LEAD + len(payloads) * (frame_samples + GAP) + TAIL) / 48000 + 6.0
    request = f"smoke-up-{serial}-{time.time_ns()}"
    capture_path = unique(folder, f"{request}.mac.f32")
    harness.android_prepare()
    result = {}

    def record():
        result["x"] = harness.mac_record(duration)

    recorder = threading.Thread(target=record)
    recorder.start()
    time.sleep(0.5)
    extras = {"profile": profile_id, "frames": len(payloads), "payload_bytes": len(payloads[0]),
              "seed": args.seed, "sink": "speaker", "out_name": request,
              "lead_in_samples": LEAD, "gap_samples": GAP, "tail_samples": TAIL}
    if args.phone_volume is not None:
        extras["media_volume"] = args.phone_volume
    am(request, "stream_tx", **extras)
    done = harness.logcat_wait(f"stream_tx done: request={request} ", duration + 30)
    recorder.join()
    capture = np.asarray(result["x"], dtype="<f4")
    capture.tofile(capture_path)
    pull(f"{request}.tx.jsonl", unique(folder, f"{request}.tx.jsonl"))
    pull(f"{request}.tx.summary.json", unique(folder, f"{request}.tx.summary.json"))
    unique(folder, f"{request}.log.txt").write_text("\n".join(harness.android_request_log(request)) + "\n")
    events = codec.stream_decode(profile, capture)
    frames = [{k: v for k, v in e.items() if k != "payload"} for e in events if e["kind"] == "frame"]
    return {"request": request, "done": done, "frames": frames, "gaps": [e for e in events if e["kind"] == "gap"],
            "mac_capture": capture_path.name, "mac_capture_float32_sha256": stream.sha256(capture.tobytes())}


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--direction", choices=["down", "up"], required=True)
    parser.add_argument("--serial", action="append", default=[], required=True, help="each phone once")
    parser.add_argument("--profile", type=int, default=None)
    parser.add_argument("--frames", type=int, default=3)
    parser.add_argument("--payload-bytes", type=int, default=None, help="default: the profile's full frame")
    parser.add_argument("--seed", type=int, default=None, help="default: a new seed per run")
    parser.add_argument("--mac-volume", type=int, default=None, help="down: Mac output percent, restored after")
    parser.add_argument("--phone-volume", type=int, default=None, help="up: phone media index, restored after")
    parser.add_argument("--outdir", default=None, help="default: retain.py's directory")
    args = parser.parse_args()
    if len(set(args.serial)) != len(args.serial):
        raise SystemExit("name each phone's --serial once")
    profile_id = args.profile or DEFAULT_PROFILE[args.direction]
    args.seed = args.seed if args.seed is not None else int(time.time()) % 2_000_000_000
    base = Path(retain.session_dir(args.outdir))
    folder = base / f"android-stream-smoke-{args.direction}-{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}"
    folder.mkdir(parents=False, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="cyrinx-smoke-") as build:
        codec = stream.Codec(build)
        profile = codec.profile(profile_id)
        _, capacity = codec.sizes(profile)
        length = args.payload_bytes or capacity
        if not 1 <= length <= capacity:
            raise SystemExit(f"--payload-bytes must be 1..{capacity} for profile {profile_id}")
        payloads = [stream.payload(args.seed, i, length) for i in range(args.frames)]
        # A short payload is zero-filled to the frame by the encoder; compare that.
        expected = [stream.sha256(p + bytes(capacity - len(p))) for p in payloads]
        facts = {"direction": args.direction, "profile": profile_id, "identity": bytes(profile.identity_sha256).hex(),
                 "frames": args.frames, "payload_bytes": length, "seed": args.seed, "expected_sha256": expected,
                 "transmitter": "Mac, C batch encoder on the host" if args.direction == "down"
                 else "phone, C streaming transmitter on the phone",
                 "receiver": "phone, C streaming receiver on the phone" if args.direction == "down"
                 else "Mac, C streaming receiver on the Mac's own capture",
                 "revision": subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True,
                                            text=True).stdout.strip(),
                 "mac_output_before": harness.mac_get_output_state(), "phones": {}, "runs": {}}
        rows = []
        with harness.exclusive_android_audio_lock(f"android-stream-smoke-{args.direction}"):
            for serial in args.serial:
                os.environ[harness.ANDROID_SERIAL_ENV] = serial
                facts["phones"][serial] = harness.collect_android_target_provenance()
                phone_folder = folder / serial
                phone_folder.mkdir()
                run = (down if args.direction == "down" else up)(codec, profile_id, payloads, serial, phone_folder, args)
                facts["runs"][serial] = run
                delivered = {f["payload_sha256"]: f for f in run["frames"]}
                for index, sha in enumerate(expected):
                    frame = delivered.get(sha)
                    rows.append((args.direction, facts["phones"][serial]["model"], serial, index,
                                 f"{frame['blocks_ok']}/{frame['blocks_total']}" if frame else "-",
                                 "PASS" if frame else "FAIL"))
                extra = [f for f in run["frames"] if f["payload_sha256"] not in expected]
                facts["runs"][serial]["unexpected_frames"] = len(extra)
        facts["mac_output_after"] = harness.mac_get_output_state()
        (folder / "smoke.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
        shutil.copyfile(__file__, folder / Path(__file__).name)
    print(f"{'direction':9} {'phone':16} {'serial':16} {'frame':5} {'blocks':9} result")
    for row in rows:
        print(f"{row[0]:9} {row[1]:16} {row[2]:16} {row[3]:5} {row[4]:9} {row[5]}")
    for serial, run in facts["runs"].items():
        print(f"{serial}: {len(run['frames'])} frames delivered, {len(run['gaps'])} gaps, "
              f"{run['unexpected_frames']} frames with other payloads")
    print(f"retained: {folder}")
    passed = all(row[5] == "PASS" for row in rows)
    print("result: " + ("PASS" if passed else "FAIL"))
    sys.exit(0 if passed else 1)


if __name__ == "__main__":
    main()
