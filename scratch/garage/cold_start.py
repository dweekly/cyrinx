#!/usr/bin/env python3
"""One scored cold-start attempt of the live link between two bench devices.

The question each attempt answers: two devices that have been idle start the merged live link
(`cyrinx-air-link` on the Mac, the HIL app's `link` command on Android), and nobody chooses
anything by hand after that. Do they find each other and each deliver one short text to the other
with a confirmed receipt, by a deadline?

What one attempt does, holding the bench audio lock throughout:
  1. Starts continuous raw recording at every microphone it can reach without touching the link:
     the Mac's built-in microphone (a second Core Audio client, in this process) and, on each phone,
     the HIL app's `rec_pcm` command (a second AudioRecord in the same app; the link runs on its own
     executor). These start before the idle period, so each attempt keeps its own room tone.
  2. Waits `--idle` seconds with nothing played (the "cold" part).
  3. Starts both ends of the link with their default profiles (the Mac transmits 12 and receives
     14; a phone 14 and 12). In a phone pair both phones transmit and receive 14: the one setting
     chosen by hand, because a phone's default receive profile is the Mac's transmit profile.
  4. Lets both run for `--seconds`, then pulls every log, event file, received message, summary
     and recording, and scores the attempt against `--deadline` measured from the moment both ends
     were running.

Every event of both ends is placed on the host's clock: the Mac's from the moment its line reached
this process, each phone's from logcat's epoch time corrected by a measured device-host offset.

Scoring, per direction X -> Y: PASS when Y wrote out a message whose bytes equal what X was told to
send, and X reported `receipt-confirmed`, at or before the deadline. The attempt passes when both
directions pass. A direction that is not a PASS gets the earliest stage at which it is known to have
failed (see `classify`).

Usage:
  cold_start.py --pair mac-pixel|mac-moto|pixel-moto --label CELL-N [--deadline 90] [--idle 60]
                [--seconds 150] [--linger 45] [--mac-volume PCT] [--phone-volume N ...]
                [--break-rx-profile]   # deliberately broken: the second end listens for the wrong profile
"""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import threading
import time

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import harness  # noqa: E402
import retain  # noqa: E402

PHONES = {"pixel": "38291JEHN00306", "moto": "ZT4226T9HB"}
PAIRS = {"mac-pixel": ("mac", "pixel"), "mac-moto": ("mac", "moto"), "pixel-moto": ("pixel", "moto")}
SR = 48000


@contextlib.contextmanager
def serial(name):
    """Point the harness's adb wrapper at one phone for the duration."""
    before = os.environ.get(harness.ANDROID_SERIAL_ENV)
    os.environ[harness.ANDROID_SERIAL_ENV] = PHONES[name]
    try:
        yield
    finally:
        if before is None:
            os.environ.pop(harness.ANDROID_SERIAL_ENV, None)
        else:
            os.environ[harness.ANDROID_SERIAL_ENV] = before


def am(request, cmd, **extras):
    remote = ["am", "start", "-n", harness.ACT, "--es", "cmd", cmd, "--es", "request_id", request]
    for key, value in extras.items():
        if isinstance(value, bool):
            flag = "--ez"
        elif isinstance(value, int):
            flag = "--ei"
        elif isinstance(value, float):
            flag = "--ef"
        else:
            flag = "--es"
        remote += [flag, key, str(value).lower() if isinstance(value, bool) else str(value)]
    result = harness.adb(["shell", shlex.join(remote)])
    if result.returncode != 0:
        raise RuntimeError(f"am start {cmd} failed: {result.stderr}")


LOAD_LIMIT = 24.0


def wait_for_load(limit=LOAD_LIMIT, max_wait=1200, step=30):
    """Wait until the Mac's one-minute load average is at most `limit`, checking every `step` s for
    up to `max_wait` s (coordinator's rule, 2026-12-03 00:12). Returns the log of the wait; the
    caller runs anyway when it never drops and marks the attempt under load."""
    started = time.time()
    checks = [(0.0, os.getloadavg()[0])]
    while checks[-1][1] > limit and time.time() - started < max_wait:
        time.sleep(step)
        checks.append((round(time.time() - started, 1), os.getloadavg()[0]))
    return {"limit": limit, "waited_s": round(time.time() - started, 1), "checks": checks,
            "under_load": checks[-1][1] > limit}


