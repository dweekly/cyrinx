"""Deterministic tests for the C3-11 bootstrap bearer harness. No artifacts or hardware needed."""

import functools
import json
import math
import os
import sys

import numpy as np
import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dcss  # noqa: E402
import mfsk_stream as ms  # noqa: E402
import spike  # noqa: E402

CLEAN = {"id": "test-clean", "kind": "awgn", "snr_db": 40, "required": False, "ppm": 0}
NOISY = {"id": "test-noisy", "kind": "awgn", "snr_db": 30, "required": False}


def test_crc16_matches_ccitt_false_check_value():
    assert dcss.crc16_ccitt(b"123456789") == 0x29B1


def test_dcss_symbol_table_is_circular_shift_of_base_chirp():
    f0, f1 = dcss.LEGACY_BAND
    table = dcss.symbol_table(f0, f1)
    base = dcss.base_chirp(f0, f1)
    for s in (0, 1, 77, 255):
        assert np.array_equal(table[s], np.roll(base, -s))


def test_dcss_frame_geometry_matches_swift_accounting():
    c = dcss.DCSSConfig((2000.0, 15000.0))
    assert len(c.pre) == 2 * 127 * 4
    # header: (7 + 2) symbols; body: (message + CRC32 + 2-byte prefix) symbols
    assert dcss.frame_samples(c, 16) == 1016 + 9 * 256 + (16 + 4 + 2) * 256
    assert len(dcss.modulate(c, bytes(16))) == dcss.frame_samples(c, 16)


def test_mfsk_airtime_excludes_trailing_pad():
    assert ms.frame_samples(16) == 5760 + 2400 + 8 * 5760
    full = ms.mfsk.modulate(bytes(16))
    assert len(full) == ms.frame_samples(16) + int(0.1 * ms.SR)


def aligned_stream(name, msg, seed, snr_db=40, lead=8000):
    """Frame at a sample index on the legacy 8-sample coarse grid, identity channel, white noise."""
    tx = spike.tx_frame(name, msg)
    x = np.concatenate([np.zeros(lead), tx, np.zeros(spike.SR)])
    sigma = math.sqrt(0.125 / 10 ** (snr_db / 10))
    return x + np.random.default_rng(seed).standard_normal(len(x)) * sigma


def test_every_configuration_delivers_every_class_on_a_clean_aligned_channel():
    for cls, n in spike.CLASSES.items():
        msg = bytes((7 * i + n) & 0xFF for i in range(n))
        for name in spike.CONFIGS:
            rx = aligned_stream(name, msg, 5)
            rcv = spike.run_receiver(name, rx, spike.chunk_sizes(len(rx), 5))
            assert [d[0] for d in rcv.deliveries] == [msg], (name, cls)
            assert abs(rcv.deliveries[0][1] - 8000) <= 48, (name, cls)
            assert spike.genie(name, rx, 8000, n) == msg


def test_genie_decode_round_trips_through_make_stream():
    msg = bytes(range(16))
    for name in spike.CONFIGS:
        rx, t_start, _, _ = spike.make_stream(CLEAN, name, msg, 5)
        assert spike.genie(name, rx, int(round(t_start)), 16) == msg, name


def test_legacy_preamble_main_lobe_is_narrower_than_the_coarse_step():
    """Finding recorded by this spike: the legacy coarse search (step 8, gate 0.26)
    sees the preamble only when a grid point falls within about +-2 samples of it."""
    for band in (dcss.LEGACY_BAND, (2000.0, 15000.0)):
        p = dcss.preamble(*band)
        x = np.concatenate([np.zeros(16), p, np.zeros(16)])
        rho = [np.dot(x[16 + k:16 + k + len(p)], p) / np.sqrt(np.sum(x[16 + k:16 + k + len(p)] ** 2) * np.sum(p ** 2))
               for k in range(-4, 5)]
        above = [k - 4 for k, r in enumerate(rho) if r >= dcss.SYNC_THRESHOLD * 0.5]
        assert len(above) <= 3 and max(abs(k) for k in above) <= 2, (band, above)


