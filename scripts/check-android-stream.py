#!/usr/bin/env python3
"""File-fed checks of the Android streaming path on attached phones. No audio is played or recorded.

Each check pushes generated float32 PCM to the HIL app and runs it through the same JNI
streaming receiver the microphone path uses (`stream_file`), or has the app's streaming
transmitter render to a file (`stream_tx sink=file`), then compares on the host:

  parity    every frame the phone reports equals a host batch decode of the same window of the
            same PCM (status, receiver, reason, block counts, ordered mask, payload bytes,
            identity, metrics within 1e-9), equals the host's own streaming decode of the file
            (frame and window positions), and carries the transmitted payload
  bench     streaming throughput as a real-time factor: audio seconds over the worker thread's
            CPU seconds, with the file fed as fast as the worker consumes it
  selftest  the app's lifecycle checks (stop/restart, short reads, a one-slot event queue, a
            full transmit queue, transmit-to-file then receive)
  txfile    frames the phone's transmitter rendered equal host batch encodes of the same
            payloads, and decode to them

This is replay evidence, not over-the-air evidence. The run takes the bench audio lock so it
never overlaps an acoustic campaign on the same phones.

Usage:
  check-android-stream.py --serial SERIAL [--serial SERIAL] [--install] [--parts parity,bench,selftest,txfile]
                          [--profile 8] [--bench-profile 8 --bench-profile 3] [--report PATH]
"""
import argparse
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import android_stream as stream  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
APK = ROOT / "Apps/HIL/android/app/build/outputs/apk/debug/app-debug.apk"
FIXTURE = ROOT / "Tests/Fixtures/conformance/registered-8-sparse.f32"
METRIC_TOLERANCE = 1e-9
DESK_PROFILE = 12


class Phone:
    def __init__(self, serial):
        self.serial = serial
        self.model = self.shell("getprop", "ro.product.model").strip()
        self.fingerprint = self.shell("getprop", "ro.build.fingerprint").strip()
        self.abi = self.shell("getprop", "ro.product.cpu.abi").strip()

    def adb(self, *args, binary=False, check=True):
        done = subprocess.run(["adb", "-s", self.serial, *map(str, args)], capture_output=True, text=not binary)
        if check and done.returncode != 0:
            raise RuntimeError(f"{self.serial}: adb {' '.join(map(str, args))} failed: {done.stderr}")
        return done.stdout

    def shell(self, *args):
        return self.adb("shell", *args)

    def push_input(self, local, name):
        remote = f"/data/local/tmp/{name}"
        self.adb("push", local, remote)
        self.adb("shell", "run-as", stream.PACKAGE, "cp", remote, f"files/{name}")
        self.adb("shell", "rm", "-f", remote)

    def pull(self, name):
        return self.adb("exec-out", "run-as", stream.PACKAGE, "cat", f"files/{name}", binary=True)

    def remove(self, *names):
        self.adb("shell", "run-as", stream.PACKAGE, "rm", "-f", *[f"files/{n}" for n in names], check=False)

    def command(self, cmd, request, **extras):
        args = ["shell", "am", "start", "-n", stream.ACTIVITY, "--es", "cmd", cmd, "--es", "request_id", request]
        for key, value in extras.items():
            flag = "--ei" if isinstance(value, int) and not isinstance(value, bool) else (
                "--ef" if isinstance(value, float) else "--ez" if isinstance(value, bool) else "--es")
            args += [flag, key, str(value).lower() if isinstance(value, bool) else str(value)]
        self.adb(*args)

    def wait(self, pattern, timeout):
        start = time.time()
        while time.time() - start < timeout:
            log = self.adb("logcat", "-d", "-s", stream.TAG)
            for line in log.splitlines():
                if pattern in line:
                    return line
            time.sleep(1.0)
        raise TimeoutError(f"{self.serial}: no '{pattern}' within {timeout}s")

    def request_lines(self, request):
        return [line for line in self.adb("logcat", "-d", "-s", stream.TAG).splitlines() if f"request={request} " in line]


