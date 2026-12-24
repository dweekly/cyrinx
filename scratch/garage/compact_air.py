#!/usr/bin/env python3
"""Over-the-air trial of the compact OFDM control frame against the frame bearer (comparison 2).

The candidate and its receiver are the spike's own code (`scratch/spikes/control_frame_c2/`,
PR #241): `compact_ofdm.encode` and `compact_ofdm.Receiver`, and the frame-bearer baseline
`bearer.encode` / `bearer.decode` (a control message as the first bytes of one profile frame:
profile 12 from the Mac, profile 14 from a phone). File playback and recording only; the live
link is not involved.

One session, at one volume, under the bench audio lock. Every device records continuously. Each
device transmits in turn (Mac, Pixel, Moto), after a minute in which nothing plays:
  N repetitions of the four messages (16-byte beacon, 16-byte grant, 13-byte receipt, 64-byte
  acknowledgement), each sent once as a compact frame and once as a frame-bearer frame carrying
  the same fresh random bytes; within a repetition the eight transmissions are in a seeded random
  order, 1 s apart. The first transmission after the idle minute is reported apart; which kind it
  is alternates by transmitter and by session.
Compact frames are scaled to the frame-bearer frame's digital peak (0.5). A phone plays through
the HIL app's `playrec_pcm` in pieces of at most about 16 s; the Mac through Core Audio.

`score` decodes BLIND: the compact receiver runs over each whole continuous recording with no
start times; frame-bearer frames are found by their chirp over the whole recording and each
candidate decoded. A delivery is a decoded message whose bytes equal one that was sent by that
transmitter in that segment as that kind. Anything else decoded is a false message. Microphone 0 is
the primary score; each microphone is also scored alone. False detections are also counted on the
idle minute of every recording. Transactions are built as observed sequences under the spike's
rule (10 s bar, 20 s give-up, 0.65 s per transmission overhead).

Usage:
  compact_air.py record --label NAME [--reps 5] [--idle 60] [--mac-volume PCT --phone-volume NAME=STEPS ...]
  compact_air.py score DIRECTORY
  compact_air.py table DIRECTORY [DIRECTORY ...]
"""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import time

import numpy as np

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SPIKE = Path(os.environ.get("CSM_SPIKE_DIR", ROOT / "scratch/spikes/control_frame_c2"))
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(SPIKE))
import harness  # noqa: E402
import retain  # noqa: E402
import pair_matrix as pm  # noqa: E402

SR = 48000
DEVICES = ["mac", "pixel", "moto"]
MESSAGES = [("beacon", 16), ("grant", 16), ("receipt", 13), ("ack", 64)]
GAP_S = 1.0
OVERHEAD_S = 0.65
BAR_S, GIVE_UP_S = 10.0, 20.0
FRAME_PEAK = 0.5


def direction(tx):
    return "m2p" if tx == "mac" else "p2m"


def build(tx, reps, rng, first_kind):
    import bearer
    import compact_ofdm
    items = []
    for r in range(reps):
        order = []
        for name, size in MESSAGES:
            payload = rng.bytes(size)
            for kind in ("compact", "frame"):
                order.append(dict(rep=r, message=name, size=size, kind=kind, payload_hex=payload.hex()))
        perm = rng.permutation(len(order))
        order = [order[i] for i in perm]
        if r == 0:
            # the first transmission after idle: a beacon of the kind this segment starts with
            k = next(i for i, it in enumerate(order) if it["message"] == "beacon" and it["kind"] == first_kind)
            order.insert(0, order.pop(k))
        items += order
    waves = []
    for it in items:
        p = bytes.fromhex(it["payload_hex"])
        if it["kind"] == "compact":
            w = FRAME_PEAK * compact_ofdm.encode(p)
        else:
            w = bearer.encode(p, direction(tx))
        it["samples"] = len(w)
        waves.append(np.asarray(w, np.float32))
    # pieces of at most ~16 s, each item followed by GAP_S of silence
    chunks, cur, cur_items, at = [], [], [], 0
    gap = np.zeros(int(GAP_S * SR), np.float32)
    for it, w in zip(items, waves):
        if cur and at + len(w) > 15 * SR:
            chunks.append((np.concatenate(cur), cur_items))
            cur, cur_items, at = [], [], 0
        it["offset"] = at
        cur += [w, gap]
        cur_items.append(it)
        at += len(w) + len(gap)
    chunks.append((np.concatenate(cur), cur_items))
    return items, chunks


