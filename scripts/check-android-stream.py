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
  gatebench the C3-09 gate measurement: --gate-runs runs per profile and channel count, each
            with per-thread CPU time, elapsed time, resident and native-heap memory sampled
            during the run, thermal status before and after, other foreground load, and a
            delivery check (every transmitted payload once, in order); the first run of each
            configuration also gets the full parity comparison
  soak      --soak-frames back-to-back frames of --soak-profile in one continuous file, with
            zero duplicate, missing or reordered deliveries and memory sampled throughout
  render    the C3-10 gate measurement: --render-messages generated messages through the
            transmit writer loop into a null sink that times every writer pass (no audio)

This is replay evidence, not over-the-air evidence. The run takes the bench audio lock so it
never overlaps an acoustic campaign on the same phones.

Usage:
  check-android-stream.py --serial SERIAL [--serial SERIAL] [--install] [--parts parity,bench,selftest,txfile]
                          [--profile 8] [--bench-profile 8 --bench-profile 3] [--report PATH]
                          [--gate-runs 10] [--soak-profile 12 --soak-frames 1000]
                          [--render-profile 12 --render-messages 1000]
"""
import argparse
import json
import os
import re
import threading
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

    def wait(self, command, request, timeout):
        """The line that reports `command` done. A line that reports it failed or refused raises at
        once, with the phone's reason."""
        start = time.time()
        while time.time() - start < timeout:
            for line in self.adb("logcat", "-d", "-s", stream.TAG).splitlines():
                if f"{command} done: request={request} " in line:
                    return line
                if any(f"{command} {end}: request={request} " in line for end in ("failed", "refused")):
                    raise RuntimeError(f"{self.serial}: {line[line.index(command):]}")
            time.sleep(1.0)
        raise TimeoutError(f"{self.serial}: no '{command} done' for {request} within {timeout}s")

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
        done = phone.wait("stream_file", request, timeout)
        events = [json.loads(line) for line in phone.pull(f"{request}.events.jsonl").decode().splitlines() if line]
        payloads = phone.pull(f"{request}.payloads.bin")
        summary = json.loads(phone.pull(f"{request}.summary.json"))
    finally:
        phone.remove(f"{request}.f32", f"{request}.events.jsonl", f"{request}.payloads.bin", f"{request}.summary.json")
    for event in events:
        if event["kind"] == "frame":
            event["payload"] = payloads[event["payload_offset"]:event["payload_offset"] + event["payload_bytes"]]
    return request, done, events, summary


def end_failures(report):
    """Why a stream did not end cleanly, from the report taken after it was stopped."""
    if report["state"] != "STOPPED" or report.get("failure") is not None:
        return [f"stream ended {report['state']}: {report.get('failure')}"]
    return []


def stream_failures(summary):
    """Why a file stream did not end cleanly, whatever it delivered before that."""
    failures = end_failures(summary["report"])
    if summary["finished"] is not True:
        failures.append("stream did not finish the file in time")
    return failures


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
            failures += stream_failures(summary)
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
                failures = compare_case(codec, case, events)[0] + stream_failures(summary)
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
            done = phone.wait("stream_selftest", request, 900)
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
            done = phone.wait("stream_tx", request, 600)
            rendered = np.frombuffer(phone.pull(f"{request}.f32"), dtype="<f4")
            events = [json.loads(line) for line in phone.pull(f"{request}.tx.jsonl").decode().splitlines() if line]
            summary = json.loads(phone.pull(f"{request}.tx.summary.json"))
        finally:
            phone.remove(f"{request}.f32", f"{request}.tx.jsonl", f"{request}.tx.summary.json")
        failures = end_failures(summary["report"])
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


# ---------------- gate evidence: identity, load, thermal, memory and per-thread CPU ----------------

def phone_identity(phone):
    keys = ("ro.product.model", "ro.product.manufacturer", "ro.build.fingerprint", "ro.build.version.release",
            "ro.build.version.sdk", "ro.soc.manufacturer", "ro.soc.model", "ro.product.cpu.abi")
    identity = {key: phone.shell("getprop", key).strip() for key in keys}
    identity["serial"] = phone.serial
    identity["apk_last_update"] = next((line.strip() for line in phone.shell("dumpsys", "package", stream.PACKAGE)
                                        .splitlines() if "lastUpdateTime" in line), "")
    return identity