def acquire_lock():
    """Enter the bench audio lock, waiting while an acoustic campaign holds it."""
    sys.path.insert(0, str(ROOT / "scratch/hw20k"))
    import harness

    while True:
        manager = harness.exclusive_android_audio_lock("check-android-stream")
        try:
            manager.__enter__()
            return manager
        except RuntimeError as error:
            print(f"waiting: {error}", flush=True)
            time.sleep(30)


def generated_case(codec, name, profile_id, frames, channels, seed, noise=0.002):
    profile = codec.profile(profile_id)
    _, capacity = codec.sizes(profile)
    payloads = [stream.payload(seed, i, capacity) for i in range(frames)]
    wave, starts = stream.schedule(codec, profile, payloads)
    rng = np.random.default_rng(seed)
    primary = wave + rng.normal(0, noise, wave.shape).astype(np.float32)
    if channels == 2:
        secondary = 0.5 * wave + rng.normal(0, noise, wave.shape).astype(np.float32)
        pcm = np.stack([primary, secondary], axis=1)
    else:
        pcm = primary
    return {"name": name, "profile": profile_id, "channels": channels, "pcm": pcm.astype(np.float32),
            "payloads": payloads, "starts": starts}


def fixture_case():
    pcm = np.fromfile(FIXTURE, dtype="<f4")
    return {"name": "fixture-registered-8-sparse", "profile": 8, "channels": 1, "pcm": pcm, "payloads": None,
            "starts": None}


def run_file(phone, case, workdir, chunk=480, pace=0.0, timeout=900):
    request = f"sf-{case['name']}-{secrets.token_hex(4)}"
    local = Path(workdir) / f"{request}.f32"
    case["pcm"].astype("<f4").tofile(local)
    phone.push_input(local, f"{request}.f32")
    try:
        phone.command("stream_file", request, path=f"{request}.f32", profile=case["profile"],
                      channels=case["channels"], chunk_frames=chunk, pace=float(pace), out_name=request)
        done = phone.wait(f"stream_file done: request={request} ", timeout)
        events = [json.loads(line) for line in phone.pull(f"{request}.events.jsonl").decode().splitlines() if line]
        payloads = phone.pull(f"{request}.payloads.bin")
        summary = json.loads(phone.pull(f"{request}.summary.json"))
    finally:
        phone.remove(f"{request}.f32", f"{request}.events.jsonl", f"{request}.payloads.bin", f"{request}.summary.json")
    for event in events:
        if event["kind"] == "frame":
            event["payload"] = payloads[event["payload_offset"]:event["payload_offset"] + event["payload_bytes"]]
    return request, done, events, summary


