"""Compare the C batch ABI, Swift C interop and Kotlin/JNI on fixed PCM windows."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ADAPTERS = ROOT / "Tests/BatchReplay"
BINDING = ROOT / "Tests/BatchJNI"  # the test JNI binding (C3-07)
CORE = ROOT / "Sources/CCyrinx"
FIXTURES = ROOT / "Tests/Fixtures/conformance"
MANIFEST = FIXTURES / "november-batch.json"
SCHEMA = FIXTURES / "report.schema.json"
# The committed result of the digital replay on macOS arm64, which a clean checkout must reproduce.
CORPUS = FIXTURES / "digital-corpus.json"
CORPUS_SCHEMA = "cyrinx-batch-replay-corpus/1"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def run(args):
    return subprocess.run([str(arg) for arg in args], check=True, stdout=subprocess.PIPE).stdout


def fft_backends(platform=None):
    """The FFT backends this host builds the C core with: Accelerate exists only on Apple."""
    platform = sys.platform if platform is None else platform
    return ["KISS", "Accelerate"] if platform == "darwin" else ["KISS"]


def compile_probes(build, backend, java_home, jar):
    apple = sys.platform == "darwin"
    suffix = ".dylib" if apple else ".so"
    shared = "-dynamiclib" if apple else "-shared"
    library = build / ("libbatch" + suffix)
    includes = ["-I", CORE / "include", "-I", CORE / "kissfft"]
    sources = [CORE / name for name in (
        "cyrinx_batch.c", "cyrinx_profiles.c", "cyrinx_sha256.c", "cyrinx_bulk.c", "cyrinx_bulk_combine.c",
        "cyrinx_bulk_echo.c", "cyrinx_fft.c", "kissfft/kiss_fft.c", "kissfft/kiss_fftr.c",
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
    # One JNI library for both Kotlin surfaces: the replay probe and the test binding.
    jni = build / ("libreplay" + suffix)
    run(["clang", "-std=c11", shared, "-fPIC", *includes, "-I", ADAPTERS, "-I", java_home / "include",
         "-I", java_home / "include" / ("darwin" if apple else "linux"),
         ADAPTERS / "jni.c", BINDING / "binding.c", *link, "-o", jni])
    jvm = [java_home / "bin/java", "-Xcheck:jni", "-cp", jar]
    probes = {"C": [direct], "Swift": [swift], "Kotlin/JNI": [*jvm, "Replay", jni],
              BINDING_LANE: [*jvm, "cyrinx.batch.BindingReplay", jni]}
    if backend == "KISS":
        # The same C sources and probe, instrumented. Any report from either sanitizer ends the
        # process with a failure, which fails the run.
        checked = build / "direct-sanitized"
        run(["clang", "-std=c11", "-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
             "-Dkiss_fft_scalar=double", *includes, ADAPTERS / "direct.c", *sources, "-lm", "-o", checked])
        probes[SANITIZED] = [checked]
    return probes


def read_file_samples(case, key):
    """A checkout file as float32 bytes. A 16-bit file is scaled by 1/32768, as a recorder's is."""
    data = (ROOT / case[key]).read_bytes()
    if case.get("pcm_format") == "s16le":
        from array import array

        return array("f", (value / 32768.0 for value in array("h", data))).tobytes()
    return data


def fixture_bytes(case, archive):
    if "path" in case:
        pcm = read_file_samples(case, "path")
        if "secondary_path" in case:
            from array import array

            primary = array("f", pcm)
            secondary = array("f", read_file_samples(case, "secondary_path"))
            aligned = min(len(primary), len(secondary))
            if case.get("layout") == "planar":
                # One channel after the other: the probes split the file in half.
                pcm = (primary[:aligned] + secondary[:aligned]).tobytes()
            else:
                stereo = array("f", [0]) * (aligned * 2)
                stereo[::2], stereo[1::2] = primary[:aligned], secondary[:aligned]
                # An interleaved capture that stops partway through a sample pair, as a recorder
                # cut off mid-buffer would leave it.
                pcm = (stereo + array("f", [0]) * case.get("tail_samples", 0)).tobytes()
        if "dropout" in case:
            pcm = bytearray(pcm)
            period, width = case["dropout"]["period"], case["dropout"]["width"]
            for start in range(0, len(pcm), 4 * period):
                end = min(start + 4 * width, len(pcm))
                pcm[start:end] = bytes(end - start)
        if {"gain", "nonfinite_at", "truncate", "delay", "splice"} & case.keys():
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
            if "splice" in case:
                # A discontinuity: a span of samples is missing, so time jumps forward at one point,
                # as when a recorder drops a buffer. The batch input has no way to say so.
                at, drop = case["splice"]["at"], case["splice"]["drop"]
                if not 0 < at < at + drop < len(samples):
                    raise ValueError(f"{case['name']}: splice must remove samples inside the "
                                     f"{len(samples)}-sample capture")
                samples = samples[:at] + samples[at + drop:]
            kept = case.get("truncate", len(samples))
            if not 0 < kept <= len(samples) or ("truncate" in case and kept == len(samples)):
                raise ValueError(f"{case['name']}: truncate must shorten the {len(samples)}-sample capture, not empty it")
            if "nonfinite_at" in case and not 0 <= case["nonfinite_at"] < kept:
                raise ValueError(f"{case['name']}: nonfinite_at must fall inside the {kept} samples that are kept")
            if "splice" in case and not case["splice"]["at"] < kept:
                raise ValueError(f"{case['name']}: the splice must fall inside the {kept} samples that are kept")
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
# Binding families a case may name. Direct C owns the result and is never set aside.
BINDING_LANE = "Kotlin binding"  # the test JNI binding, used only through its public surface
BINDINGS = ("C", "Swift", "Kotlin/JNI", BINDING_LANE, SANITIZED)
HEADER = struct.Struct("<i32s8I4Q3d")  # Tests/BatchReplay/Packet.h
EXACT = ("status", "identity", "profile_id", "receiver", "reason", "blocks_total", "blocks_ok",
         "validity_required", "clipping", "nonfinite", "payload_required", "frame_samples",
         "logical_samples", "payload_bytes")
