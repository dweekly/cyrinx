"""Synthetic checks of direct_path.py: known geometry, weak direct sound, clock offsets, missing sweeps."""
import json

import numpy as np
import pytest

pytest.importorskip("scipy")
import direct_path as dp  # noqa: E402

TRUE = {("mac", "pixel"): 0.60, ("mac", "moto"): 0.22, ("pixel", "moto"): 0.40, ("moto", "pixel"): 0.40}
ECHO_S = {("mac", "pixel"): 0.0102, ("mac", "moto"): 0.003, ("pixel", "moto"): 0.0061, ("moto", "pixel"): 0.0047}
PPM = {"pixel": 18.0, "moto": -11.0}


def synthesize(folder, spec, direct, rng, drop=None):
    """`direct` maps a path to its direct amplitude; the echo has amplitude 1."""
    offset = {"pixel": 5.13, "moto": 5.31}
    n = 24 * dp.SR
    for r in dp.PHONES:
        # Delays are applied on the Mac's clock, then the recording is resampled to the phone's.
        f = np.fft.rfftfreq(n, 1 / dp.SR)
        total = np.zeros(len(f), complex)
        for t in dp.DEVICES:
            w = np.zeros(n)
            for tag, cell, at, _ in dp.items(spec, t):
                if (t, tag) != drop:
                    a = at + 2 * dp.SR
                    w[a:a + cell[1]] += dp.chirp(cell)
            d = dp.SELF_M if t == r else TRUE[(t, r)]
            taps = [(0.0, 1.0)] if t == r else [(0.0, 0.05 * direct[(t, r)]), (ECHO_S[(t, r)], 0.05)]
            # A phone's play start is its own; the shift cancels in the two-way distance.
            play = {"mac": 0.21, "pixel": 0.0, "moto": 0.034}[t]
            for lag, g in taps:
                tau = offset[r] - 2 + play + d / dp.C + lag
                total += np.fft.rfft(w) * np.exp(-2j * np.pi * f * tau) * g
        x = np.fft.irfft(total * (f < 20000), 2 * n * 2)[:4 * n] * 4   # 4x oversampled for the resampler
        x = np.interp(np.arange(23 * dp.SR) / (1 + PPM[r] * 1e-6) * 4, np.arange(len(x)), x)
        x += rng.normal(0, 3e-5, len(x))
        pcm = np.clip(x * 32767, -32767, 32767).round().astype("<i2")
        np.repeat(pcm[:, None], 2, 1).tofile(folder / f"rx-{r}.pcm")
    return {"spec": spec}


def one_spec(tmp_path):
    out = tmp_path / "plan.json"
    dp.plan(type("A", (), dict(out=out, seed=3, repeats=1))())
    return json.loads(out.read_text())["runs"][0]


def test_weak_direct_paths_and_distances(tmp_path):
    spec = one_spec(tmp_path)
    direct = {("mac", "pixel"): 0.42, ("mac", "moto"): 1.6, ("pixel", "moto"): 0.8, ("moto", "pixel"): 0.25}
    rows, _ = dp.score_run(tmp_path, synthesize(tmp_path, spec, direct, np.random.default_rng(1)))
    far = [r for r in rows if r["tx"] != r["rx"]]
    assert all(r["valid"] and r["settled"] for r in far)
    for r in far:
        path = (r["tx"], r["rx"])
        assert abs(r["direct_over_reflection"] - direct[path]) < 0.08 * direct[path], r
        assert abs(r["early_over_echo"] - direct[path]) < 0.08 * direct[path], r
        assert abs(r["reflection_lag_ms"] - ECHO_S[path] * 1e3) < 0.1, r
        # Only a direct sound under half the echo fools the ranging rule; under 0.35, PR #231's.
        assert (r["t_env50"] - r["t_ref"] > dp.LATE) == (direct[path] < 0.5), r
        if r["tag"] == "frame/4096" and path != ("mac", "pixel"):
            assert (r["t_p14"] - r["t_ref"] > dp.LATE) == (direct[path] < 0.35), r
    clock = dp.clocks(rows)
    assert abs(clock[(0, "pixel")]["ppm"] - 18) < 1 and abs(clock[(0, "moto")]["ppm"] + 11) < 1
    assert all(abs(c["mid_residual"]) < 1 for c in clock.values())
    for g in dp.geometry(rows, clock):
        assert abs(g["d_t_ref"] - 0.40) < 0.01, g
        assert abs(g["mac_pixel_minus_moto_t_ref"] - 0.38) < 0.015, g
        assert g["mac_pixel_minus_moto_t_strongest"] > 3.5, g      # echo 10.2 ms late: caught by the triangle


def test_missing_sweep_is_not_a_measurement(tmp_path):
    spec = one_spec(tmp_path)
    direct = dict.fromkeys(TRUE, 0.8)
    facts = synthesize(tmp_path, spec, direct, np.random.default_rng(2), drop=("mac", "wide/4096"))
    rows, _ = dp.score_run(tmp_path, facts)
    for r in rows:
        assert r["valid"] == ((r["tx"], r["tag"]) != ("mac", "wide/4096")), r


def test_single_path_has_no_reflection():
    x = np.zeros(48000)
    x[20000:24096] = dp.chirp(dp.PROBE) * 0.1
    x += np.random.default_rng(0).normal(0, 1e-4, len(x))
    r = dp.analyse(x, dp.PROBE, 20000)
    assert r["valid"] and abs(r["t_ref"] - 20000) < 0.2
    assert r["direct_over_reflection"] is None or r["direct_over_reflection"] > 20


def test_plan_is_balanced(tmp_path):
    out = tmp_path / "plan.json"
    dp.plan(type("A", (), dict(out=out, seed=20261223, repeats=10))())
    runs = json.loads(out.read_text())["runs"]
    assert len(runs) == 20
    for rep in range(10):
        a, b = runs[2 * rep], runs[2 * rep + 1]
        assert {a["volume"], b["volume"]} == {"found", "lower"}
        assert (a["tx_order"], a["cell_order"]) == (b["tx_order"], b["cell_order"])
    first = [tuple(r["cell_order"][0]) for r in runs[::2]]
    assert all(first.count(c) in (1, 2) for c in dp.CELLS)
