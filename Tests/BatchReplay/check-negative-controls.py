"""Prove that the replay run fails, and says where, when one field of one record changes.

The probes are built and run once. Each control then changes one field of one stored record and
judges that record again, as the run would have, so a control costs a comparison, not a build.
"""
import importlib.util
import json
from pathlib import Path
import sys
import tempfile

# Label, field: one of each kind the conformance gate names (a payload byte, a validity position,
# an exact count, a required capacity, an identity byte, a floating metric moved beyond its
# tolerance), then one for each kind of input the list covers, each in a different binding.
CONTROLS = [
    ("KISS/Swift/periodic-dropout", "payload"),
    ("KISS/Swift/periodic-dropout", "mask"),
    ("KISS/Swift/periodic-dropout", "blocks_ok"),
    ("KISS/Swift/periodic-dropout", "payload_required"),
    ("KISS/Swift/periodic-dropout", "identity"),
    ("KISS/Swift/periodic-dropout", "evm_rms"),
    # A failed decode still reports which profile it was given, and no measurement it never made.
    ("KISS/Swift/late-chirp", "identity"),
    ("KISS/Swift/late-chirp", "evm_rms"),
    # Faults the probes apply to their own calls: each refusal is a status every binding must share.
    ("KISS/Kotlin/JNI/unknown-registered-profile", "status"),
    ("KISS/C/stale-profile-hash", "status"),
    ("Accelerate/Swift/wrong-profile-abi", "status"),
    ("KISS/Kotlin/JNI/undersized-profile-prefix", "status"),
    # A refusal writes nothing: a binding reporting any field of a refused call fails.
    ("Accelerate/Kotlin/JNI/stale-profile-hash", "blocks_ok"),
    ("KISS/C (ASan+UBSan)/wrong-profile-abi", "evm_rms"),
    # The capacity a short buffer reports is compared exactly.
    ("KISS/Kotlin/JNI/short-payload-capacity", "payload_required"),
    ("Accelerate/C/short-payload-capacity", "logical_samples"),
    # Layouts and discontinuities.
    ("KISS/Swift/odd-interleaved-tail", "logical_samples"),
    ("KISS/Kotlin/JNI/two-mic-planar", "mask"),
    ("Accelerate/Swift/spliced-capture", "payload"),
    # The generated replay of a registered profile.
    ("KISS/Kotlin/JNI/generated-registered-4", "identity"),
    ("Accelerate/C/generated-registered-9", "mask"),
    # The test JNI binding, used only through its public surface: a layout, a refusal, and the
    # evidence of a failed decode it carries in DecodeFailedException.
    ("KISS/Kotlin binding/two-mic-planar", "mask"),
    ("Accelerate/Kotlin binding/stale-profile-hash", "status"),
    ("KISS/Kotlin binding/late-chirp", "evm_rms"),
    ("Accelerate/Kotlin binding/generated-registered-7", "payload"),
]
# A control aimed at a record the run does not produce, or at a binding the list sets aside, has
# tested nothing and must be refused, not passed.
UNMATCHED = [("KISS/C/pixel-desk-frame-1", "identity"), ("KISS/Swift/short-payload-capacity", "status"),
             ("KISS/Kotlin binding/wrong-profile-abi", "status")]


def select_controls(controls, backends):
    """The controls this host can run.

    A control names its FFT backend first. One whose backend this host does not build (Accelerate
    off Apple platforms) is moved to the first backend it does build, so every kind of control still
    runs; duplicates that creates are dropped. No backend at all is an error, not an empty pass.
    """
    if not backends:
        raise RuntimeError("no FFT backend is available on this host, so no control can run")
    selected = []
    for label, field in controls:
        backend, rest = label.split("/", 1)
        if backend not in backends:
            label = f"{backends[0]}/{rest}"
        if (label, field) not in selected:
            selected.append((label, field))
    return selected