FIXTURE_ID_BASE = 0xF000  # Tests/BatchReplay/Profiles.h
# Profile arguments no probe may accept: an ID that is not a number, an unknown test geometry,
# and text that is not a key. A well-formed ID that is not registered is a case of its own.
UNKNOWN_PROFILES = ("registered:", "registered:8x", "registered:4294967296", "99", "seven")
INVALID_ARGUMENT = -1  # CYRINX_STATUS_ERR_INVALID_ARGUMENT
BUFFER_TOO_SMALL = -3  # CYRINX_STATUS_ERR_BUFFER_TOO_SMALL
DECODE_FAILURE = -10  # CYRINX_STATUS_ERR_DECODE
NOT_FOUND = -11  # CYRINX_STATUS_ERR_NOT_FOUND
METRICS = ("evm_rms", "primary_holdout_pilot_rms", "mrc_holdout_pilot_rms")
# Faults a probe applies to its own call (Tests/BatchReplay/Profiles.h), and the status each must
# produce in every binding that can express it.
FAULTS = {"stale-hash": INVALID_ARGUMENT, "wrong-abi": INVALID_ARGUMENT, "undersized-prefix": INVALID_ARGUMENT,
          "short-capacity": BUFFER_TOO_SMALL}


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


def channel_count(case):
    """Channels interleaved in a case's capture: a second microphone file, or a recording's two."""
    return 2 if "secondary_path" in case else case.get("channels", 1)


def probe_layout(case):
    """The channel layout argument: 1 (mono), 2 (interleaved) or planar."""
    if "secondary_path" not in case:
        return str(case.get("channels", 1))
    return "planar" if case.get("layout") == "planar" else "2"


def probe_args(case, path):
    """Everything a probe is told about one case, after its command."""
    return [probe_profile(case), path, probe_layout(case), *([case["fault"]] if "fault" in case else [])]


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


def nothing_written(status):
    """The record of a call refused before it wrote anything: the status, and every field zero."""
    return dict(dict.fromkeys(EXACT, 0), status=status, identity="00" * 32, **dict.fromkeys(METRICS, 0.0))


