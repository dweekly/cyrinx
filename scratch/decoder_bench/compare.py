"""Compare the decoder of this checkout with another revision: results first, then CPU time.

    .venv/bin/python scratch/decoder_bench/compare.py [REVISION] [--repeats 5]

Builds bench.c against both versions of Sources/CCyrinx and decodes the same made-up frames with
each. Fails if any payload, block validity, microphone choice, status or transmitted waveform
differs, or if a printed error measure moves by more than TOLERANCE of itself. All SIMULATED.
"""
import argparse
import os
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
TOLERANCE = 1e-9
SOURCES = ("cyrinx_bulk.c", "cyrinx_bulk_echo.c", "cyrinx_fft.c", "cyrinx_profiles.c", "cyrinx_sha256.c", "kissfft/kiss_fft.c",
           "kissfft/kiss_fftr.c")


def build(core, out):
    subprocess.run([os.environ.get("CC", "clang"), "-std=c11", "-O2", "-Dkiss_fft_scalar=double",
                    f"-I{core / 'include'}", f"-I{core / 'kissfft'}", f"-I{core}", str(HERE / "bench.c"),
                    *(str(core / s) for s in SOURCES if (core / s).exists()), "-o", str(out), "-lm"], check=True)


def run(program, repeats, only):
    args = [str(program), str(repeats)] + ([str(only)] if only else [])
    text = subprocess.run(args, check=True, capture_output=True, text=True).stdout
    rows = [line.split() for line in text.splitlines()]
    return ({r[1]: r[2:] for r in rows if r[0] == "R"},
            {int(r[1]): [float(v.split("=")[1]) for v in r[2:]] for r in rows if r[0] == "T"})


def differences(old, new):
    """(list of mismatches, largest relative change of an error measure)"""
    wrong, worst = [], 0.0
    missing = old.keys() - new.keys()
    if missing:
        return [f"{case}: no longer run" for case in sorted(missing)], worst
    for case, before in old.items():
        for a, b in zip(before, new[case], strict=True):
            if a == b:
                continue
            if "~" in a:
                x, y = float(a.split("~")[1]), float(b.split("~")[1])
                change = abs(x - y) / abs(x) if x == x and y == y and x not in (0.0, float("inf")) else 1.0
                worst = max(worst, change)
                if change <= TOLERANCE:
                    continue
            wrong.append(f"{case}: {a} became {b}")
    return wrong, worst


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    parser.add_argument("revision", nargs="?", default="origin/main")
    parser.add_argument("--repeats", type=int, default=5)
    parser.add_argument("--profile", type=int, default=0, help="time and compare one profile only")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory() as folder:
        folder = Path(folder)
        archive = folder / "old.tar"
        subprocess.run(["git", "-C", str(ROOT), "archive", "-o", str(archive), options.revision,
                        "Sources/CCyrinx"], check=True)
        with tarfile.open(archive) as tar:
            tar.extractall(folder / "old", filter="data")
        build(folder / "old/Sources/CCyrinx", folder / "bench_old")
        build(ROOT / "Sources/CCyrinx", folder / "bench_new")
        old, old_time = run(folder / "bench_old", options.repeats, options.profile)
        new, new_time = run(folder / "bench_new", options.repeats, options.profile)
    added = sorted(new_time.keys() - old_time.keys())
    if added:
        print("only in this checkout, not compared: profile " + ", ".join(map(str, added)))
    wrong, worst = differences(old, new)
    print(f"{len(old)} simulated cases, {len(wrong)} differences; largest relative change of an error "
          f"measure {worst:.1e}")
    for line in wrong:
        print("  " + line)
    print("\n| Profile | Frame (s) | Encode before (ms) | after | Decode before (ms) | after | Decode ratio |")
    print("|---:|---:|---:|---:|---:|---:|---:|")
    for profile, (e0, d0, seconds) in old_time.items():
        e1, d1, _ = new_time[profile]
        print(f"| {profile} | {seconds:.2f} | {e0:.1f} | {e1:.1f} | {d0:.1f} | {d1:.1f} | {d0 / d1:.1f}x |")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
