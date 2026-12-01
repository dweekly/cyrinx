"""Compare the C batch ABI, Swift C interop and Kotlin/JNI on fixed PCM windows."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ADAPTERS = ROOT / "Tests/BatchReplay"
CORE = ROOT / "Sources/CCyrinx"
MANIFEST = ROOT / "Tests/Fixtures/conformance/november-batch.json"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def run(args):
    return subprocess.run([str(arg) for arg in args], check=True, stdout=subprocess.PIPE).stdout


def compile_probes(build, backend, java_home, jar):
    apple = sys.platform == "darwin"
    suffix = ".dylib" if apple else ".so"
    shared = "-dynamiclib" if apple else "-shared"
    library = build / ("libbatch" + suffix)
    includes = ["-I", CORE / "include", "-I", CORE / "kissfft"]
    sources = [CORE / name for name in (
        "cyrinx_batch.c", "cyrinx_profiles.c", "cyrinx_sha256.c", "cyrinx_bulk.c",
        "cyrinx_fft.c", "kissfft/kiss_fft.c", "kissfft/kiss_fftr.c",
    )]
    fft = ["-DCYRINX_FFT_ACCELERATE", "-framework", "Accelerate"] if backend == "Accelerate" else []
    run(["clang", "-std=c11", "-O2", "-fPIC", shared, "-Dkiss_fft_scalar=double",
         *includes, *sources, *fft, "-lm", "-o", library])
    link = [library, f"-Wl,-rpath,{build}"]
    direct = build / "direct"
    run(["clang", *includes, ADAPTERS / "direct.c", *link, "-o", direct])
    swift = build / "swift-replay"
    # Both backends compile the shipping Swift wrapper against their own C build.
    headers = " ".join(f'header "{CORE}/include/cyrinx/{name}.h"' for name in ("cyrinx_batch", "cyrinx_bulk"))
    (build / "module.modulemap").write_text(f"module CCyrinx {{ {headers} export * }}\n")
    swift_flags = ["swiftc", "-swift-version", "6", "-module-cache-path", build.parent / "modules",
                   "-I", build, "-I", CORE / "include"]
    wrapper = build / ("libCyrinx" + suffix)
    run([*swift_flags, "-enable-testing", "-emit-module", "-emit-library", "-module-name", "Cyrinx",
         "-emit-module-path", build / "Cyrinx.swiftmodule", ROOT / "Sources/Cyrinx/BatchPHY.swift",
         library, "-Xlinker", "-rpath", "-Xlinker", build, "-o", wrapper])
    run([*swift_flags, "-I", ADAPTERS, ADAPTERS / "Replay.swift", wrapper,
         library, "-Xlinker", "-rpath", "-Xlinker", build, "-o", swift])
    jni = build / ("libreplay" + suffix)
    run(["clang", "-std=c11", shared, "-fPIC", *includes, "-I", java_home / "include",
         "-I", java_home / "include" / ("darwin" if apple else "linux"),
         ADAPTERS / "jni.c", *link, "-o", jni])
    probes = {"C": [direct], "Swift": [swift],
              "Kotlin/JNI": [java_home / "bin/java", "-Xcheck:jni", "-cp", jar, "Replay", jni]}
    if backend == "KISS":
        # The same C sources and probe, instrumented. Any report from either sanitizer ends the
        # process with a failure, which fails the run.
        checked = build / "direct-sanitized"
        run(["clang", "-std=c11", "-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
             "-Dkiss_fft_scalar=double", *includes, ADAPTERS / "direct.c", *sources, "-lm", "-o", checked])
        probes[SANITIZED] = [checked]
    return probes


def fixture_bytes(case, archive):
    if "path" in case:
        pcm = (ROOT / case["path"]).read_bytes()
        if "secondary_path" in case:
            from array import array

            primary = array("f", pcm)
            secondary = array("f", (ROOT / case["secondary_path"]).read_bytes())
            aligned = min(len(primary), len(secondary))
            stereo = array("f", [0]) * (aligned * 2)
            stereo[::2], stereo[1::2] = primary[:aligned], secondary[:aligned]
            pcm = stereo.tobytes()
        if "dropout" in case:
            pcm = bytearray(pcm)
            period, width = case["dropout"]["period"], case["dropout"]["width"]
            for start in range(0, len(pcm), 4 * period):
                end = min(start + 4 * width, len(pcm))
                pcm[start:end] = bytes(end - start)
        if {"gain", "nonfinite_at", "truncate", "delay"} & case.keys():
            from array import array

            samples = array("f", bytes(pcm))
            if "gain" in case:  # Overdrive, then clamp as a full-scale recorder would.
                samples = array("f", (max(-1.0, min(1.0, s * case["gain"])) for s in samples))
            # A position past the end would leave the capture untouched and the fault untested, and
            # an empty capture cannot reach the decoder at all.
            if "delay" in case:
                # The capture starts late: silence first, the same length kept, so the end of the
                # frame falls off. A delay of nothing, or of the whole capture, tests nothing.
                if not 0 < case["delay"] < len(samples):
                    raise ValueError(f"{case['name']}: delay must fall inside the {len(samples)}-sample capture")
                samples = array("f", bytes(4 * case["delay"])) + samples[:len(samples) - case["delay"]]
            kept = case.get("truncate", len(samples))
            if not 0 < kept <= len(samples) or ("truncate" in case and kept == len(samples)):
                raise ValueError(f"{case['name']}: truncate must shorten the {len(samples)}-sample capture, not empty it")
            if "nonfinite_at" in case and not 0 <= case["nonfinite_at"] < kept:
                raise ValueError(f"{case['name']}: nonfinite_at must fall inside the {kept} samples that are kept")
            if "nonfinite_at" in case:
                samples[case["nonfinite_at"]] = math.nan
            pcm = samples[:case.get("truncate", len(samples))].tobytes()
    else:
        import numpy as np

        source = archive / case["archive"]
        with source.open("rb") as file:
            if hashlib.file_digest(file, "sha256").hexdigest() != case["source_sha256"]:
                raise ValueError(f"source digest mismatch for {source}")
        start, count = case["start"], case["samples"]
        if source.suffix == ".pcm":
            # A phone's raw recording: int16, two channels interleaved. One channel is channel 0;
            # two stay interleaved. Converted as the over-the-air screen converted it.
            window = np.fromfile(source, "<i2").reshape(-1, 2)[start:start + count]
            window = window if case.get("channels", 1) == 2 else window[:, 0]
            pcm = (window.reshape(-1).astype(np.float32) / 32768).astype("<f4").tobytes()
            count *= case.get("channels", 1)
        elif "member" in case:
            with np.load(source, allow_pickle=False) as arrays:
                pcm = arrays[case["member"]][start:start + count].astype("<f4").tobytes()
        else:
            pcm = np.load(source, allow_pickle=False)[start:start + count].astype("<f4").tobytes()
        if len(pcm) != 4 * count:
            raise ValueError(f"truncated window in {source}")
    if sha(pcm) != case["pcm_sha256"]:
        raise ValueError(f"PCM digest mismatch in {case['name']}")
    return pcm


SANITIZED = "C (ASan+UBSan)"
HEADER = struct.Struct("<i32s8I4Q3d")  # Tests/BatchReplay/Packet.h
EXACT = ("status", "identity", "profile_id", "receiver", "reason", "blocks_total", "blocks_ok",
         "validity_required", "clipping", "nonfinite", "payload_required", "frame_samples",
         "logical_samples", "payload_bytes")
FIXTURE_ID_BASE = 0xF000  # Tests/BatchReplay/Profiles.h
# Profile arguments no probe may accept: an unregistered ID, an ID that is not a number, an
# unknown test geometry, and text that is not a key.
UNKNOWN_PROFILES = ("registered:16", "registered:", "registered:8x", "99", "seven")
INVALID_ARGUMENT = -1  # CYRINX_STATUS_ERR_INVALID_ARGUMENT
DECODE_FAILURE = -10  # CYRINX_STATUS_ERR_DECODE
METRICS = ("evm_rms", "primary_holdout_pilot_rms", "mrc_holdout_pilot_rms")


def plain(value):
    """A metric as JSON can carry it: the number, or a name for a value that is not finite."""
    if isinstance(value, float) and not math.isfinite(value):
        return "nan" if math.isnan(value) else ("inf" if value > 0 else "-inf")
    return value


def parse(packet):
    """Split one binding's record into named fields, the ordered mask and the payload."""
    if len(packet) < HEADER.size:
        raise ValueError(f"record: {len(packet)} bytes is shorter than the header")
    values = HEADER.unpack_from(packet)
    record = dict(zip(EXACT + METRICS, values))
    record["identity"] = record["identity"].hex()
    body = packet[HEADER.size:]
    if record["status"] == 0:
        blocks = record["blocks_total"]
        record["mask"], record["payload"] = body[:blocks], body[blocks:]
    elif body:
        raise ValueError("record: a rejected decode carried a mask or payload")
    return record


