"""The promoted clock-corrected receiver on the retained 2026-11-30 ladder captures.

Retained-replay evidence, not an over-the-air run: see desk_retained_replay.py. It reads captures
kept outside every checkout ($CYRINX_GARAGE_ARTIFACTS or ~/dev/cyrinx-artifacts/garage), so it
runs only when asked, and is then required to find them:

    CYRINX_RETAINED_REPLAY=1 ./scripts/test-research.sh

Without the variable conftest.py leaves the module uncollected, so scripts/test-research.sh,
which fails on any skip, still passes on a checkout without the archive. With it, an absent
archive is a skip, and test-research.sh then fails.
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
    assert len(results) == 3 * 4 * 2 + 2 * 2


def test_uplink_matches_the_research_decoder(results):
    """Phone to Mac, one Mac microphone: the Moto 22/22 and 46/46 and the Pixel 22/22 and 44/46
    recorded that night, where the released receiver had 10/22 and 0/46 from the Pixel."""
    uplink = {(r["file"].split("-")[1], r["profile"]): r for r in results if r["direction"] == "up"}
    assert {k: (v["promoted"], v["research"]) for k, v in uplink.items()} == {
        ("moto", 14): (22, 22), ("moto", 15): (46, 46), ("pixel", 14): (22, 22), ("pixel", 15): (44, 44)}