def set_phone_volume(steps):
    """Set the media stream's volume index and return it as read back; fail if it differs."""
    # `cmd media_session volume --set` is accepted and ignored on the Pixel 7a (Android 17); the
    # audio service's own command takes effect on both phones.
    harness.adb(["shell", "cmd", "audio", "set-volume", "3", str(int(steps))])
    out = harness.adb(["shell", "cmd", "audio", "get-stream-volume", "3"]).stdout
    m = re.search(r"-> (\d+)", out)
    if not m or int(m.group(1)) != int(steps):
        raise RuntimeError(f"phone volume not realized: wanted {steps}, read {out!r}")
    return int(m.group(1))


def device_offset():
    """Host time minus device time, from one bracketed `date` call (seconds), and its uncertainty."""
    best = None
    for _ in range(3):
        t0 = time.time()
        out = harness.adb(["shell", "date", "+%s.%N"]).stdout.strip()
        t1 = time.time()
        try:
            device = float(out)
        except ValueError:
            continue
        half = (t1 - t0) / 2
        cand = ((t0 + t1) / 2 - device, half)
        if best is None or cand[1] < best[1]:
            best = cand
    if best is None:
        raise RuntimeError("cannot read the phone's clock")
    return {"host_minus_device_s": best[0], "half_window_s": best[1]}


def logcat_epoch(request):
    """HIL log lines for one request with logcat's epoch time: [(device_epoch, text)]."""
    out = harness.adb(["logcat", "-d", "-v", "epoch", "-s", harness.TAG]).stdout
    marker = f"request={request} "
    lines = []
    for line in out.splitlines():
        if marker not in line:
            continue
        m = re.match(r"\s*(\d+\.\d+)\s", line)
        if m:
            lines.append((float(m.group(1)), line))
    return lines


def wait_for_line(request, prefix, timeout, file_fallback=None):
    """Wait for a HIL log line; with `file_fallback`, also stop when that app file exists (logcat's
    ring buffer can drop a line on a busy phone; the file is the command's own record)."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        for t, line in logcat_epoch(request):
            if prefix in line:
                return t, line
        if file_fallback and phone_files(file_fallback):
            return None, f"(no log line; {file_fallback} exists)"
        time.sleep(0.5)
    return None, None


def pull(name, dest):
    result = harness.adb(["exec-out", "run-as", harness.PKG, "cat", f"files/{name}"], text=False)
    if result.returncode != 0:
        raise RuntimeError(f"pull {name} failed")
    Path(dest).write_bytes(result.stdout)
    return result.stdout


def phone_files(prefix):
    result = harness.adb(["shell", "run-as", harness.PKG, "ls", "files"])
    if result.returncode != 0:
        raise RuntimeError("cannot list the app's files")
    return [ln.strip() for ln in result.stdout.splitlines() if ln.strip().startswith(prefix)]


class MacRecorder:
    """Continuous capture of the Mac's built-in microphone, a second Core Audio client beside the link."""

    def __init__(self):
        import sounddevice as sd
        self.sd = sd
        names = [d["name"] for d in sd.query_devices()]
        if names.count(harness.MAC_MIC) != 1:
            raise RuntimeError(f"{harness.MAC_MIC} not unique among inputs")
        self.device = names.index(harness.MAC_MIC)
        self.blocks = []
        self.status_flags = 0
        self.first_host = None

    def _callback(self, indata, frames, t, status):
        if self.first_host is None:
            self.first_host = time.time() - frames / SR
        if status:
            self.status_flags += 1
        self.blocks.append(indata[:, 0].copy())

    def __enter__(self):
        self.stream = self.sd.InputStream(device=self.device, channels=1, samplerate=SR, dtype="float32",
                                          callback=self._callback, blocksize=1024)
        self.stream.start()
        return self

    def __exit__(self, *exc):
        self.stream.stop()
        self.stream.close()

    def samples(self):
        return np.concatenate(self.blocks) if self.blocks else np.zeros(0, np.float32)


def build_mac_tool():
    subprocess.run(["swift", "build", "-c", "release", "--product", "cyrinx-air-link"], cwd=ROOT, check=True,
                   capture_output=True)
    path = subprocess.run(["swift", "build", "-c", "release", "--show-bin-path"], cwd=ROOT, check=True,
                          capture_output=True, text=True).stdout.strip()
    return Path(path) / "cyrinx-air-link"


def sha(b):
    return hashlib.sha256(b).hexdigest()


def parse_fields(text):
    """`key=value` pairs from a `link event:` or Mac event line (values without spaces)."""
    return dict(re.findall(r"(\w+)=(\S+)", text))


