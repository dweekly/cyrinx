"""The promoted clock-corrected receiver on the retained 2026-11-30 ladder captures.

Retained-replay evidence, not an over-the-air run: see desk_retained_replay.py. Skips only when
the captures are not in the archive directory ($CYRINX_GARAGE_ARTIFACTS or
~/dev/cyrinx-artifacts/garage), which is outside every checkout.
"""

import pytest


@pytest.fixture(scope="module")
def results(codec):
    replay = pytest.importorskip("desk_retained_replay")
    archive = replay.archive_dir()
    absent = replay.missing(archive)
    if absent:
        pytest.skip(f"the retained 2026-11-30 ladder captures are not in {archive} "
                    f"(missing {', '.join(absent)}); this replay needs that archive")
    return replay.replay(archive)


def test_both_microphones_recover_every_block_where_the_research_decoder_did(results):
    """Pixel 63 cm with both microphones: 42/42, 84/84 and 64/64 recorded that night; the Moto
    20 cm recovered every block on every arrangement."""
    for r in results:
        if r["mics"].startswith("both") or r["file"].startswith("ladder-moto"):
            assert r["research"] == r["scheduled"], r  # what the ladder recorded
            assert r["promoted"] == r["scheduled"], r


def test_every_registered_cell_is_replayed(results):
    cells = {(r["file"].split("-")[1], r["direction"], r["profile"]) for r in results}
    assert {p for _, _, p in cells} == {11, 12, 13, 14, 15}
    assert len(results) == 3 * 4 * 2 + 2