def expectation(case, manifest, pcm):
    """What every binding must report for this case, from the list and the input itself."""
    channels = channel_count(case)
    # Interleaved channels are aligned to the shorter, so an odd tail sample is never decoded.
    logical = len(pcm) // 4 // channels
    status = case.get("status", 0)
    if status == DECODE_FAILURE:
        # The decoder gave up after reading the capture. It still reports which profile it was
        # given, what that profile needs, how much it read and what it saw, with nothing produced.
        blocks = case["blocks"]
        return dict(status=DECODE_FAILURE, **profile_facts(case, manifest), receiver=case["receiver"],
                    reason=case["reason"], blocks_total=blocks, blocks_ok=0, validity_required=blocks,
                    clipping=case["clipping"], nonfinite=case["nonfinite"], payload_required=256 * blocks,
                    logical_samples=logical, payload_bytes=0)
    if status == BUFFER_TOO_SMALL:
        # The capacity query: what the caller must allocate, and nothing decoded or measured.
        blocks = case["blocks"]
        return dict(nothing_written(BUFFER_TOO_SMALL), **profile_facts(case, manifest), blocks_total=blocks,
                    validity_required=blocks, payload_required=256 * blocks, logical_samples=logical)
    if status:
        return nothing_written(status)
    mask = case["mask"]
    return dict(status=0, **profile_facts(case, manifest), receiver=case["receiver"],
                reason=case["reason"], blocks_total=len(mask), blocks_ok=mask.count("1"),
                validity_required=len(mask), clipping=case["clipping"], nonfinite=case["nonfinite"],
                payload_required=256 * len(mask), logical_samples=logical,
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
            raise Mismatch(f"{field}: expected {plain(value)}, observed {plain(record[field])}")
    outcome = {field: record[field] for field in EXACT if field != "status"}
    if expected["status"] not in (0, DECODE_FAILURE):
        # Every field, metrics included, was held to an exact value above.
        return dict(outcome, **{field: plain(record[field]) for field in METRICS})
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


OFFSETS = dict(status=0, identity=4, blocks_ok=52, payload_required=68, logical_samples=84, evm_rms=100)


def mutate(packet, field, case):
    """Deliberately change one field of a record, for the negative controls."""
    if "mask" not in case and field in ("payload", "mask"):
        raise ValueError(f"{case['name']} has no {field} to change")
    if field == "status" and case.get("status", 0) in (0, DECODE_FAILURE):
        # A changed status on a record that carries a result would be refused as malformed, not
        # named as a status that differs.
        raise ValueError(f"{case['name']}: change the status of a refused call only")
    data = bytearray(packet)
    if field == "payload" and "1" not in case["mask"]:
        raise ValueError(f"{case['name']} has no valid block, so there is no payload byte to change")
    if field == "payload":
        data[HEADER.size + len(case["mask"]) + 256 * case["mask"].index("1")] ^= 1
    elif field == "mask":
        data[HEADER.size] ^= 1
    elif field == "evm_rms":
        tolerance = case["metrics"][field]["tolerance"] if "metrics" in case else 0
        value = struct.unpack_from("<d", data, OFFSETS[field])[0] + 4 * tolerance + 1e-6
        struct.pack_into("<d", data, OFFSETS[field], value)
    elif field in OFFSETS:
        data[OFFSETS[field]] ^= 1
    else:
        raise ValueError(f"no mutation defined for {field}")
    return bytes(data)


def validate_report(report):
    """The report's own shape, checked before it is written. Version: REPORT_SCHEMA.

    The structural rules are the checked-in JSON schema; the rules here are the ones a schema
    cannot say, such as which fields a passing report's decoded rows must carry.
    """
    schema = json.loads(SCHEMA.read_text())
    if schema["$id"] != REPORT_SCHEMA:
        raise ValueError(f"report: the checked-in schema is {schema['$id']}, the runner writes {REPORT_SCHEMA}")
    check_schema(schema, report)
    # A run that failed early may not have collected these; one that passed must say what it ran.
    if report["status"] == "passed":
        for key in ("revision", "manifest_sha256", "tier", "toolchains"):
            if key not in report:
                raise ValueError(f"report: a passing report needs {key}")
    for row in report["results"]:
        # Every passing row from a binding says what status it saw; only the evidence that status
        # calls for is then required, so a row without one would escape every check below.
        if report["status"] == "passed" and row["binding"] != RESEARCH_BINDING and "status" not in row:
            raise ValueError("report: a binding's result lacks its status")
        decoded = row.get("status") == 0 and report["status"] == "passed"
        if decoded and not set(EXACT) | {"mask", "valid_payload_sha256", "metrics"} <= row.keys():
            raise ValueError("report: a decoded result lacks an observed field")
        failed = row.get("status") == DECODE_FAILURE and report["status"] == "passed"
        if failed and not set(EXACT) | {"metrics"} <= row.keys():
            raise ValueError("report: a failed decode lacks its observed evidence")
        # A refused call is held to every field, so its row carries every field: a short buffer's
        # capacities are the evidence that it was negotiated, not merely refused. Research rows
        # carry no status and are not records of a binding.
        refused = "status" in row and row["status"] not in (0, DECODE_FAILURE) and report["status"] == "passed"
        if refused and not set(EXACT) | set(METRICS) <= row.keys():
            raise ValueError("report: a refused call lacks an observed field")


# The JSON Schema keywords the report schema may use. Any other keyword is refused rather than
# ignored, so the schema cannot ask for a check this validator does not make.
SCHEMA_KEYWORDS = {"$schema", "$id", "$defs", "$ref", "title", "description", "type", "properties", "required",
                   "additionalProperties", "items", "enum", "const", "pattern", "minimum", "anyOf"}
JSON_TYPES = {"object": dict, "array": list, "string": str, "boolean": bool, "null": type(None)}


def check_schema(schema, value, root=None, where="report"):
    """Validate `value` against a JSON Schema (draft 2020-12) restricted to SCHEMA_KEYWORDS."""
    root = root or schema
    unknown = schema.keys() - SCHEMA_KEYWORDS
    if unknown:
        raise ValueError(f"schema: unsupported keywords {sorted(unknown)} at {where}")
    if "$ref" in schema:
        name = schema["$ref"].removeprefix("#/$defs/")
        check_schema(root["$defs"][name], value, root, where)
    kinds = schema.get("type")
    if kinds is not None:
        kinds = [kinds] if isinstance(kinds, str) else kinds
        number = type(value) in (int, float)
        if not any((kind == "number" and number) or (kind == "integer" and type(value) is int)
                   or (kind in JSON_TYPES and type(value) is JSON_TYPES[kind]) for kind in kinds):
            raise ValueError(f"{where}: expected {' or '.join(kinds)}, found {type(value).__name__}")
    if "const" in schema and value != schema["const"]:
        raise ValueError(f"{where}: expected {schema['const']!r}")
    if "enum" in schema and value not in schema["enum"]:
        raise ValueError(f"{where}: {value!r} is not one of {schema['enum']}")
    if "pattern" in schema and not re.search(schema["pattern"], value):
        raise ValueError(f"{where}: {value!r} does not match {schema['pattern']}")
    if "minimum" in schema and value < schema["minimum"]:
        raise ValueError(f"{where}: {value} is below {schema['minimum']}")
    if "anyOf" in schema:
        errors = []
        for option in schema["anyOf"]:
            try:
                check_schema(option, value, root, where)
                break
            except ValueError as error:
                errors.append(str(error))
        else:
            raise ValueError(f"{where}: matches no allowed form ({'; '.join(errors)})")
    if isinstance(value, dict):
        for key in schema.get("required", ()):
            if key not in value:
                raise ValueError(f"{where}: {key} is missing")
        properties = schema.get("properties", {})
        extra = schema.get("additionalProperties", True)
        for key, item in value.items():
            if key in properties:
                check_schema(properties[key], item, root, f"{where}.{key}")
            elif extra is False:
                raise ValueError(f"{where}: {key} is not a field of this schema")
            elif isinstance(extra, dict):
                check_schema(extra, item, root, f"{where}.{key}")
    if isinstance(value, list) and "items" in schema:
        for index, item in enumerate(value):
            check_schema(schema["items"], item, root, f"{where}[{index}]")


REPORT_SCHEMA = "cyrinx-batch-replay-report/4"
MANIFEST_VERSION = 2
IDENTITY_FIELDS = {"name", "pcm_sha256", "origin"}  # and exactly one of PROFILE_FIELDS
PROFILE_FIELDS = {"profile", "registered_profile"}
FAILURE_FIELDS = {"blocks", "receiver", "reason", "clipping", "nonfinite", "metrics"}
DECODED_FIELDS = {"mask", "receiver", "reason", "valid_payload_sha256", "clipping", "nonfinite", "metrics"}
FILE_FIELDS = {"path", "generator"}, {"secondary_path", "dropout", "gain", "nonfinite_at", "truncate", "delay",
                                      "splice", "status", "layout", "tail_samples", "pcm_format", "fault", "blocks",
                                      "not_applicable"}
RECORDING_FIELDS = {"archive", "source_sha256", "start", "samples", "provenance"}, {"member", "research", "channels"}
RESEARCH_PROFILE = 2  # The control geometry is the only one the research lane decodes.
RESEARCH_BINDING = "research C via ctypes"  # Its rows are scored apart and carry no status.
# What a recording made by people and devices must say about itself (C3-08 gate specification,
# Corpus and provenance). The capture's hash is its source_sha256. A value that was never written
# down is the text "not recorded", and the report lists it.
PROVENANCE_FIELDS = {"acquisition_date", "devices", "os_build", "route", "sample_format", "sample_rate",
                     "channel_order", "gain_volume", "pose", "expected_scope", "custodian"}
NOT_RECORDED = "not recorded"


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
    status = case.get("status", 0)
    if type(status) is not int:
        raise ValueError(f"{name}: status is a whole number")
    if status not in (0, INVALID_ARGUMENT, BUFFER_TOO_SMALL, DECODE_FAILURE, NOT_FOUND):
        raise ValueError(f"{name}: status is {INVALID_ARGUMENT} for a refused input, {BUFFER_TOO_SMALL} for a "
                         f"short buffer, {DECODE_FAILURE} for a failed decode or {NOT_FOUND} for an unknown "
                         "profile")
    failed = status == DECODE_FAILURE
    # A refused call writes nothing, so its case is the status alone; a short buffer also names
    # the block count whose capacity it reports. A failed decode writes evidence, so its case
    # names that evidence and every binding must report it.
    if len(PROFILE_FIELDS & case.keys()) != 1:
        raise ValueError(f"{name}: name exactly one of profile or registered_profile")
    required = (required | IDENTITY_FIELDS | (PROFILE_FIELDS & case.keys())
                | (FAILURE_FIELDS if failed else {"blocks"} if status == BUFFER_TOO_SMALL
                   else DECODED_FIELDS if status == 0 else set()))
    allowed = required | (optional - ({"blocks"} if status != BUFFER_TOO_SMALL else set()))
    if not required <= case.keys() <= allowed:
        odd = sorted((required - case.keys()) | (case.keys() - allowed))
        raise ValueError(f"{name}: missing or unsupported fields {', '.join(odd)}")
    expected_origin = "generated" if "path" in case else "recorded"
    if case["origin"] != expected_origin:
        raise ValueError(f"{name}: a {'checkout file' if 'path' in case else 'recording'} is {expected_origin}")
    if "generator" in case and not (isinstance(case["generator"], str) and case["generator"]):
        raise ValueError(f"{name}: generator is the command that makes the input")
    provenance = case.get("provenance")
    if "provenance" in case and (not isinstance(provenance, dict) or provenance.keys() != PROVENANCE_FIELDS
                                   or not all(isinstance(v, str) and v for k, v in provenance.items()
                                              if k != "sample_rate")
                                   or not ((type(provenance["sample_rate"]) is int and provenance["sample_rate"] > 0)
                                           or provenance["sample_rate"] == NOT_RECORDED)):
        raise ValueError(f"{name}: provenance names each of {', '.join(sorted(PROVENANCE_FIELDS))}")
    profile = case.get("profile")
    if "profile" in case and (type(profile) is not int or not 0 <= profile < profile_count):
        raise ValueError(f"{name}: unknown profile {profile!r}")
    listed = case.get("registered_profile")
    if "registered_profile" in case and type(listed) is not int:
        raise ValueError(f"{name}: registered_profile is a whole number")
    if "registered_profile" in case and (listed in registered) == (status == NOT_FOUND):
        # An unknown profile must be one the list says nothing about; any other must be listed.
        raise ValueError(f"{name}: the list does not describe registered profile {listed!r}"
                         if status != NOT_FOUND else f"{name}: registered profile {listed!r} is listed, so it is known")
    if status == NOT_FOUND and "registered_profile" not in case:
        raise ValueError(f"{name}: an unknown profile is a registered ID")
    fault = case.get("fault")
    if fault is not None and FAULTS.get(fault) != status:
        raise ValueError(f"{name}: fault is one of {', '.join(FAULTS)}, with the status it must produce")
    if status == BUFFER_TOO_SMALL and fault != "short-capacity":
        raise ValueError(f"{name}: a short buffer is made by the short-capacity fault")
    if status == BUFFER_TOO_SMALL and (type(case["blocks"]) is not int or case["blocks"] < 1):
        raise ValueError(f"{name}: blocks is the profile's block count")
    skipped = case.get("not_applicable")
    if skipped is not None and (not isinstance(skipped, dict) or not skipped or "C" in skipped
                                or not skipped.keys() <= set(BINDINGS)
                                or not all(isinstance(v, str) and v for v in skipped.values())):
        raise ValueError(f"{name}: not_applicable gives a reason for each binding other than direct C it excludes")
    if status == 0:
        mask = case["mask"]
        if not isinstance(mask, str) or not mask or set(mask) - {"0", "1"}:
            raise ValueError(f"{name}: the mask is a string of 0 and 1")
        if any(type(case[key]) is not int or case[key] < 0 for key in ("clipping", "nonfinite")):
            raise ValueError(f"{name}: clipping and nonfinite are counts")
    if status == 0 or failed:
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
    transforms = {"gain", "nonfinite_at", "truncate", "delay", "splice"} & case.keys()
    if transforms and "secondary_path" in case:
        raise ValueError(f"{name}: {', '.join(sorted(transforms))} apply to one-channel inputs only")
    if ({"layout", "tail_samples"} & case.keys()) and "secondary_path" not in case:
        raise ValueError(f"{name}: layout and tail_samples describe two-channel inputs")
    if "layout" in case and case["layout"] != "planar":
        raise ValueError(f"{name}: layout is planar; two channels are interleaved otherwise")
    if "tail_samples" in case and (case.get("layout") == "planar" or type(case["tail_samples"]) is not int
                                   or case["tail_samples"] < 1 or case["tail_samples"] % 2 != 1):
        raise ValueError(f"{name}: tail_samples is an odd count after an interleaved capture")
    if "pcm_format" in case and case["pcm_format"] != "s16le":
        raise ValueError(f"{name}: pcm_format is s16le; a checkout file is float32 otherwise")
    if "gain" in case and (type(case["gain"]) not in (int, float) or not 0 < case["gain"] < 1e6):
        raise ValueError(f"{name}: gain is a positive number")
    if any(key in case and (type(case[key]) is not int or case[key] < 0)
           for key in ("nonfinite_at", "truncate", "delay")):
        raise ValueError(f"{name}: nonfinite_at, truncate and delay are sample counts")
    splice = case.get("splice")
    if splice is not None and (not isinstance(splice, dict) or splice.keys() != {"at", "drop"}
                               or not all(type(v) is int and v > 0 for v in splice.values())):
        raise ValueError(f"{name}: splice names whole-number at and drop")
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
                                 or research.keys() != {"mask", "valid_payload_sha256"}
                                 or "channels" in case or "secondary_path" in case):
        raise ValueError(f"{name}: a research expectation needs profile {RESEARCH_PROFILE}, "
                         "one channel, a mask and a hash")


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
            rows.append(dict(fixture=case["name"], binding=RESEARCH_BINDING, backend="KISS", **actual))