def classify(sender, receiver, passed_by_deadline, delivered, receipt):
    """Earliest stage at which direction sender -> receiver is known to have failed.

    Inputs are each end's facts (see `end_facts`). Order of tests:
      audio path   - the sender handed nothing to its transmitter or rendered nothing, the receiver
                     captured nothing, or the receiver's own raw recording is digital silence;
      acquisition/demodulation - the receiver decoded no frame from the peer at all (the live link
                     cannot tell a frame it never found from one it found but could not decode;
                     the retained recording can, offline);
      demodulation - peer frames were decoded with damaged blocks and the message never completed;
      protocol     - peer frames decoded, yet no connection, no complete message or no receipt;
      late         - everything completed, after the deadline.
    """
    if passed_by_deadline:
        return "pass"
    if delivered and receipt:
        return "late"
    if not sender.get("transmissions") or not sender.get("rendered"):
        return "audio path (sender played nothing)"
    if not receiver.get("captured"):
        return "audio path (receiver captured nothing)"
    if receiver.get("recording_rms") is not None and receiver["recording_rms"] < 1e-6:
        return "audio path (receiver recording silent)"
    peer_frames = receiver.get("peer_frames", 0)
    if peer_frames <= 0 and not receiver.get("peer_found"):
        return "acquisition/demodulation (no peer frame decoded)"
    if receiver.get("damaged", 0) > 0 and not delivered:
        return "demodulation (damaged blocks, message incomplete)"
    if not receiver.get("connected"):
        return "protocol (peer heard, no connection)"
    if not delivered:
        return "protocol (connected, message not delivered)"
    return "protocol (delivered, no receipt at sender)"


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--pair", choices=sorted(PAIRS), required=True)
    p.add_argument("--label", required=True, help="cell and attempt, e.g. A-mac-pixel-full-1")
    p.add_argument("--deadline", type=float, default=90.0)
    p.add_argument("--idle", type=float, default=60.0)
    p.add_argument("--seconds", type=int, default=150, help="how long each end runs at most")
    p.add_argument("--linger", type=int, default=45, help="seconds each end stays after it is done")
    p.add_argument("--mac-volume", type=int, default=None, help="Mac output percent for this attempt, restored")
    p.add_argument("--phone-volume", action="append", default=[], metavar="NAME=STEPS",
                   help="phone media volume steps for this attempt, restored (e.g. pixel=15)")
    p.add_argument("--break-rx-profile", action="store_true",
                   help="deliberately broken run: the second end listens for profile 13, which nobody sends")
    p.add_argument("--phone-tx-profile", type=int, default=None,
                   help="hand-chosen: the phone end transmits this profile and the Mac listens for it")
    p.add_argument("--bearer", choices=["frame", "mfsk"], default="mfsk")
    p.add_argument("--geometry", type=int, default=0, help="MFSK control geometry (1 to 4; 4 is the compact frame); 0 = the library default")
    p.add_argument("--mac-tool", default=None, help="run this cyrinx-air-link instead of building this checkout's")
    p.add_argument("--outdir", default=None)
    args = p.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9._-]+", args.label):
        p.error("label: letters, digits, dot, underscore, hyphen")
    a_name, b_name = PAIRS[args.pair]
    ends = [a_name, b_name]
    stamp = time.strftime("%Y%m%d-%H%M%S")
    base = Path(retain.session_dir(args.outdir))
    folder = base / f"coldstart-20261202" / f"{args.label}-{stamp}"
    folder.mkdir(parents=True, exist_ok=False)
    phone_vol = dict(kv.split("=", 1) for kv in args.phone_volume)

    # Profiles: the defaults of each tool, except the first phone of a phone pair.
    prof = {}
    for name in ends:
        prof[name] = (12, 14) if name == "mac" else (14, 12)
    if a_name != "mac":
        # Phone pair: both phones send their default profile 14 (phone band, 300 to 17000 Hz) and
        # listen for it. Profile 12 reaches 23 kHz, beyond what the phone speakers carry coherently;
        # the shakedown on 2026-12-02 with the Pixel sending 12 left every frame at the Moto damaged.
        for n in ends:
            prof[n] = (14, 14)
    if args.break_rx_profile:
        prof[b_name] = (prof[b_name][0], 13)
    if args.phone_tx_profile is not None:
        if a_name != "mac":
            raise SystemExit("--phone-tx-profile is for a Mac-phone pair")
        prof[b_name] = (args.phone_tx_profile, prof[b_name][1])
        prof["mac"] = (prof["mac"][0], args.phone_tx_profile)
    texts = {name: f"cold {args.label} from {name} {stamp}" for name in ends}
    tool = (Path(args.mac_tool) if args.mac_tool else build_mac_tool()) if "mac" in ends else None
    facts = {
        "label": args.label, "pair": args.pair, "deadline_s": args.deadline, "idle_s": args.idle,
        "seconds": args.seconds, "linger_s": args.linger, "broken_rx_profile": args.break_rx_profile,
        "revision": subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True,
                                   text=True).stdout.strip(),
        "tree_dirty": bool(subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain", "--", "Sources",
                                           "Examples", "Apps"], capture_output=True, text=True).stdout.strip()),
        "profiles": {n: {"tx": prof[n][0], "rx": prof[n][1]} for n in ends},
        "texts": texts, "mac_output_before": harness.mac_get_output_state(),
        "host_start": time.time(), "load_start": os.getloadavg(),
        "bearer": args.bearer, "geometry": args.geometry, "phone_tx_profile": args.phone_tx_profile,
    }
    if tool:
        facts["mac_tool"] = {"path": str(tool), "sha256": sha(tool.read_bytes())}
    phones = [n for n in ends if n != "mac"]
    requests = {n: f"cs-{n}-{time.time_ns()}" for n in phones}
    recs = {n: f"csrec-{n}-{time.time_ns()}.pcm" for n in phones}
    rec_seconds = args.idle + args.seconds + 20
    facts["load_gate"] = wait_for_load()
    facts["load_start"] = os.getloadavg()
    print(f"load gate: waited {facts['load_gate']['waited_s']} s, last {facts['load_gate']['checks'][-1][1]:.0f}"
          f"{' UNDER LOAD' if facts['load_gate']['under_load'] else ''}", flush=True)

    with harness.exclusive_android_audio_lock(f"cold-start {args.label}"):
        prior_phone_vol = {}
        try:
            for n in phones:
                with serial(n):
                    facts[f"{n}_provenance"] = harness.collect_android_target_provenance()
                    out = harness.adb(["shell", "cmd", "media_session", "volume", "--stream", "3", "--get"]).stdout
                    m = re.search(r"volume is (\d+)", out)
                    prior_phone_vol[n] = int(m.group(1)) if m else None
                    if n in phone_vol:
                        facts[f"{n}_volume_set"] = set_phone_volume(phone_vol[n])
                    harness.android_prepare()
                    facts[f"{n}_clock"] = device_offset()
            facts["phone_volume_before"] = prior_phone_vol
            volume = (harness.temporary_mac_output_state(args.mac_volume) if args.mac_volume is not None
                      else contextlib.nullcontext())
            with volume, MacRecorder() as rec:
                facts["mac_output_during"] = harness.mac_get_output_state()
                # Phone recordings start first, covering the idle period.
                for n in phones:
                    with serial(n):
                        am(recs[n], "rec_pcm", duration_sec=float(rec_seconds), sample_rate_hz=SR, channels=2,
                           source="unprocessed", out_name=recs[n])
                        t, line = wait_for_line(recs[n], "rec_pcm begin:", 15)
                        facts[f"{n}_rec_begin"] = line
                facts["idle_begin_host"] = time.time()
                time.sleep(args.idle)
                facts["idle_end_host"] = time.time()
                # Start both ends.
                begins = {}
                for n in phones:
                    with serial(n):
                        harness.android_prepare()
                        am(requests[n], "link", out_name=requests[n], seconds=args.seconds,
                           linger_ms=args.linger * 1000, channels=2, source="unprocessed",
                           tx_profile=prof[n][0], rx_profile=prof[n][1], send_text=texts[n],
                           bearer=args.bearer, geometry=args.geometry)
                for n in phones:
                    with serial(n):
                        t, line = wait_for_line(requests[n], "link begin:", 30)
                        facts[f"{n}_begin_line"] = line
                        begins[n] = None if t is None else t + facts[f"{n}_clock"]["host_minus_device_s"]
                mac_lines = []
                mac_proc = None
                if tool:
                    mac_dir = folder / "mac"
                    mac_proc = subprocess.Popen(
                        [str(tool), "--send-text", texts["mac"], "--seconds", str(args.seconds),
                         "--bearer", args.bearer,
                         *(["--geometry", {1: "s120", 2: "s240", 3: "s360"}[args.geometry]] if args.geometry else []),
                         "--linger", str(args.linger), "--tx-profile", str(prof["mac"][0]),
                         "--rx-profile", str(prof["mac"][1]), "--out", str(mac_dir)],
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)

                    def reader():
                        for line in mac_proc.stdout:
                            mac_lines.append((time.time(), line.rstrip("\n")))
                    th = threading.Thread(target=reader, daemon=True)
                    th.start()
                    t_wait = time.time()
                    while time.time() - t_wait < 20 and not any(" link: " in f" {l}" or l.startswith("link:")
                                                                for _, l in mac_lines):
                        time.sleep(0.05)
                    started = [t for t, l in mac_lines if l.startswith("link:")]
                    begins["mac"] = started[0] if started else None
                facts["begins_host"] = begins
                if any(v is None for v in begins.values()):
                    facts["start_failure"] = "an end did not report its start"
                t0 = max(v for v in begins.values() if v is not None) if any(begins.values()) else time.time()
                facts["t0_host"] = t0
                if mac_proc:
                    try:
                        mac_proc.wait(timeout=args.seconds + 60)
                    except subprocess.TimeoutExpired:
                        facts["mac_timeout"] = True
                    th.join(5)
                    facts["mac_exit"] = mac_proc.returncode
                for n in phones:
                    with serial(n):
                        t, line = wait_for_line(requests[n], "link done:", args.seconds + 60,
                                                file_fallback=requests[n] + ".summary.json")
                        facts[f"{n}_done_line"] = line
                for n in phones:
                    with serial(n):
                        t, line = wait_for_line(recs[n], "rec_pcm done:", rec_seconds + 40)
                        facts[f"{n}_rec_done"] = line
                facts["host_end"] = time.time()
                facts["load_end"] = os.getloadavg()
            mac_rec = rec.samples()
            facts["mac_recording"] = {"first_sample_host": rec.first_host, "samples": int(len(mac_rec)),
                                      "status_flags": rec.status_flags}
            np.save(folder / "mac-mic.npy", mac_rec)
            # Pull phone files.
            for n in phones:
                with serial(n):
                    for name in phone_files(requests[n] + "."):
                        pull(name, folder / f"{n}.{name[len(requests[n]) + 1:]}")
                    pull(recs[n], folder / f"{n}-mic.pcm")
                    lines = logcat_epoch(requests[n]) + logcat_epoch(recs[n])
                    (folder / f"{n}.log.txt").write_text("\n".join(l for _, l in lines) + "\n")
                    facts[f"{n}_clock_after"] = device_offset()
        finally:
            for n, v in prior_phone_vol.items():
                if n in phone_vol and v is not None:
                    with serial(n):
                        facts[f"{n}_volume_restored"] = set_phone_volume(v)
    facts["mac_output_after"] = harness.mac_get_output_state()
    if "mac" in ends:
        (folder / "mac.stdout.txt").write_text("\n".join(f"{t:.3f} {l}" for t, l in mac_lines) + "\n")

    # ---------------- timeline and scoring ----------------
    timeline = []  # (host_time, end, fields)
    if "mac" in ends:
        for t, line in mac_lines:
            if line.startswith("[mac] "):
                timeline.append((t, "mac", parse_fields(line)))
    for n in phones:
        # The phone's own event file, placed by its sample clock from the host time of its start line
        # (logcat's ring buffer may have dropped event lines; the file is complete).
        start = facts["begins_host"].get(n)
        path = folder / f"{n}.events.jsonl"
        if start is not None and path.exists():
            for line in path.read_text(encoding="utf-8").split("\n"):
                if line:
                    e = json.loads(line)
                    timeline.append((start + e["t_ms"] / 1000.0, n, {k: str(v) for k, v in e.items()}))
    timeline.sort(key=lambda r: r[0])
    t0 = facts["t0_host"]
    (folder / "timeline.txt").write_text("\n".join(
        f"{t - t0:+9.3f} {end:6} " + " ".join(f"{k}={v}" for k, v in f.items() if k not in ("text",))
        for t, end, f in timeline) + "\n")

    def load(path):
        return json.loads(Path(path).read_text()) if Path(path).exists() else {}

    summaries = {}
    received = {}
    rms = {}
    if "mac" in ends:
        summaries["mac"] = load(folder / "mac" / "summary.json")
        received["mac"] = [p.read_bytes() for p in sorted((folder / "mac").glob("received-*.bin"))]
        rms["mac"] = float(np.sqrt(np.mean(mac_rec.astype(np.float64) ** 2))) if len(mac_rec) else 0.0
    for n in phones:
        summaries[n] = load(folder / f"{n}.summary.json")
        received[n] = [p.read_bytes() for p in sorted(folder.glob(f"{n}.received-*.bin"))]
        raw = np.fromfile(folder / f"{n}-mic.pcm", dtype="<i2") if (folder / f"{n}-mic.pcm").exists() else None
        rms[n] = None if raw is None or not len(raw) else float(np.sqrt(np.mean((raw / 32768.0) ** 2)))

    def end_facts(n):
        s = summaries[n]
        g = (lambda k: s.get(k, s.get("snapshot_" + k, 0)) or 0)
        evs = [f for _, e, f in timeline if e == n]
        return {
            "transmissions": g("transmissions"),
            "rendered": s.get("render_frames", s.get("frames_rendered", g("rendered_samples"))),
            "captured": s.get("capture_frames", s.get("frames_captured", g("captured_samples"))),
            "frames_received": g("frames_received"),
            "peer_frames": g("frames_received") - g("self_frames_gated") - g("self_frames_by_id"),
            "damaged": g("fragments_damaged"), "unparsed": g("frames_unparsed"),
            "peer_found": any(f.get("kind") == "peer-found" for f in evs),
            "connected": any(f.get("kind") == "connection" and f.get("state") == "active" for f in evs),
            "recording_rms": rms[n], "outbound_outcome": s.get("outbound_outcome"),
            "role": s.get("role"),
        }

    endf = {n: end_facts(n) for n in ends}

    def first_time(n, pred):
        for t, e, f in timeline:
            if e == n and pred(f):
                return t - t0
        return None

    directions = {}
    for x, y in ((a_name, b_name), (b_name, a_name)):
        sent = texts[x].encode()
        got = any(r == sent for r in received[y])
        t_found = first_time(y, lambda f: f.get("kind") == "peer-found")
        t_conn = first_time(y, lambda f: f.get("kind") == "connection" and f.get("state") == "active")
        t_recv = first_time(y, lambda f: f.get("kind") == "transfer" and f.get("dir") == "in"
                            and f.get("outcome") == "received")
        t_rcpt = first_time(x, lambda f: f.get("kind") == "transfer" and f.get("dir") == "out"
                            and f.get("outcome") == "receipt-confirmed")
        x_terminal = [f.get("outcome") for _, e, f in timeline
                      if e == x and f.get("kind") == "transfer" and f.get("dir") == "out" and f.get("outcome")]
        receipt = t_rcpt is not None
        ok = got and receipt and t_rcpt <= args.deadline and (t_recv is not None and t_recv <= args.deadline)
        directions[f"{x}->{y}"] = {
            "sent_sha256": sha(sent), "receiver_bytes_match": got,
            "receiver_messages": [{"sha256": sha(r), "bytes": len(r), "matches": r == sent} for r in received[y]],
            "sender_outcomes": x_terminal, "t_receiver_found_peer": t_found, "t_receiver_connected": t_conn,
            "t_received": t_recv, "t_receipt": t_rcpt, "pass_by_deadline": ok,
            "stage": classify(endf[x], endf[y], ok, got, receipt),
        }
    facts["ends"] = endf
    facts["directions"] = directions
    facts["pass"] = all(d["pass_by_deadline"] for d in directions.values())
    facts["summaries"] = summaries
    (folder / "attempt.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
    shutil.copyfile(__file__, folder / Path(__file__).name)
    print(f"attempt {args.label} pair {args.pair}: {'PASS' if facts['pass'] else 'FAIL'}  retained: {folder}")
    for k, d in directions.items():
        f = lambda v: "-" if v is None else f"{v:.1f}"
        print(f"  {k:12} bytes_match={d['receiver_bytes_match']!s:5} found={f(d['t_receiver_found_peer'])} "
              f"conn={f(d['t_receiver_connected'])} recv={f(d['t_received'])} receipt={f(d['t_receipt'])} "
              f"sender={','.join(d['sender_outcomes']) or '-'} stage={d['stage']}")
    for n in ends:
        e = endf[n]
        print(f"  {n:6} role={e['role']} tx={e['transmissions']} rx_frames={e['frames_received']} "
              f"peer_frames={e['peer_frames']} damaged={e['damaged']} unparsed={e['unparsed']} "
              f"rms={e['recording_rms']}")
    sys.exit(0 if facts["pass"] else 1)


if __name__ == "__main__":
    main()
