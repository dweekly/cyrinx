"""The C encoder and receivers from this checkout, with the synchronizer made observable.

The core is copied to a temporary directory and edited in the places INSTRUMENT names, so that a
study can change the early-arrival fraction, force the timing, and read each timing decision.
Every edit must match exactly once or the build stops, so a change to the synchronizer cannot
silently leave the instrument attached to nothing. test_sim.py checks that the edited library, at
the shipped setting, decodes exactly as an unedited one. The shipped sources are not touched.
"""
import atexit
import ctypes as C
import os
import shutil
import subprocess
import tarfile
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
CORE = HERE.parents[1] / "Sources/CCyrinx"
ENV = "CYRINX_SIM_CORE_PATH"
SHIPPED = 0.35
STRONGEST = 9.0  # no arrival reaches nine times the strongest, so the strongest is always kept
CHIRP_TO_TRAINING = 4096 + 2048  # chirp and the silence after it, in samples
LOG_ROWS = 64
STAGES = ("chirp", "training", "stream")

_DECLARE = ("extern double sim_fraction; extern int sim_force;\n"
            "void sim_record(int stage, int strongest, int chosen, int forced);\n")

INSTRUMENT = {
    "cyrinx_bulk.c": [
        ("#define CYRINX_SYNC_EARLY_FRACTION 0.35\n",
         "#define CYRINX_SYNC_EARLY_FRACTION sim_fraction\n" + _DECLARE),
        ("static int cyrinx_earliest_arrival(", "static int sim_shipped_arrival("),
        ("static void cyrinx_init_diversity_diagnostics(",
         "static int cyrinx_earliest_arrival(const double *sig, int sig_len, const double *ref, int ref_len,\n"
         "                                   int peak, int lo) {\n"
         "    int chirp = ref_len == CYRINX_BULK_CHIRP_LEN;\n"
         "    int forced = sim_force >= 0;\n"
         f"    int chosen = forced ? sim_force + (chirp ? 0 : {CHIRP_TO_TRAINING})\n"
         "                        : sim_shipped_arrival(sig, sig_len, ref, ref_len, peak, lo);\n"
         "    sim_record(chirp ? 0 : 1, peak, chosen, forced);\n"
         "    return chosen;\n}\n\n"
         "static void cyrinx_init_diversity_diagnostics("),
    ],
    "cyrinx_stream_rx.c": [
        ("#define SRX_EARLY_FRACTION 0.35\n", "#define SRX_EARLY_FRACTION sim_fraction\n" + _DECLARE),
        ("    return srx_earliest_arrival(rx, x, best_i, best);\n",
         "    uint64_t chosen = srx_earliest_arrival(rx, x, best_i, best);\n"
         "    sim_record(2, (int)best_i, (int)chosen, 0);\n"
         "    return chosen;\n"),
    ],
}


def instrumented(name, text):
    """`text` with INSTRUMENT's edits for file `name`; raises unless each matches exactly once."""
    for old, new in INSTRUMENT.get(name, []):
        if text.count(old) != 1:
            raise RuntimeError(f"{name}: expected one match for {old!r}, found {text.count(old)}; "
                               "the synchronizer changed, so update core.INSTRUMENT")
        text = text.replace(old, new)
    return text


def at_commit(commit, folder):
    """The C core's sources as they were at `commit`, unpacked into `folder`."""
    archive = Path(folder) / "core.tar"
    subprocess.run(["git", "archive", "-o", str(archive), commit, "Sources/CCyrinx"], cwd=CORE.parents[1], check=True)
    with tarfile.open(archive) as tar:
        tar.extractall(Path(folder) / "old", filter="data")
    return Path(folder) / "old/Sources/CCyrinx"


def build(folder, instrument=True, core_source=CORE):
    """Compile the core, or another version of it, into `folder` and return the library path."""
    source = Path(folder) / "CCyrinx"
    shutil.copytree(core_source, source)
    if instrument:
        for name in INSTRUMENT:
            path = source / name
            path.write_text(instrumented(name, path.read_text()))
    library = Path(folder) / "libcyrinxsim.so"
    files = sorted(str(p) for p in source.glob("*.c")) + [
        str(source / "kissfft/kiss_fft.c"), str(source / "kissfft/kiss_fftr.c"), str(HERE / "probe.c")]
    subprocess.run([os.environ.get("CC", "clang"), "-std=c11", "-O2", "-shared", "-fPIC",
                    "-Dkiss_fft_scalar=double", f"-DSIM_LOG_ROWS={LOG_ROWS}", f"-I{source / 'include'}",
                    f"-I{source / 'kissfft'}", f"-I{source}", *files, "-o", str(library), "-lm", "-lpthread"],
                   check=True)
    return library


