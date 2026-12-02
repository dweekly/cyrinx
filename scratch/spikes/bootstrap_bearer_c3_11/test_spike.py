"""Deterministic tests for the C3-11 bootstrap bearer harness. No artifacts or hardware needed."""

import json
import math
import os
import sys

import numpy as np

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


def test_collect_stops_at_an_expired_deadline():
    from multiprocessing import get_context
    pool = get_context("spawn").Pool(2)
    try:
        out, late = spike._collect(pool, spike.hash_str, ["a", "b"], spike.time.time() - 1.0, "test")
    finally:
        pool.terminate()
        pool.join()
    assert late is True and len(out) <= 2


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