def thermal(phone):
    text = phone.shell("dumpsys", "thermalservice")
    status = re.search(r"Thermal Status: (\d+)", text)
    cached = text.split("Cached temperatures:", 1)[-1].split("HAL Ready", 1)[0]
    temps = {name: float(value) for value, name in re.findall(r"mValue=([-\d.]+), mType=-?\d+, mName=([^,]+),", cached)}
    return {"status": int(status.group(1)) if status else None, "temperatures_c": temps}


def foreground_load(phone):
    """Processes using CPU just before a timed run (other agents' apps may share the phone): the
    second of two half-second `top` samples, sorted by CPU, in percent of one core."""
    lines = phone.shell("top", "-b", "-n", "2", "-d", "0.5", "-m", "8", "-s", "2", "-o", "PID,%CPU,NAME").splitlines()
    headers = [i for i, line in enumerate(lines) if "PID" in line and "NAME" in line]
    rows = []
    for line in lines[headers[-1] + 1 if headers else 0:]:
        parts = line.split()
        if len(parts) >= 3 and parts[0].isdigit():
            try:
                cpu = float(parts[1])
            except ValueError:
                continue
            rows.append({"pid": int(parts[0]), "cpu_percent": cpu, "name": parts[2]})
    busy = [row for row in rows if row["cpu_percent"] >= 10.0 and row["name"] != "top"]
    return {"top": rows, "busy_over_10_percent": busy}


def app_pid(phone, timeout=20):
    """The HIL app's process id, starting the activity first if the app is not running."""
    deadline = time.time() + timeout
    started = False
    while True:
        pid = phone.adb("shell", "pidof", stream.PACKAGE, check=False).strip().split(" ")[0]
        if pid:
            return pid
        if time.time() > deadline:
            raise RuntimeError(f"{phone.serial}: {stream.PACKAGE} did not start")
        if not started:
            phone.adb("shell", "am", "start", "-n", stream.ACTIVITY)
            started = True
        time.sleep(1.0)


TICKS_PER_SECOND = 100  # Android kernels report /proc times in USER_HZ = 100


def sample_process(phone, pid):
    """One sample of the app process: VmRSS/VmHWM and every thread's name and CPU ticks."""
    script = (f"cat /proc/{pid}/status; echo P $(cat /proc/{pid}/stat); "
              f"for t in /proc/{pid}/task/*; do echo T $(cat $t/stat); done")
    text = phone.adb("shell", "run-as", stream.PACKAGE, "sh", "-c", f"'{script}'", check=False)
    sample = {"t": time.time(), "threads": {}}
    for line in text.splitlines():
        if line.startswith("VmRSS:") or line.startswith("VmHWM:"):
            sample[line.split(":")[0]] = int(line.split()[1]) * 1024
        elif line.startswith("P ") and "(" in line:
            # Process total, which keeps the time of threads that have already exited.
            fields = line[line.rindex(")") + 2:].split()
            sample["process_cpu_s"] = (int(fields[11]) + int(fields[12])) / TICKS_PER_SECOND
        elif line.startswith("T ") and "(" in line:
            stat = line[2:]
            name = stat[stat.index("(") + 1:stat.rindex(")")]
            fields = stat[stat.rindex(")") + 2:].split()
            # fields[0] is the state (stat field 3); utime and stime are stat fields 14 and 15.
            tid = stat.split()[0]
            sample["threads"][tid] = {"name": name, "cpu_s": (int(fields[11]) + int(fields[12])) / TICKS_PER_SECOND}
    return sample


def native_heap(phone):
    """Native heap from dumpsys meminfo: the Native Heap row, kB in the output, bytes here."""
    text = phone.shell("dumpsys", "meminfo", stream.PACKAGE)
    match = re.search(r"Native Heap\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)", text)
    if not match:
        return None
    values = [int(v) * 1024 for v in match.groups()]
    # Columns: Pss Total, Private Dirty, Private Clean, SwapPss Dirty, Rss Total, Heap Size, Heap Alloc, Heap Free
    return {"pss": values[0], "rss": values[4], "heap_size": values[5], "heap_alloc": values[6], "heap_free": values[7],
            "t": time.time()}


