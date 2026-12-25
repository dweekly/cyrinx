import copy
import json

import pytest

import speed_check

STORED = json.loads(speed_check.STORED.read_text())


def message(kind, size, sender, seconds):
    return dict(kind=kind, size=size, sender=sender, pressed=10.0, tries=1, arrived=None, failures=[],
                confirmed=None if seconds is None else 10.0 + seconds)


def conversation(seed, hold):
    """One in which everything takes the stored time."""
    messages = [message("cold", 40, end, STORED["cold start"] - 5) for end in (0, 1)]
    messages += [message("text", 40, k % 2, STORED[f"text 40 {('opener', 'other')[k % 2]}"]) for k in range(8)]
    for size in map(int, speed_check.RUNS[hold]):
        side = (seed + size // 100) % 2
        messages.append(message("long", size, side, STORED[f"long {size} {('opener', 'other')[side]}"]))
    return dict(seed=seed, hold=hold, opener=0, started=[0.0, 5.0], wrong=0, messages=messages)


@pytest.fixture
def rows():
    return {hold: [conversation(seed, hold) for seed in range(speed_check.FIRST, speed_check.END)]
            for hold in speed_check.RUNS}


def slower(rows, hold, kind, seconds, every=1):
    worse = copy.deepcopy(rows)
    chosen = [m for r in worse[hold] for m in r["messages"] if m["kind"] == kind][::every]
    for m in chosen:
        m["confirmed"] = None if seconds is None else m["confirmed"] + seconds
    return speed_check.judge(worse, STORED)[1]


def test_the_stored_times_pass(rows):
    assert speed_check.judge(rows, STORED)[1] == []


@pytest.mark.parametrize("hold, kind, seconds", [
    ("still", "text", 0.2), ("held", "text", 0.2), ("still", "long", 1.5), ("still", "cold", 5.0)])
def test_messages_that_take_longer_fail(rows, hold, kind, seconds):
    assert slower(rows, hold, kind, seconds)
    assert not slower(rows, hold, kind, seconds / 10)


@pytest.mark.parametrize("hold, kind", [("still", "cold"), ("still", "text"), ("still", "long"), ("held", "text")])
def test_one_lost_message_fails(rows, hold, kind):
    assert any("1 of " in reason for reason in slower(rows, hold, kind, None, every=1000))


def test_a_lost_long_message_of_a_held_phone_is_only_reported(rows):
    assert slower(rows, "held", "long", None, every=1000) == []


def test_many_slow_texts_fail_even_when_the_typical_one_is_quick(rows):
    assert slower(rows, "still", "text", 5.0, every=8) == []
    assert slower(rows, "still", "text", 5.0, every=5)


def test_bytes_that_nobody_sent_fail(rows):
    rows["held"][3]["wrong"] = 1
    assert speed_check.judge(rows, STORED)[1]


def test_a_missing_room_stops_it(rows, tmp_path):
    for hold, group in rows.items():
        (tmp_path / f"{hold}.jsonl").write_text("".join(json.dumps(r) + "\n" for r in group))
    assert speed_check.read(tmp_path) == rows
    (tmp_path / "held.jsonl").write_text(json.dumps(rows["held"][0]) + "\n")
    with pytest.raises(SystemExit):
        speed_check.read(tmp_path)