def compare_case(codec, case, events):
    """Field-by-field comparison; returns a list of failure strings (empty is a pass)."""
    failures = []
    profile = codec.profile(case["profile"])
    pcm = case["pcm"]
    frames = [e for e in events if e["kind"] == "frame"]
    gaps = [e for e in events if e["kind"] == "gap"]
    if gaps:
        failures.append(f"{len(gaps)} gap events on a file with no discontinuity")
    host_stream = [e for e in codec.stream_decode(profile, pcm) if e["kind"] == "frame"]
    if len(host_stream) != len(frames):
        failures.append(f"phone delivered {len(frames)} frames, host stream {len(host_stream)}")
    worst = 0.0
    for index, frame in enumerate(frames):
        window = pcm[frame["window_start"]:frame["window_end"]]
        host = codec.decode(profile, window)
        label = f"frame {index}"
        for key in ("status", "receiver", "reason", "blocks_total", "blocks_ok", "mask", "identity"):
            if frame[key] != host[key]:
                failures.append(f"{label}: {key} phone={frame[key]} host={host[key]}")
        if frame["payload"] != host["payload"]:
            failures.append(f"{label}: payload bytes differ from host batch decode")
        if stream.sha256(frame["payload"]) != frame["payload_sha256"]:
            failures.append(f"{label}: payload does not match the phone's own hash")
        for key in ("evm_rms", "primary_holdout_pilot_rms", "mrc_holdout_pilot_rms"):
            a, b = frame[key], host[key]
            if not np.isfinite(b):
                # The app writes a non-finite metric as Kotlin's text for it.
                if a != {float("inf"): "Infinity", float("-inf"): "-Infinity"}.get(b, "NaN"):
                    failures.append(f"{label}: {key} phone={a} host={b}")
                continue
            if isinstance(a, str):
                failures.append(f"{label}: {key} phone={a} host={b!r}")
                continue
            worst = max(worst, abs(a - b))
            if abs(a - b) > METRIC_TOLERANCE:
                failures.append(f"{label}: {key} phone={a!r} host={b!r}")
        if index < len(host_stream):
            other = host_stream[index]
            for key in ("frame_start", "frame_end", "window_start", "window_end", "mask", "payload_sha256"):
                if frame[key] != other[key]:
                    failures.append(f"{label}: {key} phone={frame[key]} host stream={other[key]}")
        if case["payloads"] is not None:
            if index >= len(case["payloads"]):
                failures.append(f"{label}: more frames than transmitted")
            elif frame["payload"] != case["payloads"][index]:
                failures.append(f"{label}: payload differs from the transmitted bytes ({frame['blocks_ok']}/"
                                f"{frame['blocks_total']} blocks)")
            elif frame["frame_start"] != case["starts"][index]:
                failures.append(f"{label}: frame start {frame['frame_start']} != scheduled {case['starts'][index]}")
    if case["payloads"] is not None and len(frames) != len(case["payloads"]):
        failures.append(f"{len(frames)} frames delivered, {len(case['payloads'])} transmitted")
    return failures, worst


def part_parity(codec, phones, args, workdir, report):
    cases = [
        generated_case(codec, f"p{args.profile}-mono", args.profile, 3, 1, 101),
        generated_case(codec, f"p{args.profile}-stereo", args.profile, 3, 2, 102),
        fixture_case(),
    ]
    if args.profile != 3:
        cases.append(generated_case(codec, "p3-mono", 3, 2, 1, 103))
    # A desk profile, outside the v2 view: the phone and host look profiles up in the whole registry.
    if args.profile != DESK_PROFILE:
        cases.append(generated_case(codec, f"p{DESK_PROFILE}-mono", DESK_PROFILE, 2, 1, 104))
    rows = []
    for phone in phones:
        for case in cases:
            request, done, events, summary = run_file(phone, case, workdir)
            failures, worst = compare_case(codec, case, events)
            frames = [e for e in events if e["kind"] == "frame"]
            rows.append({"serial": phone.serial, "model": phone.model, "case": case["name"], "request": request,
                         "frames": len(frames), "blocks": [f"{f['blocks_ok']}/{f['blocks_total']}" for f in frames],
                         "max_metric_diff": worst, "failures": failures, "passed": not failures,
                         "summary_state": summary["report"]["state"]})
            print(f"parity {phone.model:16} {case['name']:28} frames={len(frames)} "
                  f"max_metric_diff={worst:.1e} {'PASS' if not failures else 'FAIL'}", flush=True)
            for failure in failures:
                print(f"    {failure}")
    report["parity"] = rows
    return all(row["passed"] for row in rows)