def validate_manifest(manifest):
    """Reject a damaged list whole, before any entry is set aside or run.

    Every runner that reads the list calls this, so none accepts a list another refuses.
    """
    if manifest["version"] != MANIFEST_VERSION:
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


def provenance_summary(cases):
    """For each recording, which provenance fields were never written down, wholly or in part (a
    field that records what is known says "not recorded" for the rest)."""
    return {case["name"]: sorted(key for key, value in case["provenance"].items()
                                 if isinstance(value, str) and NOT_RECORDED in value)
            for case in cases if "provenance" in case}


def canonical(row):
    """One result as the committed corpus holds it: what was observed, not what was expected."""
    kept = {key: row[key] for key in ("backend", "binding", "fixture", *EXACT, *METRICS, "mask",
                                       "valid_payload_sha256") if key in row}
    if "metrics" in row:
        kept.update({field: comparison["observed"] for field, comparison in row["metrics"].items()})
    return kept


def compare_corpus(path, report, manifest, cases):
    """Hold this run's results to the committed corpus: decisions exactly, metrics within tolerance."""
    corpus = json.loads(path.read_text())
    if corpus.get("schema") != CORPUS_SCHEMA:
        raise ValueError(f"corpus {path.name}: unsupported schema")
    if corpus["manifest_sha256"] != report["manifest_sha256"]:
        raise ValueError(f"corpus {path.name}: made from another replay list; regenerate it with --write-corpus")
    tolerances = {case["name"]: case.get("metrics", {}) for case in cases}
    observed = {(r["backend"], r["binding"], r["fixture"]): canonical(r) for r in report["results"]}
    committed = {(r["backend"], r["binding"], r["fixture"]): r for r in corpus["rows"]}
    # Two rows for one result would let the later one hide the earlier, on either side.
    if len(observed) != len(report["results"]) or len(committed) != len(corpus["rows"]):
        raise ValueError(f"corpus {path.name}: a backend, binding and fixture appears in more than one row")
    if observed.keys() != committed.keys():
        missing, extra = sorted(committed.keys() - observed.keys()), sorted(observed.keys() - committed.keys())
        raise ValueError(f"corpus {path.name}: results differ in kind; not run {missing[:3]}, not committed {extra[:3]}")
    for key, row in observed.items():
        if row.keys() != committed[key].keys():
            raise ValueError(f"corpus {path.name}: {'/'.join(key)}: fields differ; committed only "
                             f"{sorted(committed[key].keys() - row.keys())}, observed only "
                             f"{sorted(row.keys() - committed[key].keys())}")
        for field, value in committed[key].items():
            tolerance = tolerances[key[2]].get(field, {}).get("tolerance")
            # JSON tells true from 1 and false from 0, and so must this: a number is never a boolean.
            numeric = all(type(v) in (int, float) for v in (value, row.get(field)))
            if tolerance is not None and not isinstance(value, str):
                same = numeric and abs(row[field] - value) <= tolerance
            else:
                same = row.get(field) == value and type(row.get(field)) is type(value)
            if not same:
                raise ValueError(f"corpus {path.name}: {'/'.join(key)}: {field}: committed {value}, "
                                 f"observed {row.get(field)}")
    return len(observed)


