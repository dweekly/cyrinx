#!/usr/bin/env python3
"""Make batch-replay cases from the 2026-12-01 over-the-air screen of desk profiles 11 to 13.

The screen (`scratch/garage/scrambler_air_screen.py` at 61a05da, PR #147) played four frames of
each desk profile from the Mac's speakers while each phone recorded, and retained the recordings
under `desk-air-20261201-{11,12,13}/<serial>.pcm` (int16, two channels interleaved, 48 kHz). This
cuts, for each profile and phone, the first dense control (slot 0) and the first record (slot 1)
with the screen's own rule (`score`): one alignment for the whole capture where the chirps add up
at their scheduled spacing, then `[at - LEAD, at + frame + TAIL)` per slot, one channel when the
phone reports one microphone on both, both interleaved otherwise, and int16 / 32768 as float32.

The cut windows are not copied: each case names the original recording by archive-relative path
and SHA-256, with the window's start and length, as the November cases do, and the replay cuts
the same window again. Every block the C decoder reports valid is checked here against the bytes
the screen transmitted before a case is written; the decoder's decision is not trusted alone.

Usage:
  desk_air_replay_fixtures.py emit     # print the replay cases and write the provenance record
  desk_air_replay_fixtures.py verify   # recompute and compare with the committed list and record
"""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile

import numpy as np
from scipy.signal import fftconvolve

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import android_stream as stream  # noqa: E402

# The same archive the replay runner reads (check-batch-replay.py --archive default).
ARCHIVE = Path(os.environ.get("CYRINX_GARAGE_ARTIFACTS") or Path.home() / "dev/cyrinx-artifacts/garage")
MANIFEST = ROOT / "Tests/Fixtures/conformance/november-batch.json"
PROVENANCE = ROOT / "Tests/Fixtures/conformance/desk-air-20261201.provenance.json"
PHONES = {"Pixel 7a": "pixel", "moto g - 2026": "moto"}  # by the model each screen recorded
PROFILES = (11, 12, 13)
SLOTS = {0: "control", 1: "record"}
GAP, LEAD, TAIL = 12000, 3072, 8000  # scrambler_air_screen.py at 61a05da
RECEIVER = {"PRIMARY": 0, "MRC": 1}
REASON = {name: code for code, name in stream.REASONS.items()}


def payloads(capacity):
    """scrambler_air_screen.payloads: what each frame carried, by name."""
    rng = np.random.default_rng(20261122)
    return {"dense-0": rng.bytes(capacity), "dense-1": rng.bytes(capacity),
            "record-A": rng.bytes(128), "record-B": rng.bytes(128)}


