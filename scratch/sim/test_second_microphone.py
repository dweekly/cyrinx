"""What the receiver does with a second microphone when memory runs out or a recording is short.

The memory test builds a core whose cyrinx_bulk.c fails one allocation of a chosen size. SIMULATED sound."""
import ctypes as C
import shutil

import numpy as np
import pytest

from core import CORE, Core, build, core

RESOURCE_FAILURE = 5  # CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE
SHIM = """#include <stdlib.h>
size_t sim_fail_size = 0; /* fail an allocation of this many bytes ... */
int sim_fail_skip = 0;    /* ... after letting this many through */
int sim_failed = 0;
static void *sim_malloc(size_t n) {
    if (sim_fail_size != 0 && n == sim_fail_size && sim_fail_skip-- == 0)
        return ++sim_failed, NULL;
    return malloc(n);
}
#define malloc sim_malloc
"""


@pytest.fixture(scope="module")
def fragile(tmp_path_factory):
    folder = tmp_path_factory.mktemp("fragile")
    shutil.copytree(CORE, folder / "source")
    path = folder / "source/cyrinx_bulk.c"
    path.write_text(SHIM + path.read_text())
    return Core(build(folder / "built", core_source=folder / "source"))


def setting(lib, name, kind=C.c_int):
    return kind.in_dll(lib.lib, name)


@pytest.mark.parametrize("first_hears", [0.75, 0.0], ids=["first turns noisy", "first hears nothing"])
def test_running_out_of_memory_is_a_failure_and_not_an_empty_frame(fragile, first_hears):
    wave, payload = core().encode(14, 1)
    rng = np.random.default_rng(1)
    x = rng.normal(size=(len(wave) + 9000, 2)) * 1e-4
    heard = int(len(wave) * first_hears)
    x[3000:3000 + heard, 0] += wave[:heard]
    if heard:
        x[3000 + heard:, 0] += rng.normal(size=len(x) - 3000 - heard) * 2 * np.std(wave)
    x[3000:3000 + len(wave), 1] += wave
    assert fragile.batch(14, x, payload).full  # the second microphone completes it
    size = setting(fragile, "sim_fail_size", C.c_size_t)
    size.value = len(x) * 4  # the copies that clock correction works in, in the first decode and the second
    try:
        for skip in range(10):
            setting(fragile, "sim_fail_skip").value, setting(fragile, "sim_failed").value = skip, 0
            got = fragile.batch(14, x, payload)
            if not setting(fragile, "sim_failed").value:
                break
            assert got.status != 0 and got.crc == 0, skip
            assert setting(fragile, "sim_reason").value == RESOURCE_FAILURE, skip
    finally:
        size.value = 0
    assert 2 <= skip < 10  # it failed at least once in each decode, and then not at all
