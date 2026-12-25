"""Refuse each request the bulk codec makes for memory, in turn, and require it to say it failed.

Built with AddressSanitizer and UndefinedBehaviorSanitizer, so a buffer used without having been
granted ends the run. Linux also reports memory a failed call left behind; macOS cannot.
"""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "Sources/CCyrinx"
SOURCES = ("cyrinx_batch.c", "cyrinx_profiles.c", "cyrinx_sha256.c", "cyrinx_bulk.c", "cyrinx_bulk_combine.c",
           "cyrinx_bulk_echo.c", "cyrinx_fft.c", "kissfft/kiss_fft.c", "kissfft/kiss_fftr.c")
# (registered profile, channels). One microphone and two take different paths through the receiver, and
# profile 8 is among the quickest to repeat a hundred times.
CASES = ((8, 1), (8, 2))


def main():
    with tempfile.TemporaryDirectory() as directory:
        probe = Path(directory) / "memory"
        subprocess.run([
            "clang", "-std=c11", "-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            *(f"-D{name}=cyrinx_test_{name}" for name in ("malloc", "calloc", "realloc")),
            "-Dkiss_fft_scalar=double", "-I", CORE / "include", "-I", CORE / "kissfft",
            Path(__file__).with_name("memory.c"), *(CORE / name for name in SOURCES), "-lm", "-o", probe,
        ], check=True)

        def run(case):
            return subprocess.run([probe, *map(str, case)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  text=True)

        with ThreadPoolExecutor(max_workers=os.cpu_count()) as pool:
            results = list(pool.map(run, CASES))
    for case, result in zip(CASES, results):
        print(result.stdout, end="")
        if result.returncode:
            print(f"profile {case[0]} with {case[1]} channel(s) failed with status {result.returncode}")
    return any(result.returncode for result in results)


if __name__ == "__main__":
    sys.exit(main())
