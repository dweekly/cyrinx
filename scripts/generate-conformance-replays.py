"""Make, or check, the generated replay of every registered profile used by the batch replay.

Each replay is one frame of a registered profile, encoded by the C batch encoder from a payload
seeded by the profile's ID, then passed through a fixed synthetic channel: two short echoes, a
gain, noise 35 dB below the frame, and rounding to 16-bit PCM (Tests/BatchReplay/generate.c).
These are generated inputs. No loudspeaker, microphone or room was involved, and they are not
evidence of how any profile behaves over the air.

Usage:
  generate-conformance-replays.py emit     write the captures and print what the replay list needs
  generate-conformance-replays.py verify   regenerate and compare with the committed captures

`verify` fails if the encoder, the channel or the generator no longer makes the committed bytes.
The transmitted payload is never committed; its hash is what the replay list holds, so a block a
decoder reports valid is checked against what was sent, not against another decoder.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "Sources/CCyrinx"
OUTPUT = ROOT / "Tests/Fixtures/conformance/generated"
REGISTRY = ROOT / "Tests/Fixtures/profiles/cyrinx_profiles_v2.json"
MANIFEST = ROOT / "Tests/Fixtures/conformance/november-batch.json"
SOURCES = ["cyrinx_batch.c", "cyrinx_profiles.c", "cyrinx_sha256.c", "cyrinx_bulk.c", "cyrinx_bulk_combine.c",
           "cyrinx_bulk_echo.c", "cyrinx_fft.c", "kissfft/kiss_fft.c", "kissfft/kiss_fftr.c"]
COMMAND = ".venv/bin/python scripts/generate-conformance-replays.py emit"


def capture_path(profile):
    return OUTPUT / f"registered-{profile}.s16"


def build(work):
    """The generator, on the portable FFT and with no fused multiply-add, so any host makes the same bytes."""
    program = work / "generate"
    subprocess.run(["clang", "-std=c11", "-O2", "-ffp-contract=off", "-Dkiss_fft_scalar=double",
                    "-I", CORE / "include", "-I", CORE / "kissfft", ROOT / "Tests/BatchReplay/generate.c",
                    *[CORE / name for name in SOURCES], "-lm", "-o", program], check=True)
    return program


def generate(program, work, profile):
    capture, payload = work / f"{profile}.s16", work / f"{profile}.payload"
    subprocess.run([program, str(profile), capture, payload], check=True)
    return capture.read_bytes(), payload.read_bytes()


def staged(pcm):
    """The float32 the replay hands to every binding: each 16-bit sample divided by 32768."""
    from array import array

    samples = array("h", pcm)
    return array("f", (value / 32768.0 for value in samples)).tobytes()


def main():
    command = sys.argv[1] if len(sys.argv) == 2 else ""
    if command not in ("emit", "verify"):
        print(__doc__)
        return 2
    if sys.byteorder != "little":
        raise SystemExit("the captures are little-endian and this host is not")
    registry = json.loads(REGISTRY.read_text())["profiles"]
    listed = {case["name"]: case for case in json.loads(MANIFEST.read_text())["cases"]}
    rows, failures = [], []
    with tempfile.TemporaryDirectory(prefix="cyrinx-generated-replays-") as tmp:
        work = Path(tmp)
        program = build(work)
        for entry in registry:
            profile = entry["id"]
            pcm, payload = generate(program, work, profile)
            path = capture_path(profile)
            row = {
                "name": f"generated-registered-{profile}", "registered_profile": profile,
                "path": path.relative_to(ROOT).as_posix(), "pcm_format": "s16le", "origin": "generated",
                "generator": COMMAND, "pcm_sha256": hashlib.sha256(staged(pcm)).hexdigest(),
                "mask": "1" * entry["blockCount"], "valid_payload_sha256": hashlib.sha256(payload).hexdigest(),
            }
            if command == "emit":
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(pcm)
                rows.append(dict(row, identity=entry["identitySha256"]))
                continue
            if not path.exists() or path.read_bytes() != pcm:
                failures.append(f"{row['path']}: the committed capture is not what the generator makes")
            # A capture no case replays has tested nothing: each must be in the replay list, as made.
            case = listed.get(row["name"])
            if case is None:
                failures.append(f"{row['name']}: not in the replay list")
            else:
                failures += [f"{row['name']}: {key} in the replay list is not what the generator makes"
                             for key, value in row.items() if case.get(key) != value]
    if command == "verify":
        if failures:
            print("FAILED:\n  " + "\n  ".join(failures))
            return 1
        print(f"the {len(registry)} committed generated replays are what the generator makes, and the replay "
              "list replays each of them as made")
        return 0
    print(json.dumps(rows, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