def part_bench(codec, phones, args, workdir, report):
    rows = []
    for phone in phones:
        for profile_id in args.bench_profile:
            for channels in (1, 2):
                case = generated_case(codec, f"bench-p{profile_id}-{channels}ch", profile_id, args.bench_frames,
                                      channels, 200 + profile_id)
                request, done, events, summary = run_file(phone, case, workdir)
                failures, _ = compare_case(codec, case, events)
                row = {"serial": phone.serial, "model": phone.model, "profile": profile_id, "channels": channels,
                       "frames": sum(e["kind"] == "frame" for e in events), "audio_s": summary["audio_s"],
                       "worker_cpu_s": summary["worker_cpu_s"], "rtf_worker_cpu": summary["rtf_worker_cpu"],
                       "wall_s": summary["wall_s"], "rtf_wall": summary["rtf_wall"], "parity_failures": failures}
                rows.append(row)
                print(f"bench  {phone.model:16} profile={profile_id} channels={channels} "
                      f"audio={row['audio_s']:.1f}s worker_cpu={row['worker_cpu_s']:.2f}s "
                      f"rtf_cpu={row['rtf_worker_cpu']:.1f}x rtf_wall={row['rtf_wall']:.1f}x "
                      f"{'parity ok' if not failures else 'PARITY FAIL'}", flush=True)
    report["bench"] = rows
    return all(not row["parity_failures"] for row in rows)


def part_selftest(codec, phones, args, workdir, report):
    case = generated_case(codec, "selftest", args.profile, 2, 1, 301)
    rows = []
    for phone in phones:
        request = f"st-{secrets.token_hex(4)}"
        local = Path(workdir) / f"{request}.f32"
        case["pcm"].astype("<f4").tofile(local)
        phone.push_input(local, f"{request}.f32")
        try:
            phone.command("stream_selftest", request, path=f"{request}.f32", profile=args.profile, expect_frames=2)
            done = phone.wait(f"stream_selftest done: request={request} ", 900)
        finally:
            phone.remove(f"{request}.f32")
        lines = [line.split("stream_selftest case: ", 1)[1] for line in phone.request_lines(request)
                 if "stream_selftest case: " in line]
        passed = "failed=0" in done
        rows.append({"serial": phone.serial, "model": phone.model, "done": done.split("stream_selftest ", 1)[1],
                     "cases": lines, "passed": passed})
        print(f"selftest {phone.model:16} {done.split('done: ', 1)[1]}", flush=True)
        for line in lines:
            print(f"    {line}")
    report["selftest"] = rows
    return all(row["passed"] for row in rows)