class Sampler:
    """Samples the app process from a host thread while a command runs on the phone. The sampling
    itself runs `sh`/`cat`/`dumpsys` on the phone, a small load that the timings include."""

    def __init__(self, phone, interval=1.0, meminfo_every=5):
        self.phone, self.interval, self.meminfo_every = phone, interval, meminfo_every
        self.samples, self.heap = [], []
        self.stop_flag = threading.Event()
        self.pid = app_pid(phone)

    def __enter__(self):
        self.samples.append(sample_process(self.phone, self.pid))
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()
        return self

    def run(self):
        count = 0
        while not self.stop_flag.wait(self.interval):
            self.samples.append(sample_process(self.phone, self.pid))
            if count % self.meminfo_every == 0:
                heap = native_heap(self.phone)
                if heap:
                    self.heap.append(heap)
            count += 1

    def __exit__(self, *exc):
        self.stop_flag.set()
        self.thread.join()
        self.samples.append(sample_process(self.phone, self.pid))
        heap = native_heap(self.phone)
        if heap:
            self.heap.append(heap)

    def summary(self):
        """CPU seconds each thread used between the first and last sample (threads that started
        after the first sample count from zero; a thread that exited between samples loses its
        last interval), and the whole process's CPU over the same span, which keeps exited
        threads' time. Both at the kernel's 10 ms tick resolution."""
        first = self.samples[0]["threads"]
        threads = {}
        for sample in self.samples:
            for tid, info in sample["threads"].items():
                start = first[tid]["cpu_s"] if tid in first else 0.0
                threads[f"{info['name']}:{tid}"] = round(info["cpu_s"] - start, 2)
        busy = {key: value for key, value in threads.items() if value >= 0.05}
        rss = [s["VmRSS"] for s in self.samples if "VmRSS" in s]
        totals = [sample["process_cpu_s"] for sample in self.samples if "process_cpu_s" in sample]
        return {"pid": self.pid, "samples": len(self.samples), "thread_cpu_s": dict(sorted(busy.items())),
                "process_cpu_s": round(totals[-1] - totals[0], 2) if totals else None,
                "vm_rss_bytes": rss, "vm_hwm_bytes": max((s.get("VmHWM", 0) for s in self.samples), default=0),
                "native_heap": self.heap}


def alloc_probe_lines(phone):
    """The phone's clock (epoch seconds) before a run. The probe lines are read by time, not by
    position: the 256 KiB log ring rotates when other apps log heavily, which shifts positions."""
    return phone.shell("date", "+%s").strip()


def alloc_probe_since(phone, since, context):
    """Per-thread counts the debug build's allocation counter (cyrinx-audio alloc_probe.c) logged
    after `since` for one destroy `context` (rx_destroy or tx_destroy): allocator calls made from
    libcyrinx_audio.so on each thread while the stream ran, cleared at each context destroy.

    Counts are available only when exactly one complete report of that context was read: its
    closing line, whose row count equals the thread lines read before it, and no call that found
    no free counter slot. Anything else (a rotated log, an older build without the row count, a
    second report) leaves them unavailable rather than read as zero."""
    new = [line for line in phone.adb("logcat", "-d", "-T", f"{since}.000", "-s", "CyrinxAllocProbe:I").splitlines()
           if "alloc_probe: " in line]
    rows, ends = [], []
    for line in new:
        fields = dict(re.findall(r"(\w+)=(\S+)", line.split("alloc_probe: ", 1)[1]))
        if fields.get("context") != context:
            continue
        if "thread" in fields:
            rows.append({"context": fields["context"], "tid": int(fields["tid"]), "thread": fields["thread"],
                         "allocations": int(fields["allocations"]), "frees": int(fields["frees"]),
                         "bytes": int(fields["bytes"])})
        elif "rows" in fields:
            ends.append((int(fields["rows"]), int(fields["unslotted"])))
    available = len(ends) == 1 and ends[0] == (len(rows), 0)
    return {"available": available, "threads": rows, "ends": ends}


