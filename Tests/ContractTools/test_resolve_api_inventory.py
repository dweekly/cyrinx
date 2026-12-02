"""Tests for scripts/resolve-api-inventory.py on synthetic git histories.

Each test builds a throwaway repository holding only docs/api-inventory.json,
docs/API_INVENTORY.md, and a stand-in for the sources: one file per live symbol
under surface/, so git merges the "sources" without conflict and the fake
regeneration step can read the merged live surface from the working tree.
"""

import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from test_api_inventory import SUMMARY_FIXTURE, TEST_TOOLCHAIN, refresh_fingerprint, symbol

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "resolve_api_inventory", ROOT / "scripts" / "resolve-api-inventory.py"
)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("cannot load scripts/resolve-api-inventory.py")
RESOLVER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RESOLVER)
CHECKER = RESOLVER.CHECKER
DRIVER = ROOT / "scripts" / "resolve-api-inventory.sh"


def c_symbol(name, header, *, disposition="experimental", decision=None):
    value = symbol(
        language="c",
        kind="c.func",
        path=name,
        declaration=f"void {name}(void)",
        disposition=disposition,
    )
    value["source"] = f"Sources/CCyrinx/include/cyrinx/{header}"
    if decision is not None:
        value["decision"] = decision
    return refresh_fingerprint(value)


def live_record(value):
    return {
        key: value[key]
        for key in ("id", *CHECKER.TECHNICAL_FIELDS, "fingerprint")
        if key in value
    }


def removed(value):
    tombstone = dict(value, present=False, removalTarget="plan:C3-24")
    return refresh_fingerprint(tombstone)


SWIFT = symbol()
KEEP = c_symbol("cyrinx_keep", "a.h")
DROP = c_symbol("cyrinx_drop", "a.h")
ADD_X = c_symbol("cyrinx_x", "x.h")
ADD_Y = c_symbol("cyrinx_y", "y.h")


class Repository:
    def __init__(self, path):
        self.path = path
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "commit.gpgsign", "false")

    def git(self, *arguments, check=True):
        return subprocess.run(
            ["git", *arguments],
            cwd=self.path,
            capture_output=True,
            text=True,
            check=check,
        )

    def commit_state(self, message, records, paragraphs=()):
        """Write the inventory, document, and live surface for `records`."""
        surface = self.path / "surface"
        if surface.exists():
            for item in surface.iterdir():
                item.unlink()
        surface.mkdir(exist_ok=True)
        for record in records:
            if record["present"]:
                name = record["path"] + ".json"
                (surface / name).write_text(
                    json.dumps(live_record(record), indent=1) + "\n", encoding="utf-8"
                )
        manifest = CHECKER.build_manifest(list(records), TEST_TOOLCHAIN)
        docs = self.path / "docs"
        docs.mkdir(exist_ok=True)
        (docs / "api-inventory.json").write_text(
            CHECKER.manifest_text(manifest), encoding="utf-8"
        )
        text = SUMMARY_FIXTURE.replace(
            "Stable IDs.\n", "Stable IDs.\n" + "".join(f"\n{p}\n" for p in paragraphs)
        )
        (docs / "API_INVENTORY.md").write_text(
            CHECKER.apply_summary(text, manifest), encoding="utf-8"
        )
        self.git("add", "-A")
        self.git("commit", "-qm", message)

    def live_surface(self):
        return [
            json.loads(item.read_text(encoding="utf-8"))
            for item in sorted((self.path / "surface").iterdir())
        ]

    def regenerate(self, manifest):
        return CHECKER.refreshed_manifest(
            manifest, self.live_surface(), "macosx", TEST_TOOLCHAIN
        )

    def check(self):
        manifest = json.loads(self.read("docs/api-inventory.json"))
        recorded = CHECKER.validate_manifest(manifest)
        CHECKER.validate_documented_summary(manifest, self.read("docs/API_INVENTORY.md"))
        CHECKER.compare_surface(recorded, self.live_surface(), "macosx")
        return True

    def read(self, path):
        return (self.path / path).read_text(encoding="utf-8")

    def resolve(self):
        with contextlib.chdir(self.path), contextlib.redirect_stdout(io.StringIO()):
            return RESOLVER.resolve(
                self.path, "HEAD", "MERGE_HEAD", None, self.regenerate, self.check
            )


