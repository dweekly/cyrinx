"""The gate-evidence harness must not pass a run it could not read or that ended badly (#223).

Runs scripts/check-android-stream.py against a made-up phone, and scripts/gate-evidence-mac.sh
up to its output-directory check. No phone, audio or build is needed.
"""
import argparse
import importlib.util
import json
import re
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]


def load_harness():
    try:
        import numpy  # noqa: F401
    except ImportError:
        # Nothing tested here does arithmetic with it; the contract tests run without it.
        sys.modules["numpy"] = types.ModuleType("numpy")
    spec = importlib.util.spec_from_file_location("check_android_stream", ROOT / "scripts/check-android-stream.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


gate = load_harness()


def fake_phone(log=(), summary=None):
    phone = gate.Phone.__new__(gate.Phone)
    phone.serial, phone.model = "SERIAL", "Model"
    phone.lines = list(log)
    phone.adb = lambda *args, **kwargs: "\n".join(phone.lines)
    phone.pull = lambda name: json.dumps(summary).encode()
    phone.remove = lambda *names: None
    return phone


class WaitTests(unittest.TestCase):
    def test_returns_the_done_line(self):
        phone = fake_phone(["x: stream_file failed: request=other gone",
                            "x: stream_file done: request=r1 state=STOPPED"])
        self.assertIn("state=STOPPED", phone.wait("stream_file", "r1", 5))

    def test_a_failed_or_refused_command_ends_the_wait_with_the_phones_reason(self):
        for end in ("failed", "refused"):
            phone = fake_phone([f"x: stream_tx {end}: request=r1 no such profile"])
            with mock.patch.object(gate.time, "sleep", side_effect=AssertionError("kept waiting")):
                with self.assertRaisesRegex(RuntimeError, "no such profile"):
                    phone.wait("stream_tx", "r1", 60)

    def test_the_app_logs_failures_in_the_form_the_wait_reads(self):
        source = (ROOT / "Apps/HIL/android/app/src/main/java/com/dweekly/cyrinxhil/StreamCommands.kt").read_text()
        self.assertIn('log("$command failed: request=$requestId ', source)
        self.assertIn('return "$cmd refused: request=$id ', source)
        activity = (ROOT / "Apps/HIL/android/app/src/main/java/com/dweekly/cyrinxhil/MainActivity.kt").read_text()
        self.assertIn("appendLog(StreamCommands.refusal(cmd, intent))", activity)

    def test_the_transmit_report_is_taken_before_the_stream_is_closed(self):
        # close() always leaves the state CLOSED, so a report taken after it never says STOPPED.
        source = (ROOT / "Apps/HIL/android/app/src/main/java/com/dweekly/cyrinxhil/StreamCommands.kt").read_text()
        body = source[source.index("private fun streamTx("):]
        self.assertLess(body.index("stream.stop()"), body.index("report = stream.report()"))
        self.assertLess(body.index("report = stream.report()"), body.index("stream.close()"))
        self.assertEqual(body.count("stream.report()"), 1)


class StreamEndTests(unittest.TestCase):
    def test_a_stream_that_failed_after_its_last_frame_is_a_failure(self):
        good = {"report": {"state": "STOPPED", "failure": None}, "finished": True}
        self.assertEqual(gate.stream_failures(good), [])
        for change in ({"report": {"state": "FAILED", "failure": "worker thread"}}, {"finished": False},
                       {"report": {"state": "STOPPED", "failure": "late"}}):
            self.assertTrue(gate.stream_failures({**good, **change}), change)


class AllocationCountTests(unittest.TestCase):
    def test_unread_counts_are_not_zero(self):
        row = {"thread": "cyrinx-rx-capture", "allocations": 0, "frees": 0}
        for read, expected in ((True, 0), (False, None)):
            probe = {"available": read, "threads": [row]}
            self.assertEqual(gate.thread_allocator_calls(probe, "cyrinx-rx-captu"), expected)
            self.assertEqual(gate.thread_allocations(probe, "cyrinx-rx-captu"), expected)
        self.assertEqual(gate.shown(None), "not read")


class RenderTests(unittest.TestCase):
    def run_render(self, probe_available=True, **changes):
        stats = {"calls": 100, "median_ns": 1e4, "p95_ns": 2e4, "max_ns": 1e5, "max_over_deadline": 0.01}
        summary = {"completed": 10, "cancelled": 0, "wall_s": 5.0, "report": {"state": "STOPPED", "failure": None},
                   "render_timing": {"write_frames": 480, "deadline_ns": 1e7, "intervals_dropped": 0,
                                     "samples_written": 48_000, "all": stats, "signal": stats}}
        for key, value in changes.items():
            target = summary["render_timing"] if key in summary["render_timing"] else summary
            target[key] = value
        phone = fake_phone(summary=summary)
        phone.command = lambda cmd, request, **extras: phone.lines.append(f"stream_tx done: request={request} ok")
        codec = types.SimpleNamespace(profile=lambda _: types.SimpleNamespace(sample_rate=48_000),
                                      sizes=lambda _: (48_000, 100))
        args = argparse.Namespace(render_profile=12, render_messages=10, render_pace=20.0, min_render_rate=1.0)
        report = {}
        sampler = mock.MagicMock()
        sampler.return_value.__enter__.return_value.summary.return_value = {}
        with mock.patch.multiple(gate, thermal=lambda _: {}, foreground_load=lambda _: {}, Sampler=sampler,
                                 alloc_probe_lines=lambda _: "0", print=lambda *a, **k: None, create=True,
                                 alloc_probe_since=lambda *_: {"available": probe_available, "threads": []}):
            return gate.part_render(codec, [phone], args, None, report), report["render"][0]

    def test_a_complete_run_passes(self):
        ok, row = self.run_render()
        self.assertTrue(ok)
        self.assertAlmostEqual(row["sustained_rate"], 2.0)
        self.assertEqual(row["passes_not_timed"], 0)

    def test_an_untimed_pass_fails(self):
        self.assertFalse(self.run_render(samples_written=48_480)[0])

    def test_frames_slower_than_they_play_fail(self):
        self.assertFalse(self.run_render(wall_s=10.5)[0])

    def test_a_failed_stream_fails(self):
        self.assertFalse(self.run_render(report={"state": "FAILED", "failure": "render"})[0])

    def test_every_way_of_ending_but_a_clean_stop_fails(self):
        self.assertEqual(gate.end_failures({"state": "STOPPED", "failure": None}), [])
        for state, failure in (("CLOSED", None), ("FAILED", "write"), ("STOPPED", "write")):
            self.assertTrue(gate.end_failures({"state": state, "failure": failure}))
        # The file check compares samples, so numpy is needed to run it; here only that it asks.
        source = (ROOT / "scripts/check-android-stream.py").read_text()
        body = source[source.index("def part_txfile("):]
        self.assertIn('end_failures(summary["report"])', body[:body.index("\ndef ")])

    def test_unread_counts_fail_and_stay_unread(self):
        ok, row = self.run_render(probe_available=False)
        self.assertFalse(ok)
        self.assertIsNone(row["writer_allocations"])


class ReportTests(unittest.TestCase):
    def test_every_part_names_what_it_is_evidence_of(self):
        source = (ROOT / "scripts/check-android-stream.py").read_text()
        table = re.search(r"table = \{(.*?)\}", source, re.S).group(1)
        self.assertEqual(set(re.findall(r'"(\w+)":', table)), set(gate.EVIDENCE_CLASS))
        self.assertIn("null sink", gate.EVIDENCE_CLASS["render"])
        self.assertNotIn("replay", gate.EVIDENCE_CLASS["render"])

    def test_the_mac_script_does_not_write_over_results(self):
        with tempfile.TemporaryDirectory() as directory:
            kept = Path(directory) / "rx.json"
            kept.write_text("kept")
            done = subprocess.run(["bash", ROOT / "scripts/gate-evidence-mac.sh", directory],
                                  capture_output=True, text=True, timeout=60)
            self.assertEqual(done.returncode, 1)
            self.assertIn("name a new directory", done.stderr)
            self.assertEqual([p.name for p in Path(directory).iterdir()], ["rx.json"])


if __name__ == "__main__":
    unittest.main()