def thread_allocations(probe, prefix):
    """None when the counts were not read, so a report never shows them as zero."""
    if not probe["available"]:
        return None
    return sum(r["allocations"] for r in probe["threads"] if r["thread"].startswith(prefix))


def shown(count):
    return "not read" if count is None else f"{count:.0f}"


def thread_allocator_calls(probe, prefix):
    """Allocations plus frees: the real-time paths may do neither. None when not read."""
    if not probe["available"]:
        return None
    return sum(r["allocations"] + r["frees"] for r in probe["threads"] if r["thread"].startswith(prefix))


def delivery_check(events, payloads):
    """Duplicate, missing, reordered and unknown deliveries, by the hash of the payload bytes pulled
    from the phone; a frame whose bytes do not match the hash the phone logged counts as unknown."""
    expected = {stream.sha256(p): i for i, p in enumerate(payloads)}
    order = []
    for event in (e for e in events if e["kind"] == "frame"):
        digest = stream.sha256(event["payload"])
        order.append(expected.get(digest, -1) if digest == event["payload_sha256"] else -1)
    known = [i for i in order if i >= 0]
    return {"delivered": len(order), "unknown": order.count(-1), "duplicates": len(known) - len(set(known)),
            "missing": len(payloads) - len(set(known)),
            "reordered": sum(1 for a, b in zip(known, known[1:]) if b <= a),
            "gaps": sum(e["kind"] == "gap" for e in events)}


def run_file_measured(phone, case, request_name, timeout=1800, chunk=480):
    """stream_file on an input already in the app's files, with the sampler running."""
    request = f"{request_name}-{secrets.token_hex(3)}"
    before = {"thermal": thermal(phone), "load": foreground_load(phone)}
    probe_before = alloc_probe_lines(phone)
    with Sampler(phone) as sampler:
        phone.command("stream_file", request, path=case["remote"], profile=case["profile"],
                      channels=case["channels"], chunk_frames=chunk, pace=0.0, out_name=request, timeout_s=timeout)
        done = phone.wait("stream_file", request, timeout)
    after = thermal(phone)
    probe = alloc_probe_since(phone, probe_before, "rx_destroy")
    try:
        events = [json.loads(line) for line in phone.pull(f"{request}.events.jsonl").decode().splitlines() if line]
        payloads = phone.pull(f"{request}.payloads.bin")
        summary = json.loads(phone.pull(f"{request}.summary.json"))
    finally:
        phone.remove(f"{request}.events.jsonl", f"{request}.payloads.bin", f"{request}.summary.json")
    for event in events:
        if event["kind"] == "frame":
            event["payload"] = payloads[event["payload_offset"]:event["payload_offset"] + event["payload_bytes"]]
    return request, done, events, summary, {"before": before, "thermal_after": after, "process": sampler.summary(),
                                            "alloc_probe": probe}


def push_case(phone, case, workdir):
    name = f"gate-{case['name']}-{secrets.token_hex(3)}.f32"
    local = Path(workdir) / name
    case["pcm"].astype("<f4").tofile(local)
    phone.push_input(local, name)
    local.unlink()
    case["remote"] = name