def self_test():
    """The selection keeps every control on macOS and moves Accelerate ones to KISS elsewhere."""
    assert select_controls(CONTROLS, ["KISS", "Accelerate"]) == CONTROLS
    linux = select_controls(CONTROLS, ["KISS"])
    assert all(label.startswith("KISS/") for label, _ in linux), linux
    assert {(label.split("/", 1)[1], field) for label, field in linux} == \
        {(label.split("/", 1)[1], field) for label, field in CONTROLS}, "a kind of control was lost"
    assert ("KISS/Swift/wrong-profile-abi", "status") in linux
    try:
        select_controls(CONTROLS, [])
    except RuntimeError:
        pass
    else:
        raise AssertionError("an empty backend list was accepted")
    print(f"self-test passed: {len(CONTROLS)} controls on macOS, {len(linux)} with Accelerate absent, "
          "none with no backend")


def load_replay():
    root = Path(__file__).resolve().parents[2]
    runner = root / "scripts/check-batch-replay.py"
    spec = importlib.util.spec_from_file_location("batch_replay", runner)
    replay = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(replay)
    return runner, replay


def main():
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        return
    runner, replay = load_replay()
    controls = select_controls(CONTROLS, replay.fft_backends())
    with tempfile.TemporaryDirectory(prefix="cyrinx-negative-controls-") as temp:
        report_path = Path(temp) / "result.json"
        report, outcomes = replay.run_replay(["--digital-only", "--report", str(report_path)],
                                             controls=controls + UNMATCHED)
        if report["status"] != "passed":
            raise RuntimeError("the unchanged run did not pass, so the controls test nothing")
        for label, field in controls:
            error, kept = outcomes[(label, field)]
            if error is None:
                raise RuntimeError(f"the replay check passed with a changed {field} in {label}")
            if not error.startswith(f"{label}: {field}:"):
                raise RuntimeError(f"a changed {field} in {label} failed without naming the record and field: {error}")
            print(f"Confirmed that a changed {field} fails and is named: {error[:100]}")
        # The failed metric comparison of a decoded record is kept, with its verdict, for the report.
        error, kept = outcomes[("KISS/Swift/periodic-dropout", "evm_rms")]
        if not (kept and kept[-1]["metrics"]["evm_rms"]["passed"] is False):
            raise RuntimeError("the failed metric comparison was not kept in the report")
        for control in UNMATCHED:
            error, _ = outcomes[control]
            if error is None or "no record matched" not in error:
                raise RuntimeError(f"an unmatched negative control {control} was not refused: {error}")
        # The committed corpus is held to this run's results: one changed decision in it must fail.
        manifest = json.loads(replay.MANIFEST.read_text())
        cases = [case for case in manifest["cases"] if "archive" not in case]
        corpus = json.loads(replay.CORPUS.read_text())
        # Hold the corpus rows of the backends this host built to this run (all of them on macOS).
        backends = replay.fft_backends()
        corpus["rows"] = [r for r in corpus["rows"] if r["backend"] in backends]
        row = next(r for r in corpus["rows"] if r["fixture"] == "spliced-capture" and r["binding"] == "Kotlin/JNI")
        row["mask"] = ("1" if row["mask"][0] == "0" else "0") + row["mask"][1:]
        tampered = Path(temp) / "corpus.json"
        tampered.write_text(json.dumps(corpus))
        try:
            replay.compare_corpus(tampered, report, manifest, cases)
        except ValueError as error:
            if "spliced-capture: mask" not in str(error):
                raise
            print(f"Confirmed that a changed committed result fails: {str(error)[:100]}")
        else:
            raise RuntimeError("a corpus with a changed mask was reported as reproduced")
        # Arguments that change nothing, or that change a record while recording observations, are
        # refused before anything is built.
        for argv, needle in ((["--mutate", ""], "BACKEND/BINDING/FIXTURE:FIELD"),
                             (["--observe", "--mutate", "KISS/Swift/periodic-dropout:blocks_ok"], "one at a time")):
            sys.argv = [str(runner), "--digital-only", "--report", str(report_path), *argv]
            try:
                replay.main()
            except ValueError as error:
                if needle not in str(error) or json.loads(report_path.read_text())["status"] != "failed":
                    raise
            else:
                raise RuntimeError(f"the replay check accepted {argv}")
    print(f"All {len(controls)} negative controls failed for the intended reason from one build, "
          f"{len(UNMATCHED)} unmatched ones were refused, and a changed committed result fails.")


if __name__ == "__main__":
    main()