def test_streaming_mfsk_agrees_with_batch_decoder():
    msg = bytes(range(16))
    rx, *_ = spike.make_stream(NOISY, "mfsk", msg, 9)
    batch, crc = ms.mfsk.demodulate(rx, 16)
    rcv = spike.run_receiver("mfsk", rx, spike.chunk_sizes(len(rx), 9))
    assert crc and batch == msg
    assert [d[0] for d in rcv.deliveries] == [msg]


def test_small_chunks_reproduce_whole_buffer_deliveries():
    msg = bytes(range(16))
    for name in spike.CONFIGS:
        rx = aligned_stream(name, msg, 21, snr_db=20, lead=8008)
        whole = spike.run_receiver(name, rx, [len(rx)])
        small = spike.run_receiver(name, rx, spike.chunk_sizes(len(rx), 21, 1, 64))
        assert [(d[0], d[1]) for d in whole.deliveries] == [(d[0], d[1]) for d in small.deliveries], name
        assert len(whole.deliveries) == 1, name


def test_receivers_deliver_nothing_on_noise():
    x = np.random.default_rng(3).standard_normal(10 * spike.SR) * 0.01
    for name in spike.CONFIGS:
        assert spike.run_receiver(name, x, spike.chunk_sizes(len(x), 3)).deliveries == []


def test_wilson_and_attempt_count():
    assert spike.wilson_lower(0, 100) == 0.0
    assert abs(spike.wilson_lower(100, 100) - 0.963) < 1e-3
    assert spike.n99(0.0) == math.inf
    assert spike.n99(0.963) == 2
    assert spike.n99(0.5) == 7


def test_seed_derivation_is_frozen():
    assert spike.trial_seed("x", "beacon", 0) == spike.trial_seed("x", "beacon", 0)
    assert spike.trial_seed("x", "beacon", 0) != spike.trial_seed("x", "beacon", 1)


def test_preregistration_constants_match_harness():
    with open(os.path.join(HERE, "preregistration.json")) as fh:
        pre = json.load(fh)
    assert pre["seeds"]["master_seed"] == spike.MASTER_SEED
    assert {k: v["payload_bytes"] for k, v in pre["message_classes"].items()} == spike.CLASSES
    assert {k: v["trials_per_cell"] for k, v in pre["message_classes"].items()} == spike.TRIALS
    assert pre["challenger"]["waveform"]["band_configurations"]["dcss-legacy-band"] == list(dcss.LEGACY_BAND)
    assert ms.THRESHOLD == 0.20 and dcss.SYNC_THRESHOLD == 0.52


def test_resumed_coarse_scan_matches_the_legacy_full_rescan():
    """The port resumes its coarse scan; the Swift receiver rescans from sample 0 on
    every call. Both must deliver the same frames at the same indices."""
    orig = dcss.DCSSReceiver._find_lock

    def full_rescan(self):
        self.resume = 0
        return orig(self)

    noisy = {"id": "test-resume", "kind": "synth", "profile": "synth-near-m2p", "snr_db": 20, "required": False}
    for name in ("dcss-legacy-band", "dcss-in-band"):
        for seed in (1, 2, 3, 4):
            msg = bytes(range(16))
            rx, *_ = spike.make_stream(noisy, name, msg, seed)
            sizes = spike.chunk_sizes(len(rx), seed, 1, 512)
            a = [(d[0], d[1]) for d in spike.run_receiver(name, rx, sizes).deliveries]
            dcss.DCSSReceiver._find_lock = full_rescan
            try:
                b = [(d[0], d[1]) for d in spike.run_receiver(name, rx, sizes).deliveries]
            finally:
                dcss.DCSSReceiver._find_lock = orig
            assert a == b, (name, seed)


def test_mfsk_delivers_on_the_frames_final_sample():
    tx = spike.tx_frame("mfsk", bytes(range(16)))
    rcv = ms.MFSKReceiver()
    rcv.ingest(np.concatenate([np.zeros(4000), tx]))
    assert [d[0] for d in rcv.deliveries] == [bytes(range(16))]