def write_corpus(path, report):
    rows = sorted((canonical(r) for r in report["results"]), key=lambda r: (r["backend"], r["binding"], r["fixture"]))
    head = {"schema": CORPUS_SCHEMA, "manifest_sha256": report["manifest_sha256"],
            "note": "Observed by scripts/check-batch-replay.py --digital-only --write-corpus on macOS arm64. "
                    "Generated and digital inputs only; no recording is among them."}
    # One result per line, so a change to the corpus reads as a change to the results it touches.
    lines = ",\n".join("  " + json.dumps(row) for row in rows)
    path.write_text(json.dumps(head, indent=1)[:-2] + ',\n "rows": [\n' + lines + "\n ]\n}\n")


def execute(args, report, controls=()):
    """Build the probes once, run every case, then apply each negative control to the stored records.

    Returns, for each (label, field) control, the error its changed record raised, or None if the
    changed record passed; and the rows the failed comparison kept.
    """
    if sys.byteorder != "little":
        raise ValueError("replay adapters require a little-endian host")
    if args.mutate is not None and ":" not in args.mutate:
        raise ValueError("--mutate names a record and a field as BACKEND/BINDING/FIXTURE:FIELD")
    if args.observe and (args.mutate is not None or controls):
        raise ValueError("--mutate changes a record and --observe records it as seen; use one at a time")
    manifest = json.loads(args.manifest.read_bytes())
    validate_manifest(manifest)
    cases = [case for case in manifest["cases"] if not args.digital_only or "archive" not in case]
    skipped = [case["name"] for case in manifest["cases"] if case not in cases]
    if skipped:
        # Said aloud, so a digital run is never read as covering the recordings.
        print(f"--digital-only: skipping {len(skipped)} retained recordings not in the checkout: "
              + ", ".join(skipped), flush=True)
    # The tier names the evidence this run reads, whichever flags selected it.
    report["tier"] = "retained" if any("archive" in case for case in cases) else "digital"
    if not cases:
        raise ValueError("empty replay selection")
    report["provenance_not_recorded"] = {}  # of the recordings read so far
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
    report["not_applicable"] = []
    outcomes = {}
    with tempfile.TemporaryDirectory(prefix="cyrinx-replay-") as tmp:
        build = Path(tmp)
        windows, expected = {}, {}
        for index, case in enumerate(cases):
            # Staged by position: names that differ only in case would share a file on macOS.
            path = build / f"input-{index:03d}.f32"
            pcm = fixture_bytes(case, args.archive)
            report["provenance_not_recorded"].update(provenance_summary([case]))
            path.write_bytes(pcm)
            windows[case["name"]] = path
            expected[case["name"]] = expectation(case, manifest, pcm)
        jar = build / "adapter.jar"
        run([kotlin, ADAPTERS / "Replay.kt", *sorted(BINDING.glob("*.kt")), "-include-runtime", "-d", jar])
        kiss_reference = {}
        records = {}
        mutated = []

        def judge(backend, binding, case, packet, reference=None, results=None, change=None):
            """Compare one binding's record with the list, then with direct C on the same backend."""
            results = report["results"] if results is None else results
            label = f"{backend}/{binding}/{case['name']}"
            report["checking"] = label
            row = {"binding": binding, "backend": backend, "fixture": case["name"]}
            records.setdefault(label, (backend, binding, case, packet, reference))
            if change is None and args.mutate is not None and args.mutate.rsplit(":", 1)[0] == label:
                change = args.mutate.rsplit(":", 1)[1]
                mutated.append(label)
            if change is not None:
                packet = mutate(packet, change, case)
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
                    results.append({**error.outcome, **row, "status": record["status"]})
                raise ValueError(f"{label}: {error}") from error
            except ValueError as error:
                raise ValueError(f"{label}: {error}") from error
            results.append({**outcome, **row, "status": record["status"]})
            return packet

        for backend in fft_backends():
            lane = build / backend
            lane.mkdir()
            probes = compile_probes(lane, backend, java_home, jar)
            if run([*probes["Kotlin/JNI"], "registry"]) != b"registry OK":
                raise ValueError(f"{backend}: JNI registry round trip failed")
            report.setdefault("jni_registry", []).append(backend)
            # The test binding's own suite, on this backend's C build, with JNI checks on.
            report["checking"] = f"{backend}/{BINDING_LANE}/binding tests"
            tests = run([*probes[BINDING_LANE][:-2], "cyrinx.batch.BindingTests", probes[BINDING_LANE][-1]])
            if not tests.endswith(b"binding OK"):
                raise ValueError(f"{backend}: the JNI binding's tests did not finish")
            report.setdefault("jni_binding_tests", []).append(backend)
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
                    reason = case.get("not_applicable", {}).get(name)
                    if reason:
                        # Set aside by the checked-in list, with its reason, never silently.
                        report["not_applicable"].append(dict(backend=backend, binding=name, fixture=case["name"],
                                                             reason=reason))
                        continue
                    # Named before the probe runs, so a crash or a sanitizer report is attributed.
                    report["checking"] = f"{backend}/{name}/{case['name']}"
                    packet = run([*cmd, *probe_args(case, windows[case["name"]])])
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
                android.replay(serial, dex, library, cases, windows, kiss_reference, report, judge, probe_args)
        if any("research" in case for case in cases):
            report["checking"] = "research control frames"
            retained_research(build, cases, windows, report["results"], args.observe)
        # 3. A negative control that names no record this run produced has tested nothing.
        if args.mutate is not None and not mutated:
            raise ValueError(f"--mutate {args.mutate}: no record matched, so nothing was changed")
        if args.corpus is not None and not args.observe and args.mutate is None:
            report["checking"] = f"committed corpus {args.corpus.name}"
            report["corpus"] = dict(path=args.corpus.relative_to(ROOT).as_posix() if args.corpus.is_relative_to(ROOT)
                                    else str(args.corpus),
                                    rows=compare_corpus(args.corpus, report, manifest, cases))
        # Each control changes one stored record and judges it again: the probes ran once.
        for control in controls:
            label, field = control
            if label not in records:
                outcomes[control] = ("no record matched, so nothing was changed", [])
                continue
            backend, binding, case, packet, reference = records[label]
            kept = []
            try:
                judge(backend, binding, case, packet, reference, results=kept, change=field)
            except ValueError as error:
                outcomes[control] = (str(error), kept)
            else:
                outcomes[control] = (None, kept)
    report.pop("checking", None)
    return outcomes


