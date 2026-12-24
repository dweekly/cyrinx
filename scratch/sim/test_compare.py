"""compare.py runs two different cores on one sound, and counts what changed the right way round."""
import re

import numpy as np

import compare
import rooms
from core import CORE, build


def test_the_two_cores_are_really_different_and_see_the_same_sound(tmp_path):
    """The old core here is this one with the desk receiver's limit on pilot outliers switched off, so
    through the Pixel's speaker it must do worse, and nothing else may change."""
    old = tmp_path / "old"
    old.mkdir()
    for path in CORE.rglob("*.[ch]"):
        copy = old / path.relative_to(CORE)
        copy.parent.mkdir(parents=True, exist_ok=True)
        copy.write_text(path.read_text())
    bulk = old / "cyrinx_bulk.c"
    text, count = re.subn(r"(#define CYRINX_PILOT_RESIDUAL_LIMIT_FLOOR) 1\.0", r"\1 1e9", bulk.read_text())
    assert count == 1
    bulk.write_text(text)
    compare.open_cores([str(build(tmp_path / "a", core_source=old)), str(build(tmp_path / "b"))])
    rows = [row for seed in (6, 7) for row in compare.run((seed, ("still", 0.0), 13, "pixel2mac"))]
    assert all(old <= new for old, new in (row["ok"] for row in rows))
    assert any(old < new for old, new in (row["ok"] for row in rows))
    assert all(row["wrong"] == [0, 0] for row in rows)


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
