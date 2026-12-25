import distance_study
import numpy as np
import pytest


@pytest.mark.parametrize("kind", distance_study.ROOMS)
def test_the_phones_are_as_far_apart_as_asked_and_inside_the_room(kind):
    for distance in distance_study.DISTANCES:
        room = distance_study.place(kind, distance, seed=0)
        assert np.linalg.norm(np.subtract(room.source, room.mic)) == pytest.approx(distance)
        for at in (room.source, room.mic):
            assert all(0 < x < s for x, s in zip(at, room.size, strict=True))


def test_a_sound_gets_weaker_with_distance_but_less_so_where_it_echoes():
    def lost(kind):
        near, far = (np.mean([distance_study.loudness(distance_study.place(kind, d, seed)) for seed in range(6)])
                     for d in (0.5, 3.0))
        return near - far
    assert 0 < lost("bare or tiled room") < lost("furnished bedroom") < 20 * np.log10(6)


def test_a_row_counts_only_what_was_confirmed_in_time():
    def row(cold, *others):
        return dict(started=[0.0, 5.0], messages=[dict(kind="cold", confirmed=c) for c in cold]
                    + [dict(kind="text", confirmed=c) for c in others])
    assert distance_study.outcome(row((20.0, 30.0), 40.0, 50.0, 60.0, 90.0)) == (True, True, True, True)
    assert distance_study.outcome(row((20.0, 66.0), 40.0, None, None, 90.0)) == (False, False, False, True)