@contextlib.contextmanager
def volumes(mac_volume, phone_volume, facts):
    prior = {}
    for name, steps in phone_volume.items():
        s = pm.SERIALS[name]
        prior[name] = int(re.search(r"-> (\d+)", pm.adb(s, "shell", "cmd", "audio", "get-stream-volume", "3").stdout).group(1))
        pm.adb(s, "shell", "cmd", "audio", "set-volume", "3", str(steps))
        got = int(re.search(r"-> (\d+)", pm.adb(s, "shell", "cmd", "audio", "get-stream-volume", "3").stdout).group(1))
        if got != int(steps):
            raise RuntimeError(f"{name} volume not realized: {got}")
        facts[f"{name}_volume_set"] = got
    facts["phone_volume_before"] = prior
    ctx = harness.temporary_mac_output_state(mac_volume) if mac_volume is not None else contextlib.nullcontext()
    try:
        with ctx:
            facts["mac_output_during"] = harness.mac_get_output_state()
            yield
    finally:
        for name, v in prior.items():
            s = pm.SERIALS[name]
            pm.adb(s, "shell", "cmd", "audio", "set-volume", "3", str(v))
            facts[f"{name}_volume_restored"] = int(re.search(
                r"-> (\d+)", pm.adb(s, "shell", "cmd", "audio", "get-stream-volume", "3").stdout).group(1))
        facts["mac_output_after"] = harness.mac_get_output_state()


def segment(folder, tx, reps, idle, rng, first_kind):
    from cold_start import MacRecorder
    from cold_start import wait_for_load
    gate = wait_for_load()
    print(f"load gate before segment {tx}: waited {gate['waited_s']} s, last {gate['checks'][-1][1]:.0f}"
          f"{' UNDER LOAD' if gate['under_load'] else ''}", flush=True)
    receivers = [d for d in DEVICES if d != tx]
    items, chunks = build(tx, reps, rng, first_kind)
    total = sum(len(c) for c, _ in chunks) / SR + 6 * len(chunks)
    rec_seconds = idle + total + 25
    names = {r: f"ca-{r}-{tx}-{time.time_ns()}.pcm" for r in receivers if r != "mac"}
    facts = {"tx": tx, "load_gate": gate, "receivers": receivers, "idle_s": idle, "first_kind": first_kind, "items": items,
             "chunks": [], "load_start": os.getloadavg()}
    for r, name in names.items():
        facts[f"{r}_rec_begin"] = pm.rec_start(pm.SERIALS[r], name, rec_seconds)
    mac_rec = MacRecorder().__enter__() if "mac" in receivers else None
    try:
        facts["idle_begin"] = time.time()
        time.sleep(idle)
        for c, (wave, its) in enumerate(chunks):
            stereo = np.stack([wave, wave], 1)
            facts["chunks"].append({"index": c, "host_start": time.time(), "samples": len(wave),
                                    "items": [items.index(i) for i in its],
                                    "tx_sha256": hashlib.sha256(wave.astype("<f4").tobytes()).hexdigest()})
            if tx == "mac":
                np.save(folder / f"seg-{tx}.self-{c}.npy", np.asarray(pm.mac_playrec(stereo), np.float32))
            else:
                pm.playrec(pm.SERIALS[tx], stereo, f"cas-{tx}-{c}-{time.time_ns()}.pcm",
                           folder / f"seg-{tx}.self-{c}.pcm")
            time.sleep(0.5)
    finally:
        if mac_rec is not None:
            mac_rec.__exit__(None, None, None)
            np.save(folder / f"seg-{tx}.rx-mac.npy", mac_rec.samples())
    for r, name in names.items():
        facts[f"{r}_rec_done"] = pm.rec_finish(pm.SERIALS[r], name, rec_seconds, folder / f"seg-{tx}.rx-{r}.pcm")
    np.savez_compressed(folder / f"tx-{tx}.npz", **{f"chunk{c}": w for c, (w, _) in enumerate(chunks)})
    facts["load_end"] = os.getloadavg()
    return facts