class SyntheticHistory(unittest.TestCase):
    def setUp(self):
        environment = mock.patch.dict(
            os.environ,
            {
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
                "CYRINX_PYTHON": sys.executable,
            },
        )
        environment.start()
        self.addCleanup(environment.stop)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.repository = Repository(Path(directory.name))
        repository = self.repository
        repository.commit_state("base", [SWIFT, KEEP, DROP])
        for branch, records, paragraphs in (
            ("add-x", [SWIFT, KEEP, DROP, ADD_X], ["The entries of `x.h` are new."]),
            ("add-y", [SWIFT, KEEP, DROP, ADD_Y], ["The entries of `y.h` are new."]),
            ("remove", [SWIFT, KEEP, removed(DROP)], ["`cyrinx_drop` was removed."]),
        ):
            repository.git("checkout", "-q", "-b", branch, "main")
            repository.commit_state(branch, records, paragraphs)
        repository.git("checkout", "-q", "main")

    def merge_and_resolve(self, ours, theirs):
        repository = self.repository
        repository.git("checkout", "-q", "-B", f"merge-{ours}-{theirs}", ours)
        repository.git("merge", "--no-commit", "--no-ff", theirs, check=False)
        self.assertEqual(repository.resolve(), 0)
        staged = repository.git("diff", "--cached", "--name-only").stdout.split()
        self.assertIn("docs/api-inventory.json", staged)
        self.assertIn("docs/API_INVENTORY.md", staged)
        result = (
            repository.read("docs/api-inventory.json"),
            repository.read("docs/API_INVENTORY.md"),
        )
        repository.git("merge", "--abort", check=False)
        repository.git("reset", "-q", "--hard")
        return result


class ResolveTests(SyntheticHistory):
    def test_branches_adding_and_removing_merge_the_same_both_ways(self):
        for left, right in (("add-x", "add-y"), ("add-x", "remove"), ("add-y", "remove")):
            with self.subTest(left=left, right=right):
                one_way = self.merge_and_resolve(left, right)
                other_way = self.merge_and_resolve(right, left)
                self.assertEqual(one_way, other_way)

        inventory, document = self.merge_and_resolve("add-x", "add-y")
        identifiers = {s["id"] for s in json.loads(inventory)["symbols"]}
        self.assertTrue({ADD_X["id"], ADD_Y["id"], KEEP["id"]} <= identifiers)
        self.assertIn("| `x.h` |", document)
        self.assertIn("| `y.h` |", document)
        self.assertIn("The entries of `x.h` are new.", document)
        self.assertIn("The entries of `y.h` are new.", document)

        inventory, document = self.merge_and_resolve("add-x", "remove")
        record = {s["id"]: s for s in json.loads(inventory)["symbols"]}[DROP["id"]]
        self.assertFalse(record["present"])
        self.assertEqual(record["reviewState"], "reviewed")
        self.assertIn("`cyrinx_drop` was removed.", document)

    def test_reviewed_conflict_names_the_identifier(self):
        repository = self.repository
        repository.git("checkout", "-q", "-b", "retain-x", "main")
        repository.commit_state(
            "retain", [SWIFT, KEEP, DROP, c_symbol("cyrinx_x", "x.h", disposition="retain")]
        )
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "--no-commit", "retain-x", check=False)
        with self.assertRaises(RESOLVER.MergeConflict) as context:
            repository.resolve()
        self.assertIn(ADD_X["id"], str(context.exception))
        self.assertIn("disposition", str(context.exception))

    def test_reviewed_side_wins_over_a_pending_one(self):
        pending = dict(ADD_X, reviewState="changed_unreviewed", decision="Draft.")
        merged = RESOLVER.merge_symbol(ADD_X["id"], None, pending, ADD_X)
        self.assertEqual(merged, ADD_X)
        merged = RESOLVER.merge_symbol(ADD_X["id"], None, ADD_X, pending)
        self.assertEqual(merged, ADD_X)

    def test_a_record_deleted_on_one_side_stays_deleted(self):
        self.assertIsNone(RESOLVER.merge_symbol(KEEP["id"], KEEP, KEEP, None))
        self.assertIsNone(RESOLVER.merge_symbol(KEEP["id"], KEEP, None, KEEP))
        changed = c_symbol("cyrinx_keep", "a.h", decision="A revised decision.")
        self.assertEqual(RESOLVER.merge_symbol(KEEP["id"], KEEP, None, changed), changed)
        self.assertEqual(RESOLVER.merge_symbol(ADD_X["id"], None, ADD_X, None), ADD_X)

    def test_one_sided_reclassification_is_not_a_conflict(self):
        changed = c_symbol("cyrinx_keep", "a.h", decision="A revised decision.")
        merged = RESOLVER.merge_symbol(KEEP["id"], KEEP, KEEP, changed)
        self.assertEqual(merged, changed)

    def test_prose_merge_fails_loudly_on_competing_edits(self):
        ours = SUMMARY_FIXTURE.replace("Intro.", "Intro, revised here.")
        theirs = SUMMARY_FIXTURE.replace("Intro.", "Intro, revised there.")
        with self.assertRaises(RESOLVER.MergeConflict) as context:
            RESOLVER.merge_prose(SUMMARY_FIXTURE, ours, theirs)
        self.assertIn("Intro, revised here.", str(context.exception))


