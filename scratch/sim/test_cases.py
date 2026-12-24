"""The smallest conditions the studies found that break the modem, and neighbours it survives.

SIMULATED. A case under "breaks" is a known defect, not wanted behaviour. When a receiver change
fixes one its test fails here: move the case to "survives", so that it stays fixed.
"""
import json
from pathlib import Path as File

import pytest

from attribute import stage
from channel import Channel, Path, render
from core import core

CASES = json.loads((File(__file__).parent / "cases.json").read_text())


def channel_of(case):
    return Channel(tuple(Path(**p) for p in case["paths"]), case["snr_db"], case.get("ppm", 0.0), case["seed"])


def name(case):
    return case["name"]


@pytest.mark.parametrize("case", CASES["breaks"], ids=name)
def test_known_failure_is_still_there_and_still_has_the_same_cause(case):
    found = stage(case["profile"], channel_of(case), case["seed"])
    assert found != "none", "this now decodes whole: move the case to 'survives' in cases.json"
    assert found == case["stage"]


@pytest.mark.parametrize("case", CASES["survives"], ids=name)
def test_a_condition_the_modem_survives_stays_survived(case):
    wave, payload = core().encode(case["profile"], case["seed"])
    x = render(wave, channel_of(case))
    for receiver in (core().batch, core().stream):
        got = receiver(case["profile"], x, payload)
        assert got.full, f"{receiver.__name__}: {got.ok} of {got.blocks} blocks"