def parser():
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("--manifest", type=Path, default=MANIFEST)
    # The same default as scratch/garage/retain.py, so a linked worktree finds the recordings.
    result.add_argument("--archive", type=Path, help="retained recordings; default $CYRINX_GARAGE_ARTIFACTS "
                        "or ~/dev/cyrinx-artifacts/garage",
                        default=Path(os.environ.get("CYRINX_GARAGE_ARTIFACTS")
                                     or Path.home() / "dev/cyrinx-artifacts/garage"))
    result.add_argument("--android", action="append", metavar="SERIAL", help="also run on this USB arm64 Android device")
    result.add_argument("--digital-only", action="store_true", help="only run fixtures available in a checkout")
    result.add_argument("--report", type=Path, default=ROOT / "artifacts/conformance/november-batch.json")
    result.add_argument("--mutate", metavar="BACKEND/BINDING/FIXTURE:FIELD",
                        help="negative control: change one field of one record before it is compared")
    result.add_argument("--observe", action="store_true",
                        help="record what each binding reports without comparing; for regenerating a list")
    result.add_argument("--corpus", type=Path,
                        help="committed results to reproduce; default the checked-in digital corpus for a "
                             "--digital-only run on macOS with no device lanes")
    result.add_argument("--write-corpus", type=Path, metavar="PATH",
                        help="after a passing --digital-only run, write its results as the committed corpus")
    return result


