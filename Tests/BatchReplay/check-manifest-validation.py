"""Prove that the replay runner refuses input lists it would not apply in full."""
import contextlib
import copy
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    root = Path(__file__).resolve().parents[2]
    spec = importlib.util.spec_from_file_location("batch_replay", root / "scripts/check-batch-replay.py")
    replay = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(replay)
    manifest = json.loads(replay.MANIFEST.read_text())
    profiles = len(manifest["profile_identities"])
    registered = {int(key) for key in manifest["registered_profiles"]}
    cases = {case["name"]: case for case in manifest["cases"]}
    for case in cases.values():
        replay.validate_case(case, profiles, registered)

    def changed(name, **fields):
        case = copy.deepcopy(cases[name])
        for key, value in fields.items():
            if value is None:
                del case[key]
            else:
                case[key] = value
        return case

    rejected = {
        "a file and a recording": changed("digital-qpsk", archive="not-a-recording.npz"),
        "no source": changed("digital-qpsk", path=None),
        "dropout on a recording": changed("pixel-desk-frame-2", dropout=cases["periodic-dropout"]["dropout"]),
        "second channel on a recording": changed("pixel-desk-frame-2", secondary_path="x.f32"),
        "two channels on a NumPy recording": changed("pixel-desk-frame-2", channels=2),
        "a channel count other than two": changed("desk-air-p12-pixel-record", channels=1),
        "a channel count that is not an integer": changed("desk-air-p12-pixel-record", channels=2.0),
        "an array member on a raw recording": changed("desk-air-p12-pixel-record", member="nonexistent"),
        "research on the desk profile": changed(
            "pixel-desk-frame-2", research=cases["pixel-behind-monitor-control"]["research"]),
        "research on a checkout file": changed(
            "digital-qpsk", research=cases["pixel-behind-monitor-control"]["research"]),
        "research on two channels": changed("pixel-behind-monitor-control", archive="x.pcm", channels=2),
        "unknown field": changed("digital-qpsk", loudness=2),
        "gain on two channels": changed("two-mic-recovery", gain=2),
        "truncation on a recording": changed("pixel-desk-frame-2", truncate=100),
        "rejection that also names a mask": changed("digital-qpsk", status=-1),
        "decode failure as a status-only case": changed("truncated-capture", status=-10),
        "decode failure that names a mask": changed("late-chirp", mask="1"),
        "decode failure with no block count": changed("late-chirp", blocks=None),
        "decode failure with no metrics": changed("late-chirp", metrics=None),
        "status the runner does not expect": changed("truncated-capture", status=-5),
        "decode with no metrics": changed("digital-qpsk", metrics=None),
        "metric with no tolerance": changed("digital-qpsk", metrics={
            name: {"value": 0} for name in replay.METRICS}),
        "clipping that is not a count": changed("digital-qpsk", clipping=-1),
        "missing digest": changed("pixel-desk-frame-1", source_sha256=None),
        "profile out of range": changed("digital-qpsk", profile=profiles),
        "profile as text": changed("digital-qpsk", profile="0"),
        "mask with other characters": changed("digital-qpsk", mask="2"),
        "dropout wider than its period": changed("periodic-dropout", dropout={"period": 4, "width": 8}),
        "dropout on two channels": changed("two-mic-recovery", dropout={"period": 2, "width": 1}),
        "a test geometry and a registered profile": changed("digital-qpsk", registered_profile=8),
        "no profile of either kind": changed("digital-qpsk", profile=None),
        "a registered profile the list does not describe": changed(
            "registered-scrambled-sparse", registered_profile=19),
        "a registered profile as text": changed("registered-scrambled-sparse", registered_profile="8"),
        "an unknown profile the list describes": changed("unknown-registered-profile", registered_profile=8),
        "an unknown profile named as a test geometry": changed(
            "unknown-registered-profile", registered_profile=None, profile=0),
        "a fault the probes do not know": changed("stale-profile-hash", fault="loud"),
        "a fault with the wrong status": changed("stale-profile-hash", status=-3, blocks=107),
        "a short buffer made without the short-capacity fault": changed("short-payload-capacity", fault=None),
        "a short buffer with no block count": changed("short-payload-capacity", blocks=None),
        "a fault on a decoded case": changed("digital-qpsk", fault="wrong-abi"),
        "direct C set aside": changed("short-payload-capacity", not_applicable={"C": "owner"}),
        "a binding set aside with no reason": changed("short-payload-capacity", not_applicable={"Swift": ""}),
        "an unknown binding set aside": changed("short-payload-capacity", not_applicable={"Rust": "absent"}),
        "a layout on one channel": changed("digital-qpsk", layout="planar"),
        "a layout that is not planar": changed("two-mic-planar", layout="interleaved"),
        "an even interleaved tail": changed("odd-interleaved-tail", tail_samples=2),
        "a negative interleaved tail": changed("odd-interleaved-tail", tail_samples=-1),
        "a recording whose provenance is null": dict(cases["pixel-desk-frame-1"], provenance=None),
        "a tail on a planar capture": changed("two-mic-planar", tail_samples=1),
        "a splice on two channels": changed("two-mic-recovery", splice={"at": 10, "drop": 1}),
        "a splice of nothing": changed("spliced-capture", splice={"at": 20000, "drop": 0}),
        "a sample format the runner does not read": changed("generated-registered-1", pcm_format="s24le"),
        "no origin": changed("digital-qpsk", origin=None),
        "a checkout file called a recording": changed("digital-qpsk", origin="recorded"),
        "a generated input with no generator": changed("generated-registered-1", generator=None),
        "a recording with no provenance": changed("pixel-desk-frame-1", provenance=None),
        "a recording missing a provenance field": changed("pixel-desk-frame-1", provenance={
            k: v for k, v in cases["pixel-desk-frame-1"]["provenance"].items() if k != "custodian"}),
        "a recording whose sample rate is not a number": changed("pixel-desk-frame-1", provenance=dict(
            cases["pixel-desk-frame-1"]["provenance"], sample_rate="48 kHz")),
        "a recording made at zero hertz": changed("pixel-desk-frame-1", provenance=dict(
            cases["pixel-desk-frame-1"]["provenance"], sample_rate=0)),
    }
    for label, case in rejected.items():
        try:
            replay.validate_case(case, profiles, registered)
        except ValueError:
            continue
        raise RuntimeError(f"the replay runner accepted a case with {label}")
    # Faults that would not reach the decoder are refused when the input is built.
    source = cases["digital-qpsk"]
    unreachable = {
        "truncation past the end": changed("digital-qpsk", truncate=10**9),
        "truncation to nothing": changed("digital-qpsk", truncate=0),
        "injected sample past the end": changed("digital-qpsk", nonfinite_at=10**9),
        "injected sample that truncation removes": changed("digital-qpsk", nonfinite_at=10, truncate=10),
        "splice that truncation removes": changed("digital-qpsk", splice={"at": 20000, "drop": 1}, truncate=10),
    }
    for label, case in unreachable.items():
        replay.validate_case(case, profiles, registered)
        try:
            replay.fixture_bytes(case, None)
        except ValueError as error:
            if source["name"] in str(error) and "digest" not in str(error):
                continue
        raise RuntimeError(f"the replay runner built an input with {label}")
    # The whole list is checked by one function that every runner calls, including the 32-bit
    # x86 one, which sets recording cases aside only after the list has passed.
    replay.validate_manifest(manifest)
    frames = manifest["frame_samples"]
    damaged = {
        "a frame length that is not a whole number": dict(manifest, frame_samples=[float(frames[0]), *frames[1:]]),
        "a missing frame length": dict(manifest, frame_samples=[*frames[:-1], None]),
        "too few frame lengths": dict(manifest, frame_samples=frames[:-1]),
        "two cases with one name": dict(manifest, cases=[*manifest["cases"], manifest["cases"][0]]),
        "an unknown version": dict(manifest, version=1),
        "a registered profile with no frame length": dict(
            manifest, registered_profiles={"8": {"identity": manifest["registered_profiles"]["8"]["identity"]}}),
        "a registered profile whose identity is not a digest": dict(
            manifest, registered_profiles={"8": {"identity": "3bbb", "frame_samples": 147648}}),
        "a registered profile keyed by a name": dict(
            manifest, registered_profiles={"eight": manifest["registered_profiles"]["8"]}),
        "cases naming a registered profile that is not listed": dict(manifest, registered_profiles={}),
    }
    for label, value in damaged.items():
        try:
            replay.validate_manifest(value)
        except ValueError:
            continue
        raise RuntimeError(f"the replay runner accepted a list with {label}")
    # The 32-bit x86 runner is run on a list with no cases and a frame length that is not a whole
    # number. It must refuse the list for the frame length, which it can only do by checking the
    # whole list before it looks for cases to run. It fails before it contacts any machine, so
    # the host named here is never used.
    with tempfile.TemporaryDirectory(prefix="cyrinx-x86-list-") as tmp:
        listed, report = Path(tmp) / "list.json", Path(tmp) / "report.json"
        listed.write_text(json.dumps(dict(manifest, frame_samples=[float(frames[0]), *frames[1:]], cases=[])))
        done = subprocess.run([sys.executable, root / "scripts/check-x86-32.py", "--host", "unused.invalid",
                               "--manifest", listed, "--report", report], capture_output=True, text=True)
        result = json.loads(report.read_text())
        if done.returncode == 0 or result["status"] != "failed" or "frame_samples" not in result.get("error", ""):
            raise RuntimeError("the 32-bit x86 runner did not refuse a damaged list for its frame lengths: "
                               f"exit {done.returncode}, {result.get('error')!r}")
    # A case's profile argument and expectation follow the kind of profile it names: a registered
    # profile reports its own ID and the identity the list gives for it.
    by_id = cases["registered-scrambled-sparse"]
    facts = replay.profile_facts(by_id, manifest)
    if replay.probe_profile(by_id) != "registered:8" or facts["profile_id"] != 8 or (
            facts["identity"] != manifest["registered_profiles"]["8"]["identity"]):
        raise RuntimeError("a registered case is not sent to the probes by its registered ID")
    by_key = cases["digital-qpsk"]
    if replay.probe_profile(by_key) != "0" or replay.profile_facts(by_key, manifest)["profile_id"] != 0xF000:
        raise RuntimeError("a test-geometry case is not sent to the probes by its key")
    # A payload of the wrong length is refused and named as the payload, with a matching mask.
    case = cases["digital-qpsk"]
    expected = replay.expectation(case, manifest, b"")
    record = dict(expected, mask=bytes(int(bit) for bit in case["mask"]))
    for length in (256 * len(case["mask"]) - 1, 256 * len(case["mask"]) + 1):
        try:
            replay.compare(case, expected, dict(record, payload=bytes(length)))
        except replay.Mismatch as error:
            if str(error) == f"payload: expected {256 * len(case['mask'])} bytes, observed {length}":
                continue
            raise RuntimeError(f"a {length}-byte payload was reported as: {error}") from error
        raise RuntimeError(f"the replay runner accepted a {length}-byte payload")
    # The research comparison refuses a result whose length is not its mask's. The case is made
    # here so that only the length can differ: one valid block of zeros, then one invalid block.
    # The hash covers the valid block alone, which is the same bytes at every length tried.
    control = {"research": {"mask": "10", "valid_payload_sha256": replay.sha(bytes(256))}}
    if replay.research_outcome(control, bytes([1, 0]), bytes(512))[1]:
        raise RuntimeError("the research comparison refused a result of the right length")
    for length in (511, 513):
        if not replay.research_outcome(control, bytes([1, 0]), bytes(length))[1]:
            raise RuntimeError(f"the research comparison accepted a {length}-byte payload for two blocks")
    # The report schema: a well-formed report passes, and each kind of damage is refused.
    schema = json.loads(replay.SCHEMA.read_text())
    row = dict(binding="C", backend="KISS", fixture="digital-qpsk", status=-1, identity="00" * 32,
               evm_rms=0.0, primary_holdout_pilot_rms="inf", mrc_holdout_pilot_rms=0.0)
    good = dict(schema=replay.REPORT_SCHEMA, status="failed", command="x", host="h", arch="arm64", results=[row],
                manifest_sha256="0" * 64, error="e")
    replay.check_schema(schema, good)
    broken_reports = {
        "an unknown field": dict(good, loudness=1),
        "another schema version": dict(good, schema="cyrinx-batch-replay-report/2"),
        "an unknown status": dict(good, status="maybe"),
        "no results": {key: value for key, value in good.items() if key != "results"},
        "a result with no binding": dict(good, results=[{k: v for k, v in row.items() if k != "binding"}]),
        "a count below zero": dict(good, results=[dict(row, blocks_ok=-1)]),
        "a count that is not whole": dict(good, results=[dict(row, blocks_ok=1.5)]),
        "a metric named as text": dict(good, results=[dict(row, evm_rms="big")]),
        "a mask with other characters": dict(good, results=[dict(row, mask="012")]),
        "an identity that is not a digest": dict(good, results=[dict(row, identity="abc")]),
        "an incomplete metric comparison": dict(good, results=[dict(row, metrics={"evm_rms": {"observed": 1}})]),
        "a manifest hash that is not a digest": dict(good, manifest_sha256="x"),
    }
    for label, report in broken_reports.items():
        try:
            replay.check_schema(schema, report)
        except ValueError:
            continue
        raise RuntimeError(f"the report schema accepted a report with {label}")
    try:
        replay.check_schema(dict(schema, maxItems=3), good)
    except ValueError as error:
        if "unsupported keywords" not in str(error):
            raise
    else:
        raise RuntimeError("the schema validator ignored a keyword it does not implement")
    # A passing report must say what it ran; a failed one may have stopped before it knew.
    try:
        replay.validate_report(dict(good, status="passed"))
    except ValueError as error:
        if "a passing report needs revision" not in str(error):
            raise
    else:
        raise RuntimeError("a passing report with no revision, tier or toolchains was accepted")
    complete = dict(replay.nothing_written(-3), binding="C", backend="KISS", fixture="short-payload-capacity",
                    payload_required=19200, validity_required=75)
    passing = dict(good, status="passed", revision="0" * 40, tier="digital", toolchains={}, results=[complete])
    replay.validate_report(passing)
    # A refused call's row must carry what it was held to: a short buffer's capacities above all.
    try:
        replay.validate_report(dict(passing, results=[dict(binding="C", backend="KISS", fixture="x", status=-3)]))
    except ValueError as error:
        if "a refused call lacks an observed field" not in str(error):
            raise
    else:
        raise RuntimeError("a passing short-buffer row with no capacities was accepted")
    try:
        replay.validate_report(dict(passing, results=[dict(binding="C", backend="KISS", fixture="x")]))
    except ValueError as error:
        if "lacks its status" not in str(error):
            raise
    else:
        raise RuntimeError("a passing row with no status was accepted")
    # The research lane's rows are scored apart and carry no status.
    replay.validate_report(dict(passing, results=[complete, dict(binding=replay.RESEARCH_BINDING, backend="KISS",
                                                                 fixture="x", mask="1111")]))
    with tempfile.TemporaryDirectory(prefix="cyrinx-corpus-") as tmp:
        # Two committed rows for one result: the later must not hide the earlier.
        corpus = Path(tmp) / "corpus.json"
        corpus.write_text(json.dumps({"schema": replay.CORPUS_SCHEMA, "manifest_sha256": "0" * 64,
                                      "rows": [replay.canonical(row), replay.canonical(dict(row, status=0))]}))
        try:
            replay.compare_corpus(corpus, dict(good, results=[row]), manifest, list(cases.values()))
        except ValueError as error:
            if "more than one row" not in str(error):
                raise
        else:
            raise RuntimeError("a corpus with two rows for one result was reported as reproduced")
        # JSON's false is not 0: a committed boolean where a count was observed is a difference.
        corpus.write_text(json.dumps({"schema": replay.CORPUS_SCHEMA, "manifest_sha256": "0" * 64,
                                      "rows": [dict(replay.canonical(complete), blocks_ok=False)]}))
        try:
            replay.compare_corpus(corpus, dict(good, results=[complete]), manifest, list(cases.values()))
        except ValueError as error:
            if "blocks_ok" not in str(error):
                raise
        else:
            raise RuntimeError("a corpus row with false for a count of 0 was reported as reproduced")
        # A field only one side has is the one named, not the first field that happens to match.
        short = replay.canonical(complete)
        del short["blocks_ok"]
        corpus.write_text(json.dumps({"schema": replay.CORPUS_SCHEMA, "manifest_sha256": "0" * 64, "rows": [short]}))
        try:
            replay.compare_corpus(corpus, dict(good, results=[complete]), manifest, list(cases.values()))
        except ValueError as error:
            if "committed only [], observed only ['blocks_ok']" not in str(error):
                raise
        else:
            raise RuntimeError("a corpus row with a missing field was reported as reproduced")
        # Every generated replay must be in the replay list as the generator makes it.
        spec = importlib.util.spec_from_file_location("generate", root / "scripts/generate-conformance-replays.py")
        generate = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(generate)
        trimmed = dict(manifest, cases=[case for case in manifest["cases"] if case["name"] != "generated-registered-2"])
        generate.MANIFEST = Path(tmp) / "list.json"
        generate.MANIFEST.write_text(json.dumps(trimmed))
        sys.argv = ["generate-conformance-replays.py", "verify"]
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            refused = generate.main()
        if refused != 1 or "generated-registered-2: not in the replay list" not in printed.getvalue():
            raise RuntimeError("the generator's check accepted a list that no longer replays profile 2")
    print(f"Confirmed that {len(cases)} bundled cases validate, {len(rejected)} malformed cases are refused, "
          f"{len(unreachable)} faults that cannot reach the decoder are refused, {len(damaged)} damaged lists "
          f"are refused, a payload of the wrong length is refused in both comparisons, "
          f"{len(broken_reports)} damaged reports and an unimplemented schema keyword are refused, a passing "
          "report must name what it ran, duplicate corpus rows are refused, and a generated replay missing "
          "from the list is caught.")


if __name__ == "__main__":
    main()