def probe_profile(case):
    """The profile argument every probe is given for this case (Tests/BatchReplay/Profiles.h)."""
    if "registered_profile" in case:
        return f"registered:{case['registered_profile']}"
    return str(case["profile"])


def profile_facts(case, manifest):
    """The identity, ID and frame length of the profile a case names.

    A test geometry is known by its key and reports FIXTURE_ID_BASE plus that key. A registered
    profile is known by, and reports, its registered ID.
    """
    if "registered_profile" in case:
        entry = manifest["registered_profiles"][str(case["registered_profile"])]
        return dict(identity=entry["identity"], profile_id=case["registered_profile"],
                    frame_samples=entry["frame_samples"])
    key = case["profile"]
    return dict(identity=manifest["profile_identities"][key], profile_id=FIXTURE_ID_BASE + key,
                frame_samples=manifest["frame_samples"][key])


def channel_count(case):
    """Channels interleaved in a case's capture: a second microphone file, or a recording's two."""
    return 2 if "secondary_path" in case else case.get("channels", 1)


def expectation(case, manifest, pcm):
    """What every binding must report for this case, from the list and the input itself."""
    channels = channel_count(case)
    if case.get("status", 0) == DECODE_FAILURE:
        # The decoder gave up after reading the capture. It still reports which profile it was
        # given, what that profile needs, how much it read and what it saw, with nothing produced.
        blocks = case["blocks"]
        return dict(status=DECODE_FAILURE, **profile_facts(case, manifest), receiver=case["receiver"],
                    reason=case["reason"], blocks_total=blocks, blocks_ok=0, validity_required=blocks,
                    clipping=case["clipping"], nonfinite=case["nonfinite"], payload_required=256 * blocks,
                    logical_samples=len(pcm) // 4 // channels, payload_bytes=0)
    if case.get("status", 0):
        return dict(status=case["status"])
    mask = case["mask"]
    return dict(status=0, **profile_facts(case, manifest), receiver=case["receiver"],
                reason=case["reason"], blocks_total=len(mask), blocks_ok=mask.count("1"),
                validity_required=len(mask), clipping=case["clipping"], nonfinite=case["nonfinite"],
                payload_required=256 * len(mask), logical_samples=len(pcm) // 4 // channels,
                payload_bytes=256 * len(mask))


class Mismatch(ValueError):
    """A record that differs from the list. `outcome` holds whatever was compared before it did."""

    def __init__(self, message, outcome=None):
        super().__init__(message)
        self.outcome = outcome or {}


def compare(case, expected, record):
    """Raise naming the first field that differs; return what was observed otherwise."""
    for field, value in expected.items():
        if record[field] != value:
            raise Mismatch(f"{field}: expected {value}, observed {record[field]}")
    if expected["status"] == INVALID_ARGUMENT:
        return {}
    outcome = {field: record[field] for field in EXACT if field != "status"}
    if expected["status"] == 0:
        mask, payload = record["mask"], record["payload"]
        ordered = "".join(str(v) for v in mask)
        if any(v > 1 for v in mask) or ordered != case["mask"]:
            raise Mismatch(f"mask: expected mask {case['mask']}, observed {ordered}")
        if len(payload) != 256 * len(mask):
            raise Mismatch(f"payload: expected {256 * len(mask)} bytes, observed {len(payload)}")
        valid = b"".join(payload[i * 256:(i + 1) * 256] for i, v in enumerate(mask) if v)
        if sha(valid) != case["valid_payload_sha256"]:
            raise Mismatch("payload: decoded bytes differ from the transmitted blocks")
        outcome.update(mask=ordered, valid_payload_sha256=sha(valid))
    # A failed decode has no mask or payload, but its metrics are evidence too and are held to
    # the same declared values: a binding must not report a measurement the decoder never made.
    metrics, failure = {}, None
    for field in METRICS:
        target, tolerance, observed = case["metrics"][field]["value"], case["metrics"][field]["tolerance"], record[field]
        if isinstance(target, str):  # The decoder reports "not evaluated" as a non-finite value.
            delta = 0.0 if plain(observed) == target else math.inf
        else:
            delta = abs(observed - target)
        passed = delta <= tolerance  # Also false when the difference is not a number.
        metrics[field] = dict(observed=plain(observed), expected=target, delta=plain(delta),
                              tolerance=tolerance, passed=passed)
        if not passed and failure is None:
            failure = f"{field}: expected {target} within {tolerance}, observed {plain(observed)}"
    outcome["metrics"] = metrics
    if failure:
        raise Mismatch(failure, outcome)  # The row is kept, with the failed comparison in it.
    return outcome


def same_decision(first, second):
    """Whether two records agree on everything except floating-point metrics."""
    return all(first.get(k) == second.get(k) for k in EXACT + ("mask", "payload"))


def mutate(packet, field, case):
    """Deliberately change one field of a record, for the negative controls."""
    if case.get("status", 0) == INVALID_ARGUMENT or ("mask" not in case and field in ("payload", "mask")):
        raise ValueError(f"{case['name']} has no {field} to change")
    data = bytearray(packet)
    offsets = dict(identity=4, blocks_ok=52, payload_required=68, logical_samples=84, evm_rms=100)
    if field == "payload" and "1" not in case["mask"]:
        raise ValueError(f"{case['name']} has no valid block, so there is no payload byte to change")
    if field == "payload":
        data[HEADER.size + len(case["mask"]) + 256 * case["mask"].index("1")] ^= 1
    elif field == "mask":
        data[HEADER.size] ^= 1
    elif field == "evm_rms":
        value = struct.unpack_from("<d", data, offsets[field])[0] + 4 * case["metrics"][field]["tolerance"] + 1e-6
        struct.pack_into("<d", data, offsets[field], value)
    elif field in offsets:
        data[offsets[field]] ^= 1
    else:
        raise ValueError(f"no mutation defined for {field}")
    return bytes(data)


def validate_report(report):
    """The report's own shape, checked before it is written. Version: REPORT_SCHEMA."""
    required = {"schema": str, "status": str, "command": str, "host": str, "arch": str, "results": list}
    for key, kind in required.items():
        if not isinstance(report.get(key), kind):
            raise ValueError(f"report: {key} is missing or not a {kind.__name__}")
    if report["status"] == "passed":
        for key in ("revision", "manifest_sha256", "tier", "toolchains"):
            if key not in report:
                raise ValueError(f"report: a passing report needs {key}")
    for row in report["results"]:
        if not {"binding", "backend", "fixture"} <= row.keys():
            raise ValueError("report: a result lacks its binding, backend or fixture")
        for metric in row.get("metrics", {}).values():
            if metric.keys() != {"observed", "expected", "delta", "tolerance", "passed"}:
                raise ValueError("report: a metric comparison is incomplete")
        decoded = row.get("status") == 0 and report["status"] == "passed"
        if decoded and not set(EXACT) | {"mask", "valid_payload_sha256", "metrics"} <= row.keys():
            raise ValueError("report: a decoded result lacks an observed field")
        failed = row.get("status") == DECODE_FAILURE and report["status"] == "passed"
        if failed and not set(EXACT) | {"metrics"} <= row.keys():
            raise ValueError("report: a failed decode lacks its observed evidence")


REPORT_SCHEMA = "cyrinx-batch-replay-report/2"
IDENTITY_FIELDS = {"name", "pcm_sha256"}  # and exactly one of PROFILE_FIELDS
PROFILE_FIELDS = {"profile", "registered_profile"}
FAILURE_FIELDS = {"blocks", "receiver", "reason", "clipping", "nonfinite", "metrics"}
DECODED_FIELDS = {"mask", "receiver", "reason", "valid_payload_sha256", "clipping", "nonfinite", "metrics"}
FILE_FIELDS = {"path"}, {"secondary_path", "dropout", "gain", "nonfinite_at", "truncate", "delay", "status"}
RECORDING_FIELDS = {"archive", "source_sha256", "start", "samples"}, {"member", "research", "channels"}
RESEARCH_PROFILE = 2  # The control geometry is the only one the research lane decodes.


def validate_case(case, profile_count, registered=()):
    """Refuse any case this runner would not apply in full.

    `profile_count` is the number of test geometries the list describes and `registered` the
    registered profile IDs it describes.

    A field it ignored would let a run pass against a different input or decoder than the list
    asked for, so the set of fields is closed: one source, and only the options that source reads.
    """
    name = case["name"]
    sources = [fields for fields in (FILE_FIELDS, RECORDING_FIELDS) if fields[0] & case.keys()]
    if len(sources) != 1:
        raise ValueError(f"{name}: name exactly one of path or archive")
    required, optional = sources[0]
    # A case the decoder must reject carries the status alone; any other carries the full result.
    rejected = case.get("status", 0) != 0
    if type(case.get("status", 0)) is not int:
        raise ValueError(f"{name}: status is a whole number")
    failed = case.get("status", 0) == DECODE_FAILURE
    if rejected and not failed and case["status"] != INVALID_ARGUMENT:
        raise ValueError(f"{name}: status is {INVALID_ARGUMENT} for a refused input or {DECODE_FAILURE} for a "
                         "failed decode")
    # A refused input writes no result, so its case is the status alone. A failed decode writes
    # evidence, so its case names that evidence and every binding must report it.
    if len(PROFILE_FIELDS & case.keys()) != 1:
        raise ValueError(f"{name}: name exactly one of profile or registered_profile")
    required = (required | IDENTITY_FIELDS | (PROFILE_FIELDS & case.keys())
                | (FAILURE_FIELDS if failed else set() if rejected else DECODED_FIELDS))
    if not required <= case.keys() <= required | optional:
        odd = sorted((required - case.keys()) | (case.keys() - required - optional))
        raise ValueError(f"{name}: missing or unsupported fields {', '.join(odd)}")
    profile = case.get("profile")
    if "profile" in case and (type(profile) is not int or not 0 <= profile < profile_count):
        raise ValueError(f"{name}: unknown profile {profile!r}")
    listed = case.get("registered_profile")
    if "registered_profile" in case and (type(listed) is not int or listed not in registered):
        raise ValueError(f"{name}: the list does not describe registered profile {listed!r}")
    if not rejected:
        mask = case["mask"]
        if not isinstance(mask, str) or not mask or set(mask) - {"0", "1"}:
            raise ValueError(f"{name}: the mask is a string of 0 and 1")
        if any(type(case[key]) is not int or case[key] < 0 for key in ("clipping", "nonfinite")):
            raise ValueError(f"{name}: clipping and nonfinite are counts")
    if not rejected or failed:
        metrics = case["metrics"]
        if (not isinstance(metrics, dict) or metrics.keys() != set(METRICS) or not all(
                isinstance(m, dict) and m.keys() == {"value", "tolerance"}
                and (m["value"] in ("inf", "-inf", "nan") if isinstance(m["value"], str)
                     else type(m["value"]) in (int, float) and math.isfinite(m["value"]))
                and type(m["tolerance"]) in (int, float) and math.isfinite(m["tolerance"]) and m["tolerance"] >= 0
                for m in metrics.values())):
            raise ValueError(f"{name}: metrics needs a value and a tolerance for each of {', '.join(METRICS)}")
    if failed and any(type(case[key]) is not int or case[key] < 0 for key in FAILURE_FIELDS - {"metrics"}):
        raise ValueError(f"{name}: a failed decode's evidence fields are counts and codes")
    if failed and case["blocks"] < 1:
        raise ValueError(f"{name}: blocks is the profile's block count")
    transforms = {"gain", "nonfinite_at", "truncate", "delay"} & case.keys()
    if transforms and "secondary_path" in case:
        raise ValueError(f"{name}: {', '.join(sorted(transforms))} apply to one-channel inputs only")
    if "gain" in case and (type(case["gain"]) not in (int, float) or not 0 < case["gain"] < 1e6):
        raise ValueError(f"{name}: gain is a positive number")
    if any(key in case and (type(case[key]) is not int or case[key] < 0)
           for key in ("nonfinite_at", "truncate", "delay")):
        raise ValueError(f"{name}: nonfinite_at, truncate and delay are sample counts")
    dropout = case.get("dropout")
    if dropout is not None and "secondary_path" in case:
        # The transform zeroes single-channel samples; applied to interleaved audio it would mute
        # one microphone instead of a span of time.
        raise ValueError(f"{name}: dropout is applied to one-channel inputs only")
    if dropout is not None and (not isinstance(dropout, dict) or dropout.keys() != {"period", "width"}
                                or not all(type(v) is int for v in dropout.values())
                                or not 0 < dropout["width"] <= dropout["period"]):
        raise ValueError(f"{name}: dropout needs whole-number period and width, with width within the period")
    if "channels" in case and (type(case["channels"]) is not int or case["channels"] != 2
                               or not case["archive"].endswith(".pcm")):
        # One channel is the default; two apply only to a raw two-channel recording.
        raise ValueError(f"{name}: channels is the integer 2, for a .pcm recording only")
    if "member" in case and case["archive"].endswith(".pcm"):
        # A raw recording has no arrays to choose from; a member there would be silently ignored.
        raise ValueError(f"{name}: member applies to an .npz archive, not a .pcm recording")
    research = case.get("research")
    if research is not None and (profile != RESEARCH_PROFILE or not isinstance(research, dict)
                                 or research.keys() != {"mask", "valid_payload_sha256"}):
        raise ValueError(f"{name}: a research expectation needs profile {RESEARCH_PROFILE}, a mask and a hash")


def research_outcome(case, mask, payload):
    """What the research decoder returned, and whether it differs from what the list names."""
    ordered = "".join(str(v) for v in mask)
    valid = b"".join(payload[i * 256:(i + 1) * 256] for i, v in enumerate(mask) if v)
    unexpected = (ordered != case["research"]["mask"] or len(payload) != 256 * len(mask)
                  or sha(valid) != case["research"]["valid_payload_sha256"])
    return dict(mask=ordered, valid_payload_sha256=sha(valid)), unexpected


def retained_research(build, cases, windows, rows, observe):
    import numpy as np

    library = build / "research.dylib"
    run(["bash", ROOT / "scratch/garage/build_clock_dylib.sh", library])
    # clib reads its library path at import, so both variables are set first. A checkout
    # with no locally built scratch/hw20k library then uses this build as well.
    os.environ["CYRINX_CLOCK_CODEC_PATH"] = str(library)
    os.environ["CYRINX_BULK_CODEC_PATH"] = str(library)
    sys.path.insert(0, str(ROOT / "scratch/garage"))
    import clock_offset
    import clib

    if Path(clib.loaded_library_path()).resolve() != library.resolve():
        raise ValueError("research lane loaded a codec other than the one it built")
    clock_offset.set_pilot_fit(clock_offset.FIT_COHERENT)
    cfg = clib.make_cfg(f_lo=300, f_hi=11000, bits_per_bin=2, rate="1/2", nfft=16384, cp=8192, n_sym=3)
    for case in cases:
        if "research" in case:
            samples = np.fromfile(windows[case["name"]], dtype="<f4")
            decoded = clock_offset.decode(cfg, samples)
            if decoded is None:
                raise ValueError(f"research decoder failed on {case['name']}")
            actual, unexpected = research_outcome(case, bytes(decoded["block_valid"]), decoded["payload"])
            if unexpected and not observe:
                raise ValueError(f"research decoder: unexpected result on {case['name']}")
            rows.append(dict(fixture=case["name"], binding="research C via ctypes", backend="KISS", **actual))


def validate_manifest(manifest):
    """Reject a damaged list whole, before any entry is set aside or run.

    Every runner that reads the list calls this, so none accepts a list another refuses.
    """
    if manifest["version"] != 1:
        raise ValueError("unsupported replay manifest")
    frames = manifest.get("frame_samples")
    if (not isinstance(frames, list) or len(frames) != len(manifest["profile_identities"])
            or not all(type(n) is int and n > 0 for n in frames)):
        raise ValueError("the list needs frame_samples, one whole number per profile")
    # Registered profiles a case may name, by ID: the identity and frame length each must report.
    listed = manifest.get("registered_profiles", {})
    if not isinstance(listed, dict) or not all(
            key.isdecimal() and str(int(key)) == key and isinstance(entry, dict)
            and entry.keys() == {"identity", "frame_samples"} and isinstance(entry["identity"], str)
            and len(entry["identity"]) == 64 and not set(entry["identity"]) - set("0123456789abcdef")
            and type(entry["frame_samples"]) is int and entry["frame_samples"] > 0
            for key, entry in listed.items()):
        raise ValueError("registered_profiles maps a registered ID to its identity and frame_samples")
    names = [case.get("name") for case in manifest["cases"]]
    if not all(isinstance(name, str) and name for name in names) or len(set(names)) != len(names):
        raise ValueError("every replay case needs its own name")
    for case in manifest["cases"]:
        validate_case(case, len(manifest["profile_identities"]), {int(key) for key in listed})


def execute(args, report):
    if sys.byteorder != "little":
        raise ValueError("replay adapters require a little-endian host")
    if args.mutate is not None and ":" not in args.mutate:
        raise ValueError("--mutate names a record and a field as BACKEND/BINDING/FIXTURE:FIELD")
    if args.observe and args.mutate is not None:
        raise ValueError("--mutate changes a record and --observe records it as seen; use one at a time")
    manifest = json.loads(args.manifest.read_bytes())
    validate_manifest(manifest)
    cases = [case for case in manifest["cases"] if not args.digital_only or "archive" not in case]
    skipped = [case["name"] for case in manifest["cases"] if case not in cases]
    if skipped:
        # Said aloud, so a digital run is never read as covering the recordings.
        print(f"--digital-only: skipping {len(skipped)} retained recordings not in the checkout: "
              + ", ".join(skipped), flush=True)
        report["skipped"] = {"reason": "--digital-only: recording not in the checkout", "fixtures": skipped}
    # The tier names the evidence this run reads, whichever flags selected it.
    report["tier"] = "retained" if any("archive" in case for case in cases) else "digital"
    if not cases:
        raise ValueError("empty replay selection")
    kotlin = os.environ.get("KOTLINC") or shutil.which("kotlinc") or (
        "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc")
    java = os.environ.get("JAVA_HOME")
    if not java:
        java = (run(["/usr/libexec/java_home"]).decode().strip() if sys.platform == "darwin"
                else Path(shutil.which("javac")).resolve().parents[1])
    java_home = Path(java)
    report["toolchains"] = {}
    for name, command in {"C": ["clang", "--version"], "Swift": ["swiftc", "--version"],
                          "Kotlin": [kotlin, "-version"], "JVM": [java_home / "bin/java", "-version"]}.items():
        report["toolchains"][name] = subprocess.check_output(
            command, stderr=subprocess.STDOUT, text=True).strip()
    with tempfile.TemporaryDirectory(prefix="cyrinx-replay-") as tmp:
        build = Path(tmp)
        windows, expected = {}, {}
        for index, case in enumerate(cases):
            # Staged by position: names that differ only in case would share a file on macOS.
            path = build / f"input-{index:03d}.f32"
            pcm = fixture_bytes(case, args.archive)
            path.write_bytes(pcm)
            windows[case["name"]] = path
            expected[case["name"]] = expectation(case, manifest, pcm)
        jar = build / "adapter.jar"
        run([kotlin, ADAPTERS / "Replay.kt", "-include-runtime", "-d", jar])
        kiss_reference = {}

        mutated = []

        def judge(backend, binding, case, packet, reference=None):
            """Compare one binding's record with the list, then with direct C on the same backend."""
            label = f"{backend}/{binding}/{case['name']}"
            report["checking"] = label
            row = {"binding": binding, "backend": backend, "fixture": case["name"]}
            if args.mutate is not None and args.mutate.rsplit(":", 1)[0] == label:
                packet = mutate(packet, args.mutate.rsplit(":", 1)[1], case)
                mutated.append(label)
            try:
                record = parse(packet)
                if args.observe:
                    outcome = {k: plain(v) for k, v in record.items() if k not in ("payload", "mask")}
                    if record["status"] == 0:
                        outcome["mask"] = "".join(str(v) for v in record["mask"])
                        outcome["valid_payload_sha256"] = sha(b"".join(
                            record["payload"][i * 256:(i + 1) * 256] for i, v in enumerate(record["mask"]) if v))
                else:
                    outcome = compare(case, expected[case["name"]], record)
                    if reference is not None and not same_decision(record, parse(reference)):
                        raise Mismatch("record: differs from the direct C output")
            except Mismatch as error:
                if error.outcome:
                    report["results"].append({**error.outcome, **row, "status": record["status"]})
                raise ValueError(f"{label}: {error}") from error
            except ValueError as error:
                raise ValueError(f"{label}: {error}") from error
            report["results"].append({**outcome, **row, "status": record["status"]})
            return packet

        for backend in (["KISS", "Accelerate"] if sys.platform == "darwin" else ["KISS"]):
            lane = build / backend
            lane.mkdir()
            probes = compile_probes(lane, backend, java_home, jar)
            if run([*probes["Kotlin/JNI"], "registry"]) != b"registry OK":
                raise ValueError(f"{backend}: JNI registry round trip failed")
            report.setdefault("jni_registry", []).append(backend)
            # A profile argument that names nothing must stop the probe. One that fell back to
            # some other profile would produce a result from a decoder the case never asked for.
            for name, cmd in probes.items():
                for argument in UNKNOWN_PROFILES:
                    report["checking"] = f"{backend}/{name}/profile argument {argument}"
                    refused = subprocess.run([str(arg) for arg in (*cmd, argument, windows[cases[0]["name"]], 1)],
                                             capture_output=True)
                    if refused.returncode == 0:
                        raise ValueError(f"{backend}/{name}: accepted the profile argument {argument!r}")
            report.setdefault("unknown_profiles_refused", []).append(backend)
            for case in cases:
                reference = None
                for name, cmd in probes.items():
                    # Named before the probe runs, so a crash or a sanitizer report is attributed.
                    report["checking"] = f"{backend}/{name}/{case['name']}"
                    packet = run([*cmd, probe_profile(case), windows[case["name"]],
                                  channel_count(case)])
                    packet = judge(backend, name, case, packet, reference)
                    # Bindings share one C build, so their records are identical to the byte. The
                    # sanitized probe is a separate build and is held to the tolerances instead.
                    if reference is not None and name != SANITIZED and packet != reference and not args.observe:
                        raise ValueError(f"{backend}/{name}/{case['name']}: record: differs from direct C")
                    if reference is None:
                        reference = packet
                        if backend == "KISS":
                            kiss_reference[case["name"]] = packet
        if args.android:
            import android_batch_replay as android

            dex, library, ndk = android.build(build, ADAPTERS, jar)
            report["toolchains"]["Android NDK"] = ndk
            for serial in args.android:
                android.replay(serial, dex, library, cases, windows, kiss_reference, report, judge,
                               probe_profile)
        if any("research" in case for case in cases):
            report["checking"] = "research control frames"
            retained_research(build, cases, windows, report["results"], args.observe)
        # 3. A negative control that names no record this run produced has tested nothing.
        if args.mutate is not None and not mutated:
            raise ValueError(f"--mutate {args.mutate}: no record matched, so nothing was changed")
    report.pop("checking", None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, default=MANIFEST)
    # The same default as scratch/garage/retain.py, so a linked worktree finds the recordings.
    parser.add_argument("--archive", type=Path, help="retained recordings; default $CYRINX_GARAGE_ARTIFACTS "
                        "or ~/dev/cyrinx-artifacts/garage",
                        default=Path(os.environ.get("CYRINX_GARAGE_ARTIFACTS")
                                     or Path.home() / "dev/cyrinx-artifacts/garage"))
    parser.add_argument("--android", action="append", metavar="SERIAL", help="also run on this USB arm64 Android device")
    parser.add_argument("--digital-only", action="store_true", help="only run fixtures available in a checkout")
    parser.add_argument("--report", type=Path, default=ROOT / "artifacts/conformance/november-batch.json")
    parser.add_argument("--mutate", metavar="BACKEND/BINDING/FIXTURE:FIELD",
                        help="negative control: change one field of one record before it is compared")
    parser.add_argument("--observe", action="store_true",
                        help="record what each binding reports without comparing; for regenerating a list")
    args = parser.parse_args()
    # Everything that can fail runs inside the try, so a failure replaces an earlier passing report.
    report = {"schema": REPORT_SCHEMA, "status": "failed", "command": shlex.join(sys.argv),
              "host": platform.platform(), "arch": platform.machine(), "results": []}
    try:
        report["revision"] = run(["git", "-C", ROOT, "rev-parse", "HEAD"]).decode().strip()
        report["worktree_dirty"] = bool(run(["git", "-C", ROOT, "status", "--porcelain"]))
        report["manifest_sha256"] = sha(args.manifest.read_bytes())
        args.archive = args.archive.expanduser()
        execute(args, report)
        report["status"] = "observed" if args.observe else "passed"
        validate_report(report)
    except Exception as error:
        report["status"] = "failed"  # Including a report its own schema check rejected.
        report["error"] = str(error)
        raise
    finally:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2) + "\n")
        print(f"{report['status']}: {len(report['results'])} results in {args.report}")


if __name__ == "__main__":
    main()
