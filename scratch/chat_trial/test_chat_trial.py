"""Runs chat_trial.py against two pretend phones (fake_adb.py): no adb server, no phone, no sound."""
import json, os, tempfile, unittest
from pathlib import Path
from unittest import mock
import chat_trial as T
HERE = Path(__file__).resolve().parent


class Trial(unittest.TestCase):
    def trial(self, mode, runs=1, directions="pixel-moto", more=(), **patches):
        self.dir = Path(tempfile.mkdtemp(prefix="chat-trial-test-"))
        apk = self.dir / "a.apk"; apk.write_bytes(b"apk")
        env = {"FAKE_DIR": str(self.dir / "phones"), "FAKE_MODE": mode}
        with mock.patch.dict(os.environ, env), mock.patch.multiple(T, ADB=str(HERE / "fake_adb.py"), LOCK=str(self.dir / "lock"), **patches), \
                mock.patch.object(T.signal, "signal"):
            code = T.main(["--apk", str(apk), "--run", "--runs", str(runs), "--directions", directions, "--outdir", str(self.dir / "out"), *more])
        self.base = next((self.dir / "out").iterdir())
        self.summary = json.loads((self.base / "summary.json").read_text())
        self.problems = " | ".join(p for r in self.summary["runs"] for p in r["problems"])
        return code

    def put_back(self):
        for serial in T.PHONES.values():
            folder = self.dir / "phones" / serial
            state = json.loads((folder / "state.json").read_text())
            self.assertEqual((state["prop"], state["mic"], state["awake"], state["running"]), ("0", False, False, False))
            self.assertEqual(list((folder / "files").iterdir()), [])

    def test_good_both_ways(self):
        self.assertEqual(self.trial("good", 1, "pixel-moto,moto-pixel"), 0, self.problems)
        self.put_back()
        for run in self.summary["runs"]:
            text, card, picture = run["items"]
            self.assertAlmostEqual(text["confirmed_s"], 20, 3)
            self.assertAlmostEqual(picture["prepare_s"], 0.8, 3)
            # The receiver started a little earlier; its clock is 4.9 s off the sender's, which must not show.
            self.assertAlmostEqual(picture["receiver_seen_s"], 70 - 60, delta=1.5)
            self.assertAlmostEqual(picture["receiver_ended_s"], 90 - 60, delta=1.5)
        for run in self.base.glob("run*"):
            self.assertEqual({p.name for p in run.iterdir()}, {"facts.json", "verdict.json", "sender.png", "receiver.png", "sender.log.txt",
                             "receiver.log.txt", "sender.result.json", "receiver.result.json", "signals.json"})

    def fails(self, mode, word, **kw):
        self.assertEqual(self.trial(mode, **kw), 1)
        self.assertIn(word, self.problems)
        self.put_back()

    # In every one of these both apps say "pass": the script has to notice.
    def test_text_only(self): self.fails("text-only", "instead of one of each")
    def test_two_texts(self): self.fails("two-texts", "instead of one of each")
    def test_hash(self): self.fails("hash", "card: envelope hashes differ")
    def test_other_picture(self): self.fails("other-picture", "picture: different ids")
    def test_reconnect(self): self.fails("reconnect", "the connection changed")
    def test_late(self): self.fails("late", "limit 420")
    def test_clock_jump(self): self.fails("clock", "clock changed during the run")
    def test_no_result_file(self): self.fails("no-file", "receiver: no usable result")
    def test_never_ends(self): self.fails("never-ends", "receiver: no usable result", LINGER=-420, SLACK=6)

    def test_sounds_sent_and_heard(self):
        self.assertEqual(self.trial("good", more=["--pause", "3000"]), 0, self.problems)
        air = json.loads((next(self.base.glob("run*")) / "signals.json").read_text())
        self.assertEqual([(s["from"], s["kind"]) for s in air["sounds"]],
                         [("sender", "control"), ("receiver", "control"), ("sender", None), ("sender", "bulk")])
        self.assertEqual(air["totals"], {"sender": {"sent": 3, "heard_by_other": 2}, "receiver": {"sent": 1, "heard_by_other": 1}})
        self.assertEqual(air["unexplained"], [])
        words = [w for _, w in map(json.loads, (self.dir / "phones" / "calls.txt").read_text().splitlines()) if "am start" in " ".join(w)]
        self.assertEqual([("chat.live.pause 3000" in " ".join(w), "chat.live.pictureSize small" in " ".join(w)) for w in words], [(False, False), (True, True)])

    def test_gap_from_receipt_to_next(self):
        self.assertEqual(self.trial("good"), 0, self.problems)
        gaps = json.loads((next(self.base.glob("run*")) / "verdict.json").read_text())["receipt_to_next"]
        self.assertEqual({k: (g["asked_after_s"], g["sound_after_s"]) for k, g in gaps.items()}, {"card": (0, 0), "picture": (0, None)})

    def test_short_data_sounds_and_own_ones(self):
        # A: a control sound B misses, a long data sound, then two short ones close together. B answers.
        a = {"columns": ["t_s", "transmissions", "control_received", "self_frames_gated", "frames_received"],
             "rows": [[0, 1, 0, 0, 0], [1.1, 1, 1, 1, 0], [1.2, 2, 1, 1, 0], [5.6, 3, 1, 1, 0], [7.1, 4, 1, 1, 0], [10.4, 4, 2, 1, 0]]}
        b = {"columns": a["columns"], "rows": [[0, 0, 0, 0, 0], [6.0, 0, 0, 0, 1], [7.5, 0, 0, 0, 2], [8.9, 0, 0, 0, 3], [9.2, 1, 0, 0, 3], [10.3, 1, 1, 1, 3]]}
        none = {"transmissions": 0, "control_received": 0, "frames_received": 0, "self_frames_gated": 0, "self_frames_by_id": 0}
        got = T.air({"sender": {"signals": a, "link_counters": none}, "receiver": {"signals": b, "link_counters": none}}, {"sender": 0, "receiver": 0})
        self.assertEqual([(s["from"], s["kind"], s["heard_after_s"]) for s in got["sounds"]],
                         [("sender", None, None), ("sender", "bulk", 4.8), ("sender", "bulk", 1.9), ("sender", "bulk", 1.8), ("receiver", "control", 1.2)])
        self.assertEqual(got["unexplained"], [])

    def test_medium_picture(self):
        self.assertEqual(self.trial("good", more=["--picture-size", "medium"]), 1)
        self.assertIn("10000 bytes sent, 5000 received", self.problems)

    def test_too_large_for_its_size(self): self.fails("wrong-size", "9000 bytes sent")

    def test_stops_on_a_failed_run(self):
        self.assertEqual(self.trial("text-only", 1, "pixel-moto,moto-pixel", more=["--stop-on-fail"]), 1)
        self.assertEqual((len(self.summary["runs"]), self.summary["stopped"]), (1, "a run did not pass"))

    def installs(self):
        calls = [json.loads(line) for line in (self.dir / "phones" / "calls.txt").read_text().splitlines()]
        return [serial for serial, words in calls if words[0] == "install"]

    def test_installs_once_per_phone(self):
        self.assertEqual(self.trial("good", 1, "pixel-moto,moto-pixel"), 0, self.problems)
        self.assertEqual(sorted(self.installs()), sorted(T.PHONES.values()))
        skipped = [[p["install_skipped"] for p in json.loads((run / "facts.json").read_text())["phones"].values()] for run in sorted(self.base.glob("run*"))]
        self.assertEqual(skipped, [[False, False], [True, True]])

    def test_another_build_is_replaced(self):
        self.assertEqual(self.trial("old-build"), 0, self.problems)
        self.assertEqual(sorted(self.installs()), sorted(T.PHONES.values()))

    def test_busy_phone_is_left_alone(self):
        self.assertEqual(self.trial("busy"), 1)
        self.assertIn("running already", self.summary["stopped"])
        calls = [json.loads(line)[1] for line in (self.dir / "phones" / "calls.txt").read_text().splitlines()]
        changing = [c for c in calls if c[0] == "install" or any(w in " ".join(c) for w in ("force-stop", "setprop", "keyevent", "grant", "am start", "rm -f"))]
        self.assertEqual(changing, [])

    def test_lock_held(self):
        import fcntl
        path = tempfile.mktemp()
        with open(path, "w") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            with mock.patch.object(T, "LOCK", path), self.assertRaises(T.Stop):
                with T.audio_lock(): pass

    def test_plan_touches_nothing(self):
        with mock.patch.object(T.subprocess, "run", side_effect=AssertionError), mock.patch.object(T.subprocess, "Popen", side_effect=AssertionError):
            self.assertEqual(T.main(["--apk", str(HERE / "chat_trial.py")]), 0)

    def test_pretend_bar_series(self):
        """Good and bad series with a pretend iPhone; a false "delivered" and a changed text have to fail."""
        self.assertEqual(T.main(["--bar", "--dry-run"]), 0)

    def test_iphone_picture_is_copied_once_and_whole(self):
        import apple_ends as A, sys
        folder = Path(tempfile.mkdtemp(prefix="chat-trial-test-")); (folder / "phones").mkdir()
        with mock.patch.dict(os.environ, {"FAKE_DIR": str(folder / "phones")}), \
                mock.patch.object(A, "DEVICECTL", [sys.executable, str(HERE / "fake_devicectl.py")]):
            phone = A.IPhone("iphone", "pretend", None)
            name = phone.picture_name("x", T.PICTURE)
            phone.push_picture(T.PICTURE, name)
            with mock.patch.object(phone, "device", side_effect=AssertionError):
                phone.push_picture(T.PICTURE, name)

    def test_counts_that_an_old_build_wrote_as_bits(self):
        import apple_ends as A
        self.assertEqual([A.counts(v) for v in (0, 5e-324, 1.5e-323, 7, 6.0)], [0, 1, 3, 7, 6])


if __name__ == "__main__":
    unittest.main()