class MergeDriverTests(SyntheticHistory):
    def configure(self):
        repository = self.repository
        repository.git("checkout", "-q", "main")
        (repository.path / ".gitattributes").write_text(
            "docs/api-inventory.json merge=api-inventory\n"
            "docs/API_INVENTORY.md merge=api-inventory\n",
            encoding="utf-8",
        )
        repository.git("add", ".gitattributes")
        repository.git("commit", "-qm", "attributes")
        for branch in ("add-x", "add-y", "remove"):
            repository.git("checkout", "-q", branch)
            repository.git("merge", "-q", "main")

    def test_without_the_driver_config_git_merges_as_text(self):
        self.configure()
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        result = repository.git("merge", "add-y", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("<<<<<<<", repository.read("docs/API_INVENTORY.md"))

    def test_driver_resolves_a_plain_merge(self):
        self.configure()
        repository = self.repository
        repository.git(
            "config", "merge.api-inventory.driver", f"{DRIVER} --merge-driver %O %A %B %P"
        )
        results = []
        for ours, theirs in (("add-x", "add-y"), ("add-y", "add-x")):
            repository.git("checkout", "-q", "-B", f"driver-{ours}", ours)
            merge = repository.git("merge", "-m", "merge", theirs, check=False)
            self.assertEqual(merge.returncode, 0, merge.stdout + merge.stderr)
            self.assertTrue(repository.check())
            results.append(
                (
                    repository.read("docs/api-inventory.json"),
                    repository.read("docs/API_INVENTORY.md"),
                )
            )
        self.assertEqual(results[0], results[1])

    def test_driver_leaves_markers_and_names_a_real_conflict(self):
        self.configure()
        repository = self.repository
        repository.git(
            "config", "merge.api-inventory.driver", f"{DRIVER} --merge-driver %O %A %B %P"
        )
        repository.git("checkout", "-q", "-b", "retain-x", "main")
        repository.commit_state(
            "retain", [SWIFT, KEEP, DROP, c_symbol("cyrinx_x", "x.h", disposition="retain")]
        )
        repository.git("checkout", "-q", "add-x")
        merge = repository.git("merge", "retain-x", check=False)
        self.assertNotEqual(merge.returncode, 0)
        self.assertIn(ADD_X["id"], merge.stderr)
        self.assertIn("<<<<<<<", repository.read("docs/api-inventory.json"))


if __name__ == "__main__":
    unittest.main()