def part_gatebench(codec, phones, args, workdir, report):
    rows, ok = report.setdefault("gatebench", []), True
    for profile_id in args.bench_profile:
        for channels in (1, 2):
            case = generated_case(codec, f"p{profile_id}-{channels}ch", profile_id, args.bench_frames, channels,
                                  500 + profile_id)
            for phone in phones:
                push_case(phone, case, workdir)
                try:
                    for run in range(args.gate_runs):
                        request, done, events, summary, trace = run_file_measured(phone, case, f"gb-{case['name']}")
                        check = delivery_check(events, case["payloads"])
                        failures = compare_case(codec, case, events)[0] if run == 0 else []
                        unclean = stream_failures(summary)
                        probe = trace["alloc_probe"]
                        capture_allocations = thread_allocator_calls(probe, "cyrinx-rx-captu")
                        worker_allocations = thread_allocations(probe, "cyrinx-rx-worke")
                        per_frame = (None if worker_allocations is None
                                     else worker_allocations / max(1, check["delivered"]))
                        passed = (not failures and not unclean
                                  and check["duplicates"] == check["missing"] == check["reordered"]
                                  == check["unknown"] == check["gaps"] == 0 and probe["available"]
                                  and capture_allocations == 0 and summary["rtf_worker_cpu"] >= args.min_rtf)
                        ok &= passed
                        row = {"serial": phone.serial, "model": phone.model, "profile": profile_id,
                               "channels": channels, "run": run, "request": request, "audio_s": summary["audio_s"],
                               "worker_cpu_s": summary["worker_cpu_s"], "rtf_worker_cpu": summary["rtf_worker_cpu"],
                               "wall_s": summary["wall_s"], "rtf_wall": summary["rtf_wall"],
                               "process_cpu_ns": summary["report"].get("process_cpu_ns"),
                               "delivery": check, "parity_failures": failures, "stream_failures": unclean,
                               "passed": passed,
                               "capture_allocations": capture_allocations,
                               "worker_allocations_per_frame": per_frame,
                               **trace}
                        rows.append(row)
                        busy = [b["name"] for b in trace["before"]["load"]["busy_over_10_percent"]]
                        print(f"gate   {phone.model:16} p{profile_id} {channels}ch run {run} "
                              f"rtf_cpu={row['rtf_worker_cpu']:.1f}x rtf_wall={row['rtf_wall']:.1f}x "
                              f"hwm={trace['process']['vm_hwm_bytes'] / 2**20:.0f}MiB "
                              f"alloc capture={shown(capture_allocations)} worker/frame={shown(per_frame)} "
                              f"thermal={trace['before']['thermal']['status']}->{trace['thermal_after']['status']} "
                              f"busy={busy} {'ok' if passed else 'FAIL ' + str(check) + str((failures + unclean)[:3])}",
                              flush=True)
                finally:
                    phone.remove(case["remote"])
    return ok


