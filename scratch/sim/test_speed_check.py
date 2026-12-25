import json

import pytest

import speed_check

STORED = json.loads(speed_check.STORED.read_text())
SIDES = ("opener", "other")


def message(kind, size, sender, seconds):
    return dict(kind=kind, size=size, sender=sender, pressed=10.0, tries=1, arrived=10.0, confirmed=10.0 + seconds,
                failures=[])


def conversation(seed, hold):
    """One in which everything takes the stored time."""
    messages = [message("cold", 40, end, STORED["cold start"] - 5) for end in (0, 1)]
    messages += [message("text", 40, k % 2, STORED[f"text 40 {SIDES[k % 2]}"]) for k in range(speed_check.TEXTS)]
    for size in speed_check.RUNS[hold]:
        side = (seed + size // 100) % 2
        messages.append(message("long", size, side, STORED[f"long {size} {SIDES[side]}"]))
    made_by = dict(core="checkout", code="abc", sound=14, texts=speed_check.TEXTS, sizes=list(speed_check.RUNS[hold]),
                   pause=[0.5, 20.0], decode=0.0)
    return dict(seed=seed, hold=hold, made_by=made_by, opener=0, started=[0.0, 5.0], wrong=0, extra=0,
                messages=messages)


@pytest.fixture
def rows():
    return {hold: [conversation(seed, hold) for seed in range(speed_check.FIRST, speed_check.END)]
            for hold in speed_check.RUNS}


def chosen(rows, hold, kind, sender=None, every=1):
    return [m for r in rows[hold] for m in r["messages"]
            if m["kind"] == kind and sender in (None, m["sender"])][::every]


def reasons(rows):
    return speed_check.judge(rows, STORED)[1]


def test_the_stored_times_pass(rows):
    assert reasons(rows) == []


@pytest.mark.parametrize("hold, kind, sender, every, seconds", [
    ("still", "text", None, 1, 0.2), ("held", "text", None, 1, 0.2),
    ("still", "text", 0, 1, 0.2), ("held", "text", 1, 1, 0.2),  # only one phone's
    ("still", "text", None, 3, 1.0),  # every third text
    ("still", "long", None, 1, 1.5), ("still", "cold", None, 1, 5.0)])
def test_messages_that_take_longer_fail(rows, hold, kind, sender, every, seconds):
    for m in chosen(rows, hold, kind, sender, every):
        m["confirmed"] += seconds / 10
    assert reasons(rows) == []
    for m in chosen(rows, hold, kind, sender, every):
        m["confirmed"] += seconds
    assert reasons(rows)


def test_long_messages_of_the_phone_that_sent_fewer_of_them_count_too(rows):
    longest = [m for m in chosen(rows, "still", "long") if m["size"] == 10800]
    for k, m in enumerate(longest):
        m["sender"] = int(k < 3)
        m["confirmed"] = m["pressed"] + STORED[f"long 10800 {SIDES[m['sender']]}"]
    assert reasons(rows) == []
    for m in longest[:3]:
        m["confirmed"] += 6
    assert [reason.split(" seconds")[0] for reason in reasons(rows)] == ["still: long 10800 other:"]


def test_a_few_long_messages_that_take_very_long_fail(rows):
    photos = [m for m in chosen(rows, "still", "long") if m["size"] == 10800]
    most = STORED["far slower 10800"] + speed_check.FAR_SLOWER_LONG
    for m in photos[:most]:
        m["confirmed"] += 60
    assert not any("1.5 times as long" in reason for reason in reasons(rows))
    photos[most]["confirmed"] += 60
    assert any("1.5 times as long" in reason for reason in reasons(rows))


@pytest.mark.parametrize("hold, kind", [("still", "cold"), ("still", "text"), ("still", "long"), ("held", "text")])
@pytest.mark.parametrize("change", [dict(confirmed=None), dict(arrived=None), dict(arrived=1000.0), dict(tries=2),
                                    dict(failures=[[2, 0, 11.0]])])
def test_one_message_that_goes_wrong_fails(rows, hold, kind, change):
    chosen(rows, hold, kind)[0].update(change)
    assert reasons(rows)


@pytest.mark.parametrize("what", ["wrong", "extra"])
def test_messages_that_nobody_sent_and_second_copies_fail(rows, what):
    rows["held"][3][what] = 1
    assert reasons(rows)


def test_a_held_phone_may_lose_some_long_messages_but_not_most(rows):
    most = speed_check.END - speed_check.FIRST - speed_check.HELD_LONG
    for r in rows["held"][:most]:
        r["messages"][-1]["confirmed"] = None
    assert reasons(rows) == []
    rows["held"][most]["messages"][-1]["confirmed"] = None
    assert reasons(rows)


def test_many_texts_that_were_late_fail(rows):
    texts = chosen(rows, "still", "text")
    for m in texts[:speed_check.SLOW_TEXTS]:
        m["confirmed"] += 5
    assert not any("over 5 seconds" in reason for reason in reasons(rows))
    texts[speed_check.SLOW_TEXTS]["confirmed"] += 5
    assert any("over 5 seconds" in reason for reason in reasons(rows))


@pytest.mark.parametrize("kind, saved, still_quiet", [("text", 0.2, 0.02), ("long", 1.5, 0.1), ("cold", 4.0, 0.5)])
def test_a_clear_gain_is_named_so_that_it_gets_stored(rows, kind, saved, still_quiet):
    for seconds, named in ((0, False), (still_quiet, False), (saved, True)):
        for m in chosen(rows, "still", kind):
            m["confirmed"] -= seconds
        assert reasons(rows) == []
        gains = speed_check.faster(rows, STORED)
        assert bool(gains) == named
        if named and kind != "cold":  # both phones' and every size's
            assert len(gains) == sum(what.startswith(kind) for what in STORED)
        assert all(line.startswith(kind) for line in gains)


def write(rows, folder):
    for hold, group in rows.items():
        (folder / f"{hold}.jsonl").write_text("".join(json.dumps(r) + "\n" for r in group))


def test_rows_of_another_run_are_refused(rows, tmp_path):
    write(rows, tmp_path)
    assert speed_check.read(tmp_path) == rows
    with pytest.raises(SystemExit, match="not empty"):
        speed_check.play(tmp_path, None, None)

    def refused(changed):
        write(changed, tmp_path)
        with pytest.raises(SystemExit):
            speed_check.read(tmp_path)

    refused(rows | {"held": rows["held"][1:]})
    refused(rows | {"held": rows["still"]})
    first = rows["held"][0]
    for change in (dict(messages=first["messages"][:-1]), dict(made_by=first["made_by"] | {"decode": 1.0}),
                   dict(made_by=first["made_by"] | {"code": "def"})):
        refused(rows | {"held": [first | change] + rows["held"][1:]})


def test_only_a_run_in_which_all_went_well_is_stored(rows, tmp_path, monkeypatch):
    monkeypatch.setattr(speed_check, "STORED", tmp_path / "stored.json")
    next(m for m in chosen(rows, "still", "long") if m["size"] == 10800)["confirmed"] += 60
    speed_check.store(rows)
    expected = STORED | {"far slower 600": 0, "far slower 2000": 0, "far slower 10800": 1}
    assert json.loads(speed_check.STORED.read_text()) == pytest.approx(expected, abs=0.002)
    chosen(rows, "still", "text")[0]["confirmed"] = None
    with pytest.raises(SystemExit, match="Not stored"):
        speed_check.store(rows)


def test_a_second_copy_of_a_message_that_was_sent_again_is_allowed(rows):
    rows["held"][3]["messages"][-1]["tries"] = 2
    rows["held"][3]["extra"] = 1
    assert reasons(rows) == []


def test_nothing_to_measure_fails(rows):
    for r in rows["still"]:
        r["opener"] = None
    assert reasons(rows)