def record(args):
    stamp = time.strftime("%Y%m%d-%H%M%S")
    folder = Path(retain.session_dir(args.outdir)) / "compact-air-20261202" / f"{args.label}-{stamp}"
    folder.mkdir(parents=True, exist_ok=False)
    seed = time.time_ns() & 0xFFFFFFFF
    rng = np.random.default_rng(seed)
    phone_volume = dict(kv.split("=", 1) for kv in args.phone_volume)
    facts = {"label": args.label, "seed": seed, "reps": args.reps, "idle_s": args.idle, "segments": [],
             "spike_dir": str(SPIKE), "spike_sha256": {f: hashlib.sha256((SPIKE / f).read_bytes()).hexdigest()
                                                      for f in ("compact_ofdm.py", "bearer.py", "clib_core.py")},
             "revision": os.popen(f"git -C {ROOT} rev-parse HEAD").read().strip(), "host_start": time.time()}
    with harness.exclusive_android_audio_lock(f"compact-air {args.label}"):
        with volumes(args.mac_volume, phone_volume, facts):
            for i, tx in enumerate(DEVICES):
                first = ("compact", "frame")[(i + args.flip) % 2]
                facts["segments"].append(segment(folder, tx, args.reps, args.idle, rng, first))
                (folder / "record.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
                print(f"segment {tx} recorded", flush=True)
    facts["host_end"] = time.time()
    (folder / "record.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
    import shutil
    shutil.copyfile(__file__, folder / Path(__file__).name)
    print(f"retained: {folder}", flush=True)
    return folder


# ---------------- scoring ----------------

def frame_candidates(x, head):
    from scipy.signal import fftconvolve
    m = np.abs(fftconvolve(x.astype(np.float64), head[::-1].astype(np.float64), mode="valid"))
    med = np.median(m) + 1e-12
    work, out = m.copy(), []
    while True:
        k = int(np.argmax(work))
        if work[k] < 12 * med:
            break
        out.append(k)
        work[max(0, k - 2 * SR):k + 2 * SR] = 0
    return sorted(out)


def decode_all(x, tx):
    """Blind decodes over one microphone's whole recording: [(kind, sample, payload)]."""
    import bearer
    import compact_ofdm
    out = [("compact", s, p) for s, p in compact_ofdm.Receiver().receive(x)]
    d = direction(tx)
    head = bearer.encode(bytes(16), d)[:4096]
    n = bearer.frame_samples(d)
    for k in frame_candidates(x, head):
        p = bearer.decode(x[max(0, k - 3072):k + n + 8000], d)
        if p is not None:
            out.append(("frame", k, p))
    return out


def decode_frames_two_mic(rx, tx):
    """Frame-bearer decodes with both phone microphones given to the batch decoder, as the live link
    does on a phone (the spike's baseline decodes one microphone). [(sample, payload)]"""
    import ctypes
    import zlib
    import bearer
    import clib_core
    d = direction(tx)
    p, frame, capacity, blocks = bearer.profile(bearer.PROFILE[d])
    head = bearer.encode(bytes(16), d)[:4096]
    out = []
    for k in frame_candidates(rx.sum(axis=1), head):
        w = np.ascontiguousarray(rx[max(0, k - 3072):k + frame + 8000].reshape(-1), dtype=np.float32)
        batch = bearer.Input(struct_size=80, abi_version=1, channel_count=2)
        base = w.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
        for c in range(2):
            batch.channels[c] = bearer.View(base, len(w), c, 2, c)
        payload, mask = (ctypes.c_uint8 * capacity)(), (ctypes.c_uint8 * blocks)()
        r = bearer.Result(struct_size=136, abi_version=1)
        st = clib_core.lib().cyrinx_batch_decode_v2(ctypes.byref(p), ctypes.byref(batch), payload,
                                                    ctypes.c_size_t(capacity), mask, ctypes.c_size_t(blocks),
                                                    ctypes.byref(r))
        if st != 0 or not mask[0]:
            continue
        b = bytes(payload[:256])
        if b[0] != 0xC7 or b[1] != 1:
            continue
        n = int.from_bytes(b[2:4], "big")
        if n <= 64 and zlib.crc32(b[:4 + n]).to_bytes(4, "big") == b[4 + n:8 + n]:
            out.append((k, b[4:4 + n]))
    return out


def idle_false(x, idle_s):
    import compact_ofdm
    seg = x[int(1 * SR):int((idle_s - 2) * SR)]
    r = compact_ofdm.Receiver()
    got = r.receive(seg)
    return {"compact_detections": r.detections, "compact_messages": len(got)}


def score(folder):
    folder = Path(folder)
    facts = json.loads((folder / "record.json").read_text())
    out = {"label": facts["label"], "segments": []}
    for seg in facts["segments"]:
        tx = seg["tx"]
        items = seg["items"]
        sent = {(it["kind"], it["payload_hex"]): i for i, it in enumerate(items)}
        srow = {"tx": tx, "rx": {}}
        for r in seg["receivers"]:
            path = folder / f"seg-{tx}.rx-{r}.{'npy' if r == 'mac' else 'pcm'}"
            if not path.exists():
                srow["rx"][r] = {"missing": path.name}
                continue
            rx = pm.load_rx(path)
            per_mic = {}
            for m in range(rx.shape[1]):
                x = rx[:, m].astype(np.float64)
                got = decode_all(x, tx)
                delivered = sorted({sent[(k, p.hex())] for k, _, p in got if (k, p.hex()) in sent})
                false = [(k, s, p.hex()) for k, s, p in got if (k, p.hex()) not in sent]
                per_mic[f"mic{m}"] = {"delivered": delivered, "false": false, "idle": idle_false(x, seg["idle_s"])}
            if rx.shape[1] == 2:
                got = decode_frames_two_mic(rx, tx)
                per_mic["both (frame bearer only)"] = {
                    "delivered": sorted({sent[("frame", p.hex())] for _, p in got if ("frame", p.hex()) in sent}),
                    "false": [("frame", s, p.hex()) for s, p in got if ("frame", p.hex()) not in sent],
                    "idle": {"compact_detections": 0, "compact_messages": 0}}
            srow["rx"][r] = per_mic
        out["segments"].append(srow)
        print(f"scored {tx}", flush=True)
    (folder / "score.json").write_text(json.dumps(out, indent=1) + "\n")
    return out


def airtime(kind, size, tx):
    if kind == "compact":
        return (30720 if size <= 16 else 38912) / SR
    return 190464 / SR if tx == "mac" else 202752 / SR


def sequences(req, rep, t_req, t_rep):
    """Observed sequences: consecutive trials, retried until request and reply both arrive in one
    round; each round costs both airtimes plus 2 x 0.65 s; failed once the next round would end
    after 20 s. Returns completion times (None for a failed sequence)."""
    out, i = [], 0
    n = min(len(req), len(rep))
    rnd = t_req + t_rep + 2 * OVERHEAD_S
    while i < n:
        t = 0.0
        done = None
        while i < n and t + rnd <= GIVE_UP_S:
            t += rnd
            ok = req[i] and rep[i]
            i += 1
            if ok:
                done = t
                break
        if done is None and t + rnd > GIVE_UP_S:
            out.append(None)
        elif done is not None:
            out.append(done)
        else:
            break  # ran out of trials mid-sequence: not counted
    return out


def table(folders):
    rows = {}
    trials = {}
    false_total = {}
    first = []
    for f in folders:
        f = Path(f)
        facts = json.loads((f / "record.json").read_text())
        sc = json.loads((f / "score.json").read_text())
        vol = "lower" if facts.get("mac_output_during", {}).get("volume_percent", 94) < 90 else "as found"
        for seg, sseg in zip(facts["segments"], sc["segments"]):
            tx = seg["tx"]
            for r, mics in sseg["rx"].items():
                if "missing" in mics:
                    continue
                for mic, res in mics.items():
                    got = set(res["delivered"])
                    key_f = (vol, tx, r, mic)
                    false_total[key_f] = (len(res["false"]), res["idle"])
                    for i, it in enumerate(seg["items"]):
                        if mic.startswith("both") and it["kind"] != "frame":
                            continue
                        if i == 0:
                            first.append((vol, tx, r, mic, it["kind"], i in got))
                            continue
                        k = (vol, tx, r, mic, it["kind"], it["message"])
                        a = rows.setdefault(k, [0, 0])
                        a[0] += i in got
                        a[1] += 1
                        trials.setdefault((vol, tx, r, mic, it["kind"], it["message"]), []).append(i in got)
    print("| Volume | From | To | Mic | Kind | Beacon 16 | Grant 16 | Receipt 13 | Ack 64 |")
    print("|---|---|---|---|---|---:|---:|---:|---:|")
    keys = sorted({k[:5] for k in rows})
    for k in keys:
        cells = [rows.get(k + (m,), [0, 0]) for m, _ in MESSAGES]
        print(f"| {k[0]} | {k[1]} | {k[2]} | {k[3]} | {k[4]} | " + " | ".join(f"{a}/{b}" for a, b in cells) + " |")
    print("\nFirst transmission after the idle minute:\n")
    print("| Volume | From | To | Mic | Kind | Delivered |")
    print("|---|---|---|---|---|---|")
    for row in first:
        print(f"| {row[0]} | {row[1]} | {row[2]} | {row[3]} | {row[4]} | {'yes' if row[5] else 'no'} |")
    print("\nFalse messages (decoded bytes matching nothing sent) over each whole recording, and compact-receiver "
          "detections and messages on the idle minute:\n")
    print("| Volume | From | To | Mic | False messages, whole recording | Idle: detections | Idle: messages |")
    print("|---|---|---|---|---:|---:|---:|")
    for k, (n, idle) in sorted(false_total.items()):
        print(f"| {k[0]} | {k[1]} | {k[2]} | {k[3]} | {n} | {idle['compact_detections']} | {idle['compact_messages']} |")
    print("\nObserved sequences on microphone 0 (finished within 10 s of those formed; 20 s give-up):\n")
    print("| Volume | Pair (initiator first) | Transaction | Kind | Within 10 s | Formed | Completion times (s) |")
    print("|---|---|---|---|---:|---:|---|")
    vols = sorted({k[0] for k in trials})
    for vol in vols:
        for a in DEVICES:
            for b in DEVICES:
                if a == b:
                    continue
                for kind in ("compact", "frame"):
                    for tname, (qm, pm_) in (("beacon-reply", ("beacon", "beacon")), ("grant-ack", ("grant", "ack"))):
                        req = trials.get((vol, a, b, "mic0", kind, qm))
                        rep = trials.get((vol, b, a, "mic0", kind, pm_))
                        if not req or not rep:
                            continue
                        size_q = 16
                        size_p = 16 if pm_ == "beacon" else 64
                        seqs = sequences(req, rep, airtime(kind, size_q, a), airtime(kind, size_p, b))
                        ok = sum(1 for s in seqs if s is not None and s <= BAR_S)
                        times = ", ".join("fail" if s is None else f"{s:.1f}" for s in seqs)
                        print(f"| {vol} | {a} to {b} | {tname} | {kind} | {ok} | {len(seqs)} | {times} |")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("record")
    r.add_argument("--label", required=True)
    r.add_argument("--reps", type=int, default=5)
    r.add_argument("--idle", type=float, default=60.0)
    r.add_argument("--mac-volume", type=int, default=None)
    r.add_argument("--phone-volume", action="append", default=[])
    r.add_argument("--flip", type=int, default=0, help="1: the first segment starts with a frame-bearer beacon")
    r.add_argument("--outdir", default=None)
    s = sub.add_parser("score")
    s.add_argument("folder")
    t = sub.add_parser("table")
    t.add_argument("folders", nargs="+")
    a = ap.parse_args()
    if a.cmd == "record":
        score(record(a))
    elif a.cmd == "score":
        score(a.folder)
    else:
        table(a.folders)


if __name__ == "__main__":
    main()
