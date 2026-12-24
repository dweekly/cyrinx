"""compare.py runs two different cores on one sound, and counts what changed the right way round."""
import re

import numpy as np

import compare
import rooms
from core import CORE, build


def cores(folder, name, value):
    """Compare this core with one where the desk receiver's pilot limit `name` is `value`."""
    old = folder / "old"
    old.mkdir()
    for path in CORE.rglob("*.[ch]"):
        copy = old / path.relative_to(CORE)
        copy.parent.mkdir(parents=True, exist_ok=True)
        copy.write_text(path.read_text())
    bulk = old / "cyrinx_bulk.c"
    text, count = re.subn(rf"(#define CYRINX_PILOT_RESIDUAL_LIMIT_{name}) \S+", rf"\1 {value}", bulk.read_text())
    assert count == 1
    bulk.write_text(text)
    compare.open_cores([str(build(folder / "a", core_source=old)), str(build(folder / "b"))])


def test_a_dead_tone_spoils_the_frame_only_without_the_limit(tmp_path):
    """Through the Pixel's speaker, which is nearly silent near 21 kHz."""
    cores(tmp_path, "FLOOR", "1e9")  # so high that nothing is limited
    rows = [row for seed in (6, 7) for row in compare.run((seed, ("still", 0.0), 13, "pixel2mac"))]
    old, new = (sum(row["ok"][i] for row in rows) for i in (0, 1))
    assert new > old + 30  # 116 against 44 of 128
    assert all(row["wrong"] == [0, 0] for row in rows)


def test_a_loud_burst_still_counts(tmp_path):
    """The limit follows the symbol's median, so a burst that spoils most pilots still says so. Counting each
    pilot as at most 1 whatever the others did loses blocks in these rooms."""
    cores(tmp_path, "MEDIANS", "0.0")
    still = ("still", 0.0)
    cells = ((61210, still, 13, "mac2pixel"), (61216, still, 12, "mac2pixel"), (61210, still, 15, "mac2pixel"))
    burst = [compare.run(cell)[1] for cell in cells]
    assert {row["sound"] for row in burst} == {"burst"}
    old, new = (sum(row["ok"][i] for row in burst) for i in (0, 1))
    assert new > old + 7  # 63 against 48 of 97


def test_the_burst_is_inside_the_frame_and_as_loud_as_asked_for():
    x = np.sin(np.arange(rooms.LEAD + 200_000) * 0.3)
    added = compare.with_burst(x, 190_000, 5) - x
    where = np.flatnonzero(added)
    assert len(where) == where[-1] - where[0] + 1 == compare.BURST_SAMPLES
    assert rooms.LEAD + 0.35 * 190_000 <= where[0] <= rooms.LEAD + 0.65 * 190_000
    level = np.sqrt(np.mean(added[where] ** 2)) / np.sqrt(0.5)
    assert abs(level - compare.BURST_LEVEL) < 0.1


def test_the_table_counts_better_and_worse_from_old_to_new():
    row = dict(seed=1, sound="burst", devices="flat", profile=14, blocks=11, wrong=[0, 1])
    text = compare.table([row | dict(ok=[3, 11]), row | dict(ok=[11, 10]), row | dict(ok=[4, 4])])
    assert "| 1 to 1 of 3 | 18 to 25 of 33 | 1 | 1 |" in text
    assert text.endswith("0 old, 3 new.")