def part_txfile(codec, phones, args, workdir, report):
    profile = codec.profile(args.profile)
    _, capacity = codec.sizes(profile)
    seed, count = 401, 3
    payloads = [stream.payload(seed, i, capacity) for i in range(count)]
    rows = []
    for phone in phones:
        request = f"tx-{secrets.token_hex(4)}"
        phone.command("stream_tx", request, profile=args.profile, frames=count, payload_bytes=capacity, seed=seed,
                      sink="file", out_name=request, pace=8.0)
        try:
            done = phone.wait(f"stream_tx done: request={request} ", 600)
            rendered = np.frombuffer(phone.pull(f"{request}.f32"), dtype="<f4")
            events = [json.loads(line) for line in phone.pull(f"{request}.tx.jsonl").decode().splitlines() if line]
        finally:
            phone.remove(f"{request}.f32", f"{request}.tx.jsonl", f"{request}.tx.summary.json")
        failures = []
        completed = [e for e in events if e["kind"] == "COMPLETED"]
        if len(completed) != count:
            failures.append(f"{len(completed)} of {count} messages completed")
        worst = 0.0
        covered = np.zeros(len(rendered), dtype=bool)
        for event in completed:
            first, length = event["rendered_first"], event["rendered_count"]
            reference = codec.encode(profile, payloads[event["index"]])
            if length != len(reference) or first + length > len(rendered):
                failures.append(f"message {event['index']}: rendered {first}+{length}, frame {len(reference)}")
                continue
            got = rendered[first:first + length]
            covered[first:first + length] = True
            worst = max(worst, float(np.max(np.abs(got - reference))))
            decoded = codec.decode(profile, np.concatenate([np.zeros(512, np.float32), got,
                                                            np.zeros(512, np.float32)]))
            if decoded["payload"] != payloads[event["index"]]:
                failures.append(f"message {event['index']}: host decode of the phone's frame lost "
                                f"{decoded['blocks_total'] - decoded['blocks_ok']} blocks")
        outside = float(np.max(np.abs(rendered[~covered]))) if (~covered).any() else 0.0
        if outside != 0.0:
            failures.append(f"nonzero sample outside the frames: {outside}")
        if worst > 1e-5:
            failures.append(f"frame samples differ from host encode by up to {worst:.2e}")
        rows.append({"serial": phone.serial, "model": phone.model, "request": request, "completed": len(completed),
                     "max_abs_sample_diff": worst, "rendered_samples": len(rendered), "failures": failures,
                     "passed": not failures})
        print(f"txfile {phone.model:16} completed={len(completed)}/{count} max_abs_diff={worst:.2e} "
              f"{'PASS' if not failures else 'FAIL'}", flush=True)
        for failure in failures:
            print(f"    {failure}")
    report["txfile"] = rows
    return all(row["passed"] for row in rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--serial", action="append", default=[], required=True)
    parser.add_argument("--install", action="store_true", help="install the debug APK over the existing app first")
    parser.add_argument("--parts", default="parity,bench,selftest,txfile")
    parser.add_argument("--profile", type=int, default=8, help="profile for parity, selftest and txfile")
    parser.add_argument("--bench-profile", type=int, action="append", default=None)
    parser.add_argument("--bench-frames", type=int, default=10)
    parser.add_argument("--report", type=Path, default=None)
    args = parser.parse_args()
    if len(set(args.serial)) != len(args.serial):
        raise SystemExit("name each phone's --serial once")
    args.bench_profile = args.bench_profile or [args.profile]
    parts = [p.strip() for p in args.parts.split(",") if p.strip()]
    unknown = set(parts) - {"parity", "bench", "selftest", "txfile"}
    if unknown:
        raise SystemExit(f"unknown parts: {sorted(unknown)}")
    revision = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    report = {"revision": revision, "started": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "parts": parts,
              "evidence_class": "replay (file-fed, no audio)"}
    results = {}
    with tempfile.TemporaryDirectory(prefix="cyrinx-android-stream-") as workdir:
        codec = stream.Codec(workdir)
        lock = acquire_lock()
        try:
            phones = [Phone(serial) for serial in args.serial]
            report["phones"] = {p.serial: {"model": p.model, "fingerprint": p.fingerprint, "abi": p.abi} for p in phones}
            if args.install:
                for phone in phones:
                    phone.adb("install", "-r", APK)
                    print(f"installed {APK.name} on {phone.model}", flush=True)
                    # The first intent after an install was observed to be lost while the new
                    # process started; start the activity plainly and let it settle.
                    phone.adb("shell", "am", "start", "-n", stream.ACTIVITY)
                    time.sleep(5)
            for phone in phones:
                apk = phone.shell("pm", "path", stream.PACKAGE).strip()
                report["phones"][phone.serial]["package_path"] = apk
            table = {"parity": part_parity, "bench": part_bench, "selftest": part_selftest, "txfile": part_txfile}
            for part in parts:
                results[part] = table[part](codec, phones, args, workdir, report)
        finally:
            lock.__exit__(None, None, None)
    report["results"] = results
    path = args.report or ROOT / "artifacts/android-stream" / f"check-{time.strftime('%Y%m%d-%H%M%S')}.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=1, default=lambda value: value.hex() if isinstance(value, bytes) else str(value)) + "\n")
    print(f"\nreport: {path}")
    print("result: " + ", ".join(f"{part}={'PASS' if ok else 'FAIL'}" for part, ok in results.items()))
    sys.exit(0 if all(results.values()) else 1)


if __name__ == "__main__":
    main()
