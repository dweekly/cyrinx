import garage_talks


def test_every_message_of_the_trial_is_in_a_script_and_follows_the_right_one():
    talks = {t["attempt"]: t for t in garage_talks.attempts()}
    assert len(talks) == 20
    sent = sum(len(t["script"]) for t in talks.values())
    assert sent + 40 == len(garage_talks.real_messages()) == 176  # two openings in each attempt
    assert {entry[2] for entry in talks["HQ-1"]["script"]} == {"arrival"}
    assert talks["RQ-1"]["script"][:2] == [(True, 40, "at", 15.33), (True, 40, "receipt", 0.0)]
    assert talks["HQ-2"]["devices"] == "moto-pixel"


def test_the_rooms_have_echoes_as_strong_as_the_garage():
    for seed in range(3):
        room = garage_talks.garage(seed)
        assert garage_talks.ECHO[0] <= garage_talks.early_over_echo(room) <= garage_talks.ECHO[1]