def part_soak(codec, phones, args, workdir, report):
    profile = codec.profile(args.soak_profile)
    _, capacity = codec.sizes(profile)
    payloads = [stream.payload(900, i, capacity) for i in range(args.soak_frames)]
    wave, starts = stream.schedule(codec, profile, payloads, gap=4800)
    case = {"name": f"soak-p{args.soak_profile}", "profile": args.soak_profile, "channels": 1,
            "pcm": wave.astype(np.float32), "payloads": payloads, "starts": starts}
    print(f"soak input: {args.soak_frames} frames, {len(wave) / profile.sample_rate:.0f} s of audio, "
          f"{len(wave) * 4 / 2**20:.0f} MiB", flush=True)
    rows, ok = report.setdefault("soak", []), True
    for phone in phones:
        push_case(phone, case, workdir)
        try:
            request, done, events, summary, trace = run_file_measured(phone, case, "soak", timeout=3600)
        finally:
            phone.remove(case["remote"])
        check = delivery_check(events, payloads)
        frames = [e for e in events if e["kind"] == "frame"]
        incomplete = sum(1 for e in frames if e["blocks_ok"] != e["blocks_total"])
        misplaced = sum(1 for e, s in zip(frames, starts) if e["frame_start"] != s)
        rss = trace["process"]["vm_rss_bytes"]
        third = max(1, len(rss) // 3)
        middle = rss[third:2 * third] or rss
        growth = sum(rss[-third:]) / third - sum(middle) / len(middle)
        probe = trace["alloc_probe"]
        unclean = stream_failures(summary)
        passed = (not unclean and check["duplicates"] == check["missing"] == check["reordered"] == check["unknown"]
                  == check["gaps"] == 0 and incomplete == 0 and misplaced == 0 and probe["available"]
                  and thread_allocator_calls(probe, "cyrinx-rx-captu") == 0)
        ok &= passed
        rows.append({"serial": phone.serial, "model": phone.model, "profile": args.soak_profile,
                     "frames_sent": len(payloads), "request": request, "audio_s": summary["audio_s"],
                     "worker_cpu_s": summary["worker_cpu_s"], "rtf_worker_cpu": summary["rtf_worker_cpu"],
                     "wall_s": summary["wall_s"], "delivery": check, "incomplete_frames": incomplete,
                     "frame_start_mismatches": misplaced, "stream_failures": unclean,
                     "rss_last_third_minus_middle_third_bytes": growth,
                     "snapshot": summary["report"].get("snapshot"), "passed": passed, **trace})
        print(f"soak   {phone.model:16} delivered={check['delivered']} dup={check['duplicates']} "
              f"missing={check['missing']} reordered={check['reordered']} gaps={check['gaps']} "
              f"incomplete={incomplete} rtf_cpu={summary['rtf_worker_cpu']:.1f}x "
              f"rss {min(rss) / 2**20:.0f}..{max(rss) / 2**20:.0f} MiB "
              f"growth(last-middle third)={growth / 2**20:.1f} MiB "
              f"{'PASS' if passed else 'FAIL ' + '; '.join(unclean)}", flush=True)
    return ok


def sustained_render(summary, frame_samples, sample_rate):
    """Seconds of message frames completed per second elapsed, preparing them included. Gaps and
    the silence played while no frame is ready do not count, so falling behind shows here."""
    return summary["completed"] * frame_samples / sample_rate / summary["wall_s"]


def part_render(codec, phones, args, workdir, report):
    profile = codec.profile(args.render_profile)
    frame_samples, capacity = codec.sizes(profile)
    rows, ok = report.setdefault("render", []), True
    for phone in phones:
        request = f"rn-{secrets.token_hex(4)}"
        before = {"thermal": thermal(phone), "load": foreground_load(phone)}
        probe_before = alloc_probe_lines(phone)
        with Sampler(phone, interval=2.0) as sampler:
            phone.command("stream_tx", request, profile=args.render_profile, frames=args.render_messages,
                          payload_bytes=capacity, seed=700, sink="null", out_name=request,
                          pace=float(args.render_pace), timeout_s=3600)
            done = phone.wait("stream_tx", request, 3600)
        after = thermal(phone)
        probe = alloc_probe_since(phone, probe_before, "tx_destroy")
        try:
            summary = json.loads(phone.pull(f"{request}.tx.summary.json"))
        finally:
            phone.remove(f"{request}.tx.jsonl", f"{request}.tx.summary.json")
        timing = summary["render_timing"]
        snapshot = summary["report"].get("snapshot") or {}
        writer_allocations = thread_allocator_calls(probe, "cyrinx-tx-write")
        # The deadline applies to every buffer, silent ones included; signal-only figures are
        # diagnostics. Every pass must have been recorded, the first included.
        sustained = sustained_render(summary, frame_samples, profile.sample_rate)
        unread = timing.get("samples_written", 0) // timing["write_frames"] - timing["all"]["calls"]
        passed = (summary["completed"] == args.render_messages and summary["cancelled"] == 0
                  and not end_failures(summary["report"])
                  and sustained >= args.min_render_rate
                  and timing["intervals_dropped"] == 0 and unread == 0 and timing["signal"]["calls"] > 0
                  and timing["all"]["max_over_deadline"] < 1.0 and probe["available"] and writer_allocations == 0)
        ok &= passed
        rows.append({"serial": phone.serial, "model": phone.model, "profile": args.render_profile,
                     "messages": args.render_messages, "request": request, "done": done, "summary": summary,
                     "before": before, "thermal_after": after, "process": sampler.summary(), "alloc_probe": probe,
                     "writer_allocations": writer_allocations, "sustained_rate": sustained,
                     "passes_not_timed": unread, "passed": passed})
        sig = timing["signal"]
        print(f"render {phone.model:16} completed={summary['completed']} write_frames={timing['write_frames']} "
              f"deadline={timing['deadline_ns'] / 1e6:.2f}ms signal calls={sig['calls']} "
              f"median={sig['median_ns'] / 1e3:.1f}us p95={sig['p95_ns'] / 1e3:.1f}us max={sig['max_ns'] / 1e3:.1f}us "
              f"all-calls max={timing['all']['max_ns'] / 1e3:.1f}us "
              f"underrun_samples={snapshot.get('underrunSamples')} writer_allocations={shown(writer_allocations)} "
              f"sustained={sustained:.1f}x "
              f"{'PASS' if passed else 'FAIL'}", flush=True)
    return ok


# What each part's numbers are evidence of; one report can hold several kinds.
EVIDENCE_CLASS = {
    "parity": "replay (file-fed, no audio)",
    "bench": "replay (file-fed, no audio)",
    "selftest": "replay (file-fed, no audio)",
    "txfile": "digital render to a file (no audio)",
    "gatebench": "replay (file-fed, no audio)",
    "soak": "replay (file-fed, no audio)",
    "render": "digital render to a null sink (no audio hardware, not a live callback)",
}


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--serial", action="append", default=[], required=True)
    parser.add_argument("--install", action="store_true", help="install the debug APK over the existing app first")
    parser.add_argument("--parts", default="parity,bench,selftest,txfile")
    parser.add_argument("--profile", type=int, default=8, help="profile for parity, selftest and txfile")
    parser.add_argument("--bench-profile", type=int, action="append", default=None)
    parser.add_argument("--bench-frames", type=int, default=10)
    parser.add_argument("--report", type=Path, default=None)
    parser.add_argument("--gate-runs", type=int, default=10)
    parser.add_argument("--soak-profile", type=int, default=12)
    parser.add_argument("--soak-frames", type=int, default=1000)
    parser.add_argument("--render-profile", type=int, default=12)
    parser.add_argument("--render-messages", type=int, default=1000)
    parser.add_argument("--render-pace", type=float, default=20.0)
    parser.add_argument("--min-rtf", type=float, default=4.0,
                        help="gatebench: worker real-time factor every run must reach (the plan's 4x)")
    parser.add_argument("--min-render-rate", type=float, default=1.0,
                        help="render: seconds of frames completed per second elapsed (below 1 cannot keep up)")
    args = parser.parse_args()
    for name in ("gate_runs", "bench_frames", "soak_frames"):
        if getattr(args, name) < 1:
            raise SystemExit(f"--{name.replace('_', '-')} must be at least 1")
    if not 1 <= args.render_messages <= 1000:
        raise SystemExit("--render-messages must be 1..1000 (the app's stream_tx limit)")
    if args.render_pace <= 0:
        raise SystemExit("--render-pace must be positive")
    if len(set(args.serial)) != len(args.serial):
        raise SystemExit("name each phone's --serial once")
    args.bench_profile = args.bench_profile or [args.profile]
    parts = [p.strip() for p in args.parts.split(",") if p.strip()]
    unknown = set(parts) - EVIDENCE_CLASS.keys()
    if unknown:
        raise SystemExit(f"unknown parts: {sorted(unknown)}")
    revision = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    report = {"revision": revision, "started": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "parts": parts,
              "evidence_class": {part: EVIDENCE_CLASS[part] for part in parts}}
    results = {}
    with tempfile.TemporaryDirectory(prefix="cyrinx-android-stream-") as workdir:
        codec = stream.Codec(workdir)
        lock = acquire_lock()
        try:
            phones = [Phone(serial) for serial in args.serial]
            report["phones"] = {p.serial: {"model": p.model, "fingerprint": p.fingerprint, "abi": p.abi}
                                for p in phones}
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
                # After any install, so it names the APK that runs.
                report["phones"][phone.serial]["identity"] = phone_identity(phone)
                report["phones"][phone.serial]["package_path"] = apk
            table = {"parity": part_parity, "bench": part_bench, "selftest": part_selftest, "txfile": part_txfile,
                     "gatebench": part_gatebench, "soak": part_soak, "render": part_render}
            for part in parts:
                try:
                    results[part] = table[part](codec, phones, args, workdir, report)
                except (RuntimeError, TimeoutError) as error:
                    # Keep what the other parts measured; this one fails with the phone's reason.
                    print(f"{part} stopped: {error}", flush=True)
                    report.setdefault("errors", {})[part] = str(error)
                    results[part] = False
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