def run_replay(argv, controls=()):
    """Run the replay as the command line would, applying `controls` to the records it produced.

    Returns the report written and the control outcomes (see execute).
    """
    args = parser().parse_args(argv)
    # The committed corpus holds both backends' results, so it is compared where both are built.
    if args.corpus is None and args.digital_only and set(fft_backends()) == {"KISS", "Accelerate"} \
            and not args.android and args.write_corpus is None and args.manifest.resolve() == MANIFEST.resolve():
        args.corpus = CORPUS
    # Everything that can fail runs inside the try, so a failure replaces an earlier passing report.
    report = {"schema": REPORT_SCHEMA, "status": "failed", "command": shlex.join([sys.argv[0], *argv]),
              "host": platform.platform(), "arch": platform.machine(), "results": []}
    outcomes = {}
    try:
        report["revision"] = run(["git", "-C", ROOT, "rev-parse", "HEAD"]).decode().strip()
        report["worktree_dirty"] = bool(run(["git", "-C", ROOT, "status", "--porcelain"]))
        report["manifest_sha256"] = sha(args.manifest.read_bytes())
        args.archive = args.archive.expanduser()
        if args.write_corpus is not None and not (args.digital_only and not args.android and not args.observe):
            raise ValueError("--write-corpus records a plain --digital-only run")
        outcomes = execute(args, report, controls)
        report["status"] = "observed" if args.observe else "passed"
        validate_report(report)
        if args.write_corpus is not None:
            write_corpus(args.write_corpus, report)
    except Exception as error:
        report["status"] = "failed"  # Including a report its own schema check rejected.
        report["error"] = str(error)
        # A failed report is held to the schema too; a fault in it must not hide the first error.
        try:
            check_schema(json.loads(SCHEMA.read_text()), report)
        except ValueError as schema_error:
            report["error"] += f" (and the failed report does not match its schema: {schema_error})"
        raise
    finally:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2) + "\n")
        print(f"{report['status']}: {len(report['results'])} results in {args.report}")
    return report, outcomes


def main():
    run_replay(sys.argv[1:])


if __name__ == "__main__":
    main()