@dataclass
class Decode:
    status: int            # C status; for the streaming receiver, 0 when a frame was delivered
    ok: int                # blocks whose CRC passed and whose bytes are the transmitted ones
    blocks: int
    crc: int               # blocks whose CRC passed: all a real receiver can know
    evm: float
    frames: int = 1
    decisions: list = field(default_factory=list)  # (stage, strongest, chosen, forced)
    delivered: tuple = ()  # valid blocks of each frame the streaming receiver delivered, in order
    good: tuple = ()       # which blocks count in `ok`

    @property
    def full(self):
        return self.ok == self.blocks

    def lock(self):
        """Where the last training-symbol search put the frame's start, or None."""
        fine = [d[2] for d in self.decisions if d[0] == "training"]
        return fine[-1] - CHIRP_TO_TRAINING if fine else None


def cut(profile, symbols):
    """A number that stands for `profile` with only this many data symbols, wherever a profile is asked for."""
    return profile | symbols << 16


class Core:
    def __init__(self, path):
        self.lib = C.CDLL(str(path))
        self._sizes = {}

    def sizes(self, profile):
        """(frame samples, payload bytes, blocks, guard samples, receiver id)"""
        if profile not in self._sizes:
            out = (C.c_int * 5)()
            status = self.lib.sim_sizes(C.c_uint32(profile), out)
            if status != 0:
                raise ValueError(f"profile {profile}: status {status}")
            self._sizes[profile] = tuple(out)
        return self._sizes[profile]

    def encode(self, profile, seed):
        """A random payload and its transmit waveform."""
        samples, size, *_ = self.sizes(profile)
        payload = np.random.default_rng([91, seed]).integers(0, 256, size, dtype=np.uint8)
        wave = np.zeros(samples, np.float32)
        status = self.lib.sim_encode(C.c_uint32(profile), _p(payload), C.c_size_t(size), _p(wave),
                                     C.c_size_t(samples))
        if status != 0:
            raise RuntimeError(f"encode: status {status}")
        return wave, payload

    def _score(self, status, payload, out, mask, evm, frames):
        blocks = len(mask)
        size = len(payload) // blocks
        same = (out.reshape(blocks, size) == payload.reshape(blocks, size)).all(axis=1)
        good = (mask == 1) if status == 0 else np.zeros(blocks, bool)
        rows = C.c_int.in_dll(self.lib, "sim_log_count").value
        log = ((C.c_int * 4) * LOG_ROWS).in_dll(self.lib, "sim_log")
        return Decode(status, int((good & same).sum()), blocks, int(good.sum()), evm, frames,
                      [(STAGES[r[0]], r[1], r[2], bool(r[3])) for r in list(log)[:rows]],
                      good=tuple((good & same).tolist()))

    def batch(self, profile, x, payload, fraction=SHIPPED, force=None, receiver=None):
        """Decode one capture, or two microphones' as columns, the first being the primary. `force` is
        the sample to take as the frame's start."""
        _, size, blocks, *_ = self.sizes(profile)
        x = _f32(np.atleast_2d(np.asarray(x).T))
        out, mask, evm = np.zeros(size, np.uint8), np.zeros(blocks, np.uint8), C.c_double()
        status = self.lib.sim_batch(
            C.c_uint32(profile), C.c_int(-1 if receiver is None else receiver), C.c_double(fraction),
            C.c_int(-1 if force is None else int(force)), _p(x), C.c_int(x.shape[0]), C.c_size_t(x.shape[1]),
            _p(out), C.c_size_t(size),
            _p(mask), C.c_size_t(blocks), C.byref(evm))
        return self._score(status, payload, out, mask, evm.value, 1)

    def stream(self, profile, x, payload, fraction=SHIPPED):
        """Push the same capture through the streaming receiver; score the best frame it
        delivers. `frames` counts them all, so an extra empty frame shows. One microphone only."""
        if np.ndim(x) != 1:
            raise ValueError("sim_stream takes one microphone")
        _, size, blocks, *_ = self.sizes(profile)
        x, out, mask = _f32(x), np.zeros(size, np.uint8), np.zeros(blocks, np.uint8)
        evm, start = C.c_double(), C.c_longlong(-1)
        frames = self.lib.sim_stream(
            C.c_uint32(profile), C.c_double(fraction), _p(x), C.c_size_t(len(x)), _p(out), C.c_size_t(size),
            _p(mask), C.c_size_t(blocks), C.byref(evm), C.byref(start))
        if frames < 0:
            raise RuntimeError(f"streaming receiver: {frames}")
        got = self._score(0 if frames else 1, payload, out, mask, evm.value, frames)
        got.delivered = tuple((C.c_int * 64).in_dll(self.lib, "sim_stream_blocks")[:frames])
        return got


def _p(a):
    return a.ctypes.data_as(C.c_void_p)


def _f32(x):
    return np.ascontiguousarray(x, dtype=np.float32)


_CORE = None


def core():
    """The instrumented core, built once and shared with worker processes through ENV."""
    global _CORE
    if _CORE is None:
        path = os.environ.get(ENV)
        if not path:
            folder = tempfile.mkdtemp(prefix="cyrinx-sim-")
            atexit.register(_remove, folder, os.getpid())
            path = str(build(folder))
            os.environ[ENV] = path
        _CORE = Core(path)
    return _CORE


def _remove(folder, owner):
    if os.getpid() == owner:  # a forked worker inherits the handler but not the directory
        shutil.rmtree(folder, ignore_errors=True)