def file_sha(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def manifest_provenance(record, serial):
    """The replay list's provenance fields (check-batch-replay.py PROVENANCE_FIELDS) for one case,
    from the same facts as its record in the separate provenance file. The list names the phone's
    recording by its serial; the record does not repeat it."""
    tx, rx = record["transmitter"], record["receiver"]
    return {
        "acquisition_date": record["acquired"],
        "devices": f"{tx['device']} transmitting; {rx['model']} ({serial}) receiving",
        "os_build": f"phone {rx['build']}; Mac not recorded",
        "route": f"Mac speakers to {rx['model']} through desk air; {rx['route']}",
        "sample_format": record["format"],
        "sample_rate": 48000,
        "channel_order": record["channel_order"],
        "gain_volume": f"Mac output volume {tx['volume_percent']}%, muted {str(tx['muted']).lower()}; "
                       f"phone gain {rx['gain']}",
        "pose": record["pose"],
        "expected_scope": "retained replay of one desk placement on one evening; decoder conformance only, "
                          "not a route qualification",
        "custodian": record["custodian"],
    }


def cases(codec):
    rows, provenance = [], []
    for profile_id in PROFILES:
        folder = f"desk-air-20261201-{profile_id}"
        trial = json.loads((ARCHIVE / folder / "trial.json").read_text())
        profile = codec.profile(profile_id)
        frame, capacity = codec.sizes(profile)
        data = payloads(capacity)
        waves = [np.pad(codec.encode(profile, data[name]), (0, GAP)) for _, _, name in trial["schedule"]]
        wave = np.concatenate(waves).astype("<f4")
        if hashlib.sha256(wave.tobytes()).hexdigest() != trial["tx_float32_sha256"]:
            raise ValueError(f"{folder}: rebuilt transmission differs from the one the screen played")
        identity = bytes(profile.identity_sha256).hex()
        serials = {facts["model"]: serial for serial, facts in trial["phones"].items()}
        for model, phone in PHONES.items():
            serial = serials[model]
            path = ARCHIVE / folder / f"{serial}.pcm"
            raw = np.fromfile(path, "<i2").reshape(-1, 2)
            step, room = frame + GAP, len(raw) - len(wave)
            matched = np.abs(fftconvolve(raw[:, 0].astype(float), wave[:4096].astype(float)[::-1], mode="valid"))
            start = int(np.argmax(sum(matched[s * step:s * step + room] for s in range(len(trial["schedule"])))))
            for slot, kind in SLOTS.items():
                name = trial["schedule"][slot][2]
                at = start + slot * step
                first, end = max(0, at - LEAD), at + frame + TAIL
                window = raw[first:end]
                active = np.max(np.abs(window.astype("i4")), axis=1) >= 64
                mono = bool(active.sum() >= 4800 and np.mean(window[active, 0] == window[active, 1]) >= 0.999)
                pcm = (window[:, 0] if mono else window.reshape(-1)).astype(np.float32) / 32768
                decoded = codec.decode(profile, pcm if mono else pcm.reshape(-1, 2))
                if decoded["status"] != 0 or decoded["identity"] != identity:
                    raise ValueError(f"{folder}/{serial} slot {slot}: decode status {decoded['status']}")
                sent = data[name] + bytes(capacity - len(data[name]))
                mask = decoded["mask"]
                valid = b"".join(decoded["payload"][i * 256:(i + 1) * 256] for i, v in enumerate(mask) if v == "1")
                expected = b"".join(sent[i * 256:(i + 1) * 256] for i, v in enumerate(mask) if v == "1")
                if valid != expected:
                    raise ValueError(f"{folder}/{serial} slot {slot}: a valid block differs from the transmitted bytes")
                case_name = f"desk-air-p{profile_id}-{phone}-{kind}"
                case = {"name": case_name, "registered_profile": profile_id,
                        "archive": f"{folder}/{serial}.pcm", "source_sha256": file_sha(path),
                        "start": first, "samples": end - first}
                if not mono:
                    case["channels"] = 2
                case.update(pcm_sha256=hashlib.sha256(pcm.astype("<f4").tobytes()).hexdigest(), mask=mask,
                            valid_payload_sha256=hashlib.sha256(expected).hexdigest(),
                            receiver=RECEIVER[decoded["receiver"]], reason=REASON[decoded["reason"]],
                            clipping=decoded["clipping"], nonfinite=decoded["nonfinite"],
                            metrics={key: {"value": float(decoded[key]), "tolerance": 1e-9}
                                     if np.isfinite(decoded[key]) else {"value": "inf", "tolerance": 0}
                                     for key in ("evm_rms", "primary_holdout_pilot_rms", "mrc_holdout_pilot_rms")})
                rows.append(case)
                facts = trial["phones"][serial]
                provenance.append({
                    "case": case_name, "classification": "retained replay of an over-the-air capture",
                    "acquired": "2026-12-01", "screen": f"{folder} (scrambler_air_screen.py record, revision "
                                                        f"{trial['revision']})",
                    "transmitter": {"device": "MacBook Pro (Apple M4 Max), built-in speakers",
                                    "volume_percent": trial["mac_output"]["volume_percent"],
                                    "muted": trial["mac_output"]["muted"],
                                    "transmission_float32_sha256": trial["tx_float32_sha256"]},
                    "receiver": {"model": facts["model"], "build": facts["build_fingerprint"],
                                 "app_apk_sha256": facts["installed_package_apk_sha256"],
                                 "route": "HIL app rec_pcm, built-in microphones", "gain": "not recorded"},
                    "pose": ("Moto G about 20 cm from the Mac (acoustic ranging, not tape-measured)"
                             if phone == "moto" else
                             "Pixel 7a about 63 cm from the Mac (acoustic ranging, not tape-measured)"),
                    "format": "int16 little-endian, two channels interleaved, 48,000 Hz; window converted to "
                              "float32 as sample / 32768",
                    "channels_decoded": 1 if mono else 2,
                    "channel_order": "channel 0 is the decoder's primary" + (
                        "; the phone reports one microphone on both channels, so channel 0 alone is decoded"
                        if mono else ""),
                    "frame": {"slot": slot, "schedule_label": trial["schedule"][slot][0], "payload": name},
                    "cut": f"scrambler_air_screen.py score(): alignment {start}, window [{first}, {end})",
                    "custodian": "David Weekly's local archive ~/dev/cyrinx-artifacts/garage",
                    "file_sha256": case["source_sha256"], "window_float32_sha256": case["pcm_sha256"],
                    "blocks_valid_verified_against_transmitter": f"{mask.count('1')}/{len(mask)}"})
                case.update(origin="recorded", provenance=manifest_provenance(provenance[-1], serial))
    return rows, provenance


def main():
    mode = sys.argv[1] if len(sys.argv) == 2 else ""
    if mode not in ("emit", "verify"):
        raise SystemExit(__doc__)
    with tempfile.TemporaryDirectory(prefix="cyrinx-desk-air-") as tmp:
        rows, provenance = cases(stream.Codec(tmp))
    if mode == "emit":
        PROVENANCE.write_text(json.dumps(provenance, indent=1) + "\n")
        print(json.dumps(rows, indent=1))
        return
    listed = {c["name"]: c for c in json.loads(MANIFEST.read_text())["cases"]}
    problems = [row["name"] for row in rows if listed.get(row["name"]) != row]
    if json.loads(PROVENANCE.read_text()) != provenance:
        problems.append(PROVENANCE.name)
    print("verify:", "OK" if not problems else "differs: " + ", ".join(problems))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
