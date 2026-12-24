"""A decoder that cannot get its memory must say so, not report a clean frame as damaged."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "Sources/CCyrinx"
COMPILER = os.environ.get("CC") or shutil.which("clang") or shutil.which("cc")


class DecodeMemoryTests(unittest.TestCase):
    @unittest.skipIf(COMPILER is None, "no C compiler")
    def test_a_failed_allocation_is_a_resource_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            program = Path(directory) / "decode_memory"
            subprocess.run(
                [COMPILER, "-std=gnu11", "-O2", "-Dkiss_fft_scalar=double", "-I", CORE, "-I", CORE / "include",
                 "-I", CORE / "kissfft", Path(__file__).with_name("decode_memory.c"), CORE / "cyrinx_fft.c",
                 CORE / "kissfft/kiss_fft.c", CORE / "kissfft/kiss_fftr.c", "-o", program, "-lm"], check=True)
            run = subprocess.run([program], capture_output=True, text=True, timeout=120)
            self.assertEqual(run.returncode, 0, run.stdout)
