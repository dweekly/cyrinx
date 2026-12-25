"""Conversations in which something goes wrong for a while: every message must still arrive, once. SIMULATED.

One set of tests makes a step of the live link fail, in a core whose cyrinx_link.c is edited for that. The other
interrupts one phone, as a call, another app or a busy processor does."""
import ctypes as C
import shutil
from dataclasses import replace

import numpy as np
import pytest

import conversation
from core import CORE, Core, build, core
from study import room_for

# What the link calls to compose a sound, and to read what it heard. The last three are tried again in the next
# service, which reports the failure.
STEPS = ("cyrinx_control_encode", "cyrinx_internal_stream_tx_enqueue", "cyrinx_session_read_tx",
         "cyrinx_stream_tx_prepare", "cyrinx_control_rx_process", "cyrinx_stream_rx_process")
INTERNAL = -9  # CYRINX_STATUS_ERR_INTERNAL
SHIM = """int sim_step = -1; /* which of STEPS fails ... */
int sim_skip = 0;  /* ... after letting this many calls through ... */
int sim_times = 0; /* ... and how often */
int sim_failed = 0;
static int sim_fails(int step) {
    if (step != sim_step || sim_skip-- > 0 || sim_times <= 0)
        return 0;
    sim_times--;
    return ++sim_failed;
}
""" + "".join(f"#define {name}(...) (sim_fails({k}) ? CYRINX_STATUS_ERR_INTERNAL : ({name})(__VA_ARGS__))\n"
              for k, name in enumerate(STEPS))


@pytest.fixture(scope="module")
def fragile(tmp_path_factory):
    folder = tmp_path_factory.mktemp("trouble")
    shutil.copytree(CORE, folder / "source")
    path = folder / "source/cyrinx_link.c"
    text, first = path.read_text(), "static void put16("  # the first function, after everything is included
    assert text.count(first) == 1
    path.write_text(text.replace(first, SHIM + first))
    return Core(build(folder / "built", core_source=folder / "source"))


def talk(library, monkeypatch, phone):
    monkeypatch.setattr(conversation, "Phone", phone)
    room = replace(room_for(4), noise="white", snr_db=30.0, blocked_db=0.0)
    result, _ = conversation.converse(library, room, 4, texts=2, sizes=(600,), pause=(0.5, 2.0))
    assert result["wrong"] == result["extra"] == 0
    assert [m["confirmed"] is not None for m in result["messages"]] == [True] * 5
    return result


@pytest.mark.parametrize("step, skip, times", [
    ("cyrinx_control_encode", 6, 3),  # while both send their first text
    ("cyrinx_internal_stream_tx_enqueue", 0, 2),  # the data frame of the longer message
    ("cyrinx_session_read_tx", 1, 2),
    ("cyrinx_stream_tx_prepare", 100, 1500),
    ("cyrinx_control_rx_process", 1500, 500),
    ("cyrinx_stream_rx_process", 1500, 2000)])
def test_messages_arrive_after_the_link_failed_for_a_while(fragile, monkeypatch, step, skip, times):
    reported = []

    class Phone(conversation.Phone):
        def _check(self, status, what):
            if what == "service" and status == INTERNAL:
                reported.append(status)
            else:
                super()._check(status, what)

    for name, value in dict(sim_step=STEPS.index(step), sim_skip=skip, sim_times=times, sim_failed=0).items():
        C.c_int.in_dll(fragile.lib, name).value = value
    talk(fragile, monkeypatch, Phone)
    assert C.c_int.in_dll(fragile.lib, "sim_failed").value == times
    assert bool(reported) == (STEPS.index(step) >= 3)


@pytest.mark.parametrize("trouble, who, start, seconds", [
    ("app paused", 0, 14, 10), ("app paused", 1, 32, 10), ("microphone off", 0, 32, 10),
    ("speaker silent", 1, 32, 10), ("app stuck", 1, 14, 10)])
def test_messages_arrive_after_one_phone_was_interrupted(monkeypatch, trouble, who, start, seconds):
    phones, interrupted = [], []

    class Phone(conversation.Phone):
        def __init__(self, *args, **settings):
            super().__init__(*args, **settings)
            phones.append(self)
            self.rendered, self.heard = 0, 0  # steps

        def _now(self, steps):
            hit = phones.index(self) == who and start <= steps * conversation.STEP / conversation.SR < start + seconds
            if hit:
                interrupted.append(steps)
            return trouble if hit else None

        def render(self, out):
            now = self._now(self.rendered)
            self.rendered += 1
            if now != "app paused":
                super().render(out)
            if now == "speaker silent":
                out[:] = 0

        def hear(self, sound, busy=False):
            now = self._now(self.heard)
            self.heard += 1
            if now in ("app paused", "microphone off"):
                status = self.lib.cyrinx_link_declare_gap(self.link, C.c_uint64(len(sound)))
                assert status in (0, conversation.FULL)  # full while nothing is serviced
                sound = np.zeros((0, sound.shape[1]))
            return super().hear(sound, busy or now in ("app paused", "app stuck"))

    talk(core(), monkeypatch, Phone)
    assert interrupted
