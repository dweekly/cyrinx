"""Refuse each request for memory in turn, and require the C core to say it failed or to carry on.

Every request of the bulk codec and of creating a live link, and one in five of those that two
links make while they pass a message.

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
CODEC = ("cyrinx_batch.c", "cyrinx_profiles.c", "cyrinx_sha256.c", "cyrinx_bulk.c", "cyrinx_bulk_combine.c",
         "cyrinx_bulk_echo.c", "cyrinx_fft.c", "kissfft/kiss_fft.c", "kissfft/kiss_fftr.c")
LINK = (*CODEC, "cyrinx_bulk_choice.c", "cyrinx_stream_rx.c", "cyrinx_stream_tx.c", "cyrinx_link.c",
        "cyrinx_session.c", "cyrinx_session_wire.c", "cyrinx_session_connection.c",
        "cyrinx_session_transfer.c", "cyrinx_control.c", "cyrinx_control_compact.c", "cyrinx_control_rx.c",
        "cyrinx_rs16.c")
# (program, its arguments). For the codec, a registered profile, the channels, the clock offset in ppm, and
# which requests to try. One microphone and two take different paths through the receiver. Profile 8 is among
# the quickest to repeat a hundred times, and 17 is the shortest whose receiver looks for the clock offset
# and corrects it. Runs that take long share the requests.
CASES = (("memory", 8, 1, 0, 0, 1), ("memory", 8, 2, 0, 0, 1),
         *(("memory", 17, 1, 200, first, 8) for first in range(8)),
         ("memory-link", "create"),
         *(("memory-link", "talk", first, 20) for first in (0, 5, 10, 15)))


def build(directory, name, sources):
    subprocess.run([
        "clang", "-std=c11", "-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
        *(f"-D{call}=cyrinx_test_{call}" for call in ("malloc", "calloc", "realloc")),
        "-Dkiss_fft_scalar=double", "-I", CORE / "include", "-I", CORE, "-I", CORE / "kissfft",
        Path(__file__).with_name(f"{name}.c"), *(CORE / source for source in sources), "-lm",
        "-o", Path(directory) / name,
    ], check=True)


def main():
    with tempfile.TemporaryDirectory() as directory:
        build(directory, "memory", CODEC)
        build(directory, "memory-link", LINK)

        def run(case):
            return subprocess.run([Path(directory) / case[0], *map(str, case[1:])], stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, text=True)

        with ThreadPoolExecutor(max_workers=os.cpu_count()) as pool:
            results = list(pool.map(run, CASES))
    for case, result in zip(CASES, results):
        print(result.stdout, end="")
        if result.returncode:
            print(f"{' '.join(map(str, case))} failed with status {result.returncode}")
    return any(result.returncode for result in results)


if __name__ == "__main__":
    sys.exit(main())