def test_dcss_lock_count_does_not_depend_on_chunking():
    for name in ("dcss-legacy-band", "dcss-in-band"):
        rx = aligned_stream(name, bytes(range(16)), 5)
        whole = spike.run_receiver(name, rx, [len(rx)])
        small = spike.run_receiver(name, rx, [256] * (len(rx) // 256 + 1))
        assert whole.locks == small.locks == 1, name


def test_dcss_genie_keeps_the_header_shift_search():
    c = spike.cfg("dcss-in-band")
    w = spike.tx_frame("dcss-in-band", bytes(range(16)))
    L = len(c.pre)
    shifted = np.concatenate([np.zeros(1000), w[:L], np.zeros(1), w[L:], np.zeros(4000)])
    assert dcss.genie_decode(c, shifted, 1000) == bytes(range(16))


def test_incomplete_evidence_selects_the_incumbent_with_a_stop_reason():
    cells = [{"id": "only", "kind": "awgn", "snr_db": 10, "required": True, "classes": ["beacon"]}]
    rows = [{"cell": "only", "class": "beacon", "trial": i, "config": n, "ok": n != "mfsk", "wrong": 0,
             "n_deliveries": 1, "latency_ms": 10.0, "genie_ok": True}
            for i in range(100) for n in spike.CONFIGS]
    table = spike.aggregate(rows, cells)
    d = spike.decide(table, rows, [], [], cells)
    assert d["selected"] == "mfsk" and d["decision_step"] == "4" and d["stop_reason"] == "incomplete"
    assert d["missing_evidence_count"] > 0
    for name in spike.CONFIGS:
        assert d["per_config"][name]["E2"] == "untested"
        assert d["per_config"][name]["meets_bar"] is False
    json.dumps(list(table.values()), allow_nan=False)


class _FakeClock:
    """Stands in for the time module; it moves only when something sleeps."""

    def __init__(self):
        self.now = 0.0

    def time(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class _FakePool:
    """Runs each job on its own simulated worker, where a job's argument is how long it takes."""

    def __init__(self, clock):
        self.clock = clock

    def apply_async(self, _timed, args):
        ((_fn, seconds),) = args
        done_at, clock = self.clock.now + seconds, self.clock

        class Result:
            def ready(self):
                return clock.now >= done_at

            def get(self):
                return done_at, None
        return Result()


def test_drain_records_what_finished_and_stops_at_the_deadline(monkeypatch):
    clock = _FakeClock()
    monkeypatch.setattr(spike, "time", clock)

    def drain(durations, deadline, recording=0.0):
        got = []

        def on_done(_kind, key, _out):
            got.append(key)
            clock.sleep(recording)
        clock.now = 0.0
        jobs = [("x", name, None, seconds) for name, seconds in durations.items()]
        return spike._drain(_FakePool(clock), jobs, deadline, on_done), got

    # s1 finishes while s0 is being recorded, and recording outlasts the deadline: both count.
    assert drain({"s0": 0.0, "s1": 0.25}, 0.4, recording=0.5) == (False, ["s0", "s1"])
    # A worker that finishes after the deadline is not recorded, even if its result is ready
    # by the time the drain looks.
    assert drain({"s0": 0.0, "s1": 0.45}, 0.4, recording=0.5) == (True, ["s0"])
    # The drain stops at the deadline instead of waiting for a worker that is still running.
    assert drain({"s0": 0.0, "s1": 9.0}, 0.4) == (True, ["s0"])
    assert clock.now == pytest.approx(0.4)


def test_drain_with_real_workers_and_reading_a_cut_off_record(tmp_path):
    from multiprocessing import get_context
    pool = get_context("spawn").Pool(2)
    got, late_got = [], []
    try:
        late = spike._drain(pool, [("x", ["a"], spike.hash_str, "a")], spike.time.time() - 1.0,
                            lambda *a: late_got.append(a))
        # The deadline only stops a hang; the drain returns as soon as both jobs are done.
        ok = spike._drain(pool, [("x", [n], spike.hash_str, n) for n in ("s0", "s1")],
                          spike.time.time() + 600.0, lambda *a: got.append(a))
    finally:
        pool.terminate()
        pool.join()
    assert late is True and late_got == []
    assert ok is False and sorted(got) == [("x", [n], spike.hash_str(n)) for n in ("s0", "s1")]
    (tmp_path / "records.jsonl").write_text('{"kind": "fa", "key": ["c", "n"], "out": 1}\n{"kind": "tr')
    assert spike.read_records(str(tmp_path)) == {("fa", '["c", "n"]'): 1}


def test_a_run_with_no_recordings_and_no_time_publishes_an_incomplete_run(tmp_path, monkeypatch):
    """The real entry point: setup, schedule, deadline, report and publication by rename."""
    monkeypatch.setattr(spike, "ARTIFACTS", str(tmp_path / "none"))
    monkeypatch.setenv("CYRINX_GARAGE_ARTIFACTS", str(tmp_path / "none"))
    spike.run(1, deadline_s=0, results=str(tmp_path / "res"))
    (run,) = (tmp_path / "res").iterdir()
    assert run.name.startswith("run-") and not (run / "records.jsonl").exists()
    d = json.loads((run / "decision.json").read_text())
    m = json.loads((run / "manifest.json").read_text())
    assert d["selected"] == "mfsk" and d["stop_reason"] == "incomplete" and m["trials"] == 0
    assert len(m["missing_inputs"]) == 6 + len(spike.LADDERS)


def test_only_the_frozen_ladder_recordings_join_the_bulk_corpus(tmp_path, monkeypatch):
    monkeypatch.setattr(spike, "ARTIFACTS", str(tmp_path))
    np.savez(tmp_path / (spike.LADDERS[0] + ".npz"), a=np.zeros(4), b=np.zeros((2, 2)))
    np.savez(tmp_path / "ladder-later-20261201T000000.npz", a=np.zeros(4))
    assert spike.fa_corpus_info()[1] == [(spike.LADDERS[0], "a")]
    assert spike.LADDERS == sorted(spike.LADDERS) and len(spike.LADDERS) == 37   # corpus order as frozen


def test_report_inputs_come_from_the_run_not_this_machine(tmp_path, monkeypatch):
    monkeypatch.setattr(spike, "ARTIFACTS", str(tmp_path / "none"))
    assert not any("input file" in m for m in spike.completeness([], [], [], [], None, []))
    tasks, meta = spike.fa_tasks()                         # no archive at all: no crash, no room-tone task
    assert meta["retained_room_tone_arrays"] == 0 and all(c != "retained-room-tone" for c, _ in tasks)
    # a manifest from before missing_inputs was recorded: what it hashed is what the run had
    run = tmp_path / "run"
    run.mkdir()
    hashed = {s + ".npz": "0" for s in spike.CROSSCAL + [spike.SELFCAL] + spike.LADDERS}
    (run / "manifest.json").write_text(json.dumps({"stop_reason": None, "input_sha256": hashed}))
    (run / "cell_list.json").write_text("[]")
    (run / "chunk_invariance.json").write_text("[]")
    (run / "false_acquisition.json").write_text(json.dumps({"meta": meta, "segments": []}))
    import gzip
    gzip.open(run / "trials.jsonl.gz", "wt").close()
    spike.report(str(run))
    missing = json.loads((run / "decision.json").read_text())["missing_evidence"]
    assert missing and not any("input file" in m for m in missing)


def test_mfsk_ignores_roundoff_in_silent_windows():
    """Leading and trailing digital silence: whole-buffer ingest must deliver the clean beacon as
    one-sample chunks do (an FFT roundoff dot product over a silent window once read as a
    correlation of 0.89)."""
    rx = np.concatenate([np.zeros(16000), spike.tx_frame("mfsk", bytes(range(16))), np.zeros(48000)])
    whole = spike.run_receiver("mfsk", rx, [len(rx)])
    assert [d[0] for d in whole.deliveries] == [bytes(range(16))]


def test_clock_offset_is_exact_for_both_candidates():
    """Both candidates get exactly the cell's offset, whatever their stream lengths."""
    cell = {"id": "clock", "kind": "synth", "profile": "synth-near-m2p", "snr_db": 20, "ppm": 60}
    msg = bytes(range(16))
    for name in ("dcss-in-band", "mfsk"):
        _, t_start, t_end, ppm = spike.make_stream(cell, name, msg, 3)
        assert ppm == 60
        n_frame = len(spike.tx_frame(name, msg)) if name != "mfsk" else ms.frame_samples(len(msg))
        assert abs((t_end - t_start) / n_frame - 1.00006) < 1e-12, name


def test_completeness_flags_a_frozen_link_with_no_cells(monkeypatch):
    """Needs no recordings: the channel map is stubbed with every frozen link but the ones
    removed, as a capture that is absent or silent would leave it."""
    for gone in ("evening-run1-p2m", "2p5ft-run1-m2p"):
        present = {link: {} for link in spike.FROZEN_LINKS if link != gone}
        monkeypatch.setattr(spike, "channels", lambda present=present: present)
        cells = spike.cell_list()
        assert all(c.get("link") != gone for c in cells)  # nothing scheduled on the absent link
        missing = spike.completeness([], [], [], cells)
        assert sum(gone in m for m in missing) == 3, gone


def test_an_observed_violation_is_not_reported_as_untested():
    cells = [{"id": "only", "kind": "awgn", "snr_db": 10, "required": True, "classes": ["beacon"]}]
    rows = [{"cell": "only", "class": "beacon", "trial": i, "config": n, "ok": True, "wrong": 0,
             "n_deliveries": 1, "latency_ms": 10.0, "genie_ok": True}
            for i in range(100) for n in spike.CONFIGS]
    ci = [{"cell": "synth-near-m2p-snr20", "trial": 0, "config": n, "mode": "small", "whole": [],
           "chunked": [["00", 1]], "equal": False, "n_chunks": 2} for n in spike.CONFIGS]
    d = spike.decide(spike.aggregate(rows, cells), rows, [], ci, cells)
    for name in spike.CONFIGS:
        assert d["per_config"][name]["E4"] is False
        assert d["per_config"][name]["E2"] == "untested"


def test_interfering_tone_is_sampled_on_the_receiver_clock():
    """The tone is in the room, so at -30 ppm the receiver sees it at f / (1 - 30e-6), as it sees the
    frame; on the nominal timeline it drifts about 1.4 rad per second from that."""
    cell = {"id": "itf", "kind": "awgn", "snr_db": 20, "required": False, "ppm": -30}
    msg = bytes(range(16))
    rx_tone, *_ = spike.make_stream(dict(cell, interferer_hz=7300), "mfsk", msg, 35)
    rx, *_ = spike.make_stream(cell, "mfsk", msg, 35)
    d = rx_tone - rx
    k = np.arange(len(d))
    on = abs(np.dot(d, np.exp(-2j * np.pi * 7300 * k / (spike.SR * (1 - 30e-6)))))
    nominal = abs(np.dot(d, np.exp(-2j * np.pi * 7300 * k / spike.SR)))
    assert on > 0.99 * np.max(np.abs(d)) * len(d) / 2 and nominal < 0.9 * on


def test_retained_room_tone_is_resampled_with_the_frame(monkeypatch):
    """Room tone is in the room too, so at -30 ppm the receiver sees a 5 kHz tone at 5000 / (1 - 30e-6)."""
    k = np.arange(spike.SR)
    tone = np.sin(2 * np.pi * 5000 * k / spike.SR)        # whole cycles: tiles seamlessly
    for t, name in ((tone, "with"), (np.zeros(spike.SR), "without")):
        monkeypatch.setattr(spike, "channels", lambda t=t: {"l": {"ir": np.array([1.0]), "main_tap": 0, "tone": t}})
        cell = {"id": "m", "kind": "measured", "link": "l", "att_db": 0, "ppm": -30}
        if name == "with":
            rx_tone, *_ = spike.make_stream(cell, "mfsk", bytes(range(16)), 7)
        else:
            rx, *_ = spike.make_stream(cell, "mfsk", bytes(range(16)), 7)
    d = rx_tone - rx
    n = np.arange(len(d))
    on = abs(np.dot(d, np.exp(-2j * np.pi * 5000 * n / (spike.SR * (1 - 30e-6)))))
    nominal = abs(np.dot(d, np.exp(-2j * np.pi * 5000 * n / spike.SR)))
    assert on > 0.99 * len(d) / 2 and nominal < 0.9 * on


def _crosscal(path, p2m_tone):
    np.savez(path, mac_to_phone_capture_all_mics=np.zeros((10, 2)), phone_to_mac_capture=np.zeros(10),
             mac_to_phone_tone_all_mics=np.ones((10, 2)), phone_to_mac_tone=p2m_tone)


def test_room_tone_corpus_keeps_an_all_zero_array(tmp_path, monkeypatch):
    _crosscal(tmp_path / "cc.npz", np.zeros(10))
    monkeypatch.setattr(spike, "ARTIFACTS", str(tmp_path))
    monkeypatch.setattr(spike, "CROSSCAL", ["cc"])
    tones, _ = spike.fa_corpus_info()
    assert ("cc", "phone_to_mac_tone", 0) in tones and len(tones) == 3


def test_a_missing_capture_file_is_an_incomplete_run_not_a_crash(tmp_path, monkeypatch):
    for stem in spike.CROSSCAL[1:]:
        _crosscal(tmp_path / (stem + ".npz"), np.ones(10))
    monkeypatch.setattr(spike, "ARTIFACTS", str(tmp_path))
    monkeypatch.setattr(spike, "CACHE", str(tmp_path / "ch.npz"))   # as run() sets it
    spike.build_channel_cache()
    assert (tmp_path / "ch.npz").exists()
    tones, _ = spike.fa_corpus_info()
    assert len(tones) == 12
    missing = spike.completeness([], [], [], [], {"retained_room_tone_arrays": len(tones)})
    assert f"input file {spike.CROSSCAL[0]}.npz absent" in missing
    assert any("retained_room_tone_arrays: 12 of 16" in m for m in missing)


def test_coverage_counts_the_frozen_links_not_the_scheduled_ones(monkeypatch):
    """With one link absent, every scheduled trial passing must not make E1, E3 or E5 read as passed."""
    present = {link: {} for link in spike.FROZEN_LINKS if link != "2p5ft-run1-m2p"}
    monkeypatch.setattr(spike, "channels", lambda: present)
    cells = spike.cell_list()
    rows = [{"cell": c["id"], "class": cls, "trial": i, "config": n, "ok": True, "wrong": 0, "n_deliveries": 1,
             "latency_ms": 10.0, "genie_ok": True}
            for c in cells for cls in c.get("classes", list(spike.CLASSES)) for i in range(spike.TRIALS[cls])
            for n in spike.CONFIGS]
    ci = [{"cell": c["id"], "trial": i, "config": n, "mode": m, "equal": True} for c, i, n, m in spike.ci_tasks(cells)]
    fa = [{"corpus": c, "config": n, "seconds": spike.FA_EXPECTED_S[c], "deliveries": 0}
          for c in spike.FA_CORPORA for n in spike.CONFIGS]
    d = spike.decide(spike.aggregate(rows, cells), rows, fa, ci, cells)
    for name in spike.CONFIGS:
        e = d["per_config"][name]
        assert e["E3"] == e["E5"] == e["E1"] == "untested" and e["E4"] is True, name


def test_a_measured_channel_keeps_sound_that_arrives_before_the_loudest_echo(tmp_path, monkeypatch):
    """Until 2026-12-24 the cache kept 5 ms before the strongest arrival, which cut the direct sound
    from three of the five Mac-to-phone channels (results/RUNS.md)."""
    import freqresp
    from scipy.signal import fftconvolve
    short_sweep = functools.partial(freqresp.make_ess, dur=0.5)   # the retained captures use 6 s
    monkeypatch.setattr(freqresp, "make_ess", short_sweep)
    sweep, _ = short_sweep(amp=freqresp.AMP)
    lead = int(0.010 * spike.SR)
    taps = np.zeros(spike.SR)
    taps[2000], taps[2000 + lead] = 0.7, 1.0
    heard = np.concatenate([fftconvolve(sweep, taps), np.zeros(1000)])
    np.savez(tmp_path / "cc.npz", mac_to_phone_capture_all_mics=np.stack([heard, heard], axis=1),
             phone_to_mac_capture=np.zeros(10), mac_to_phone_tone_all_mics=np.ones((10, 2)),
             phone_to_mac_tone=np.ones(10))
    monkeypatch.setattr(spike, "ARTIFACTS", str(tmp_path))
    monkeypatch.setattr(spike, "CROSSCAL", ["cc"])
    cached = np.load(spike.build_channel_cache(str(tmp_path / "ch.npz")))
    (link, meta), = json.loads(str(cached["meta"])).items()
    ir, tap = cached[f"ir:{link}"], meta["main_tap"]
    assert abs(ir[tap - lead] / ir[tap] - 0.7) < 0.01
