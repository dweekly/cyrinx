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


@contextlib.contextmanager
def working_directory(path):
    """contextlib.chdir for Pythons before 3.11."""
    previous = os.getcwd()
    os.chdir(path)
    try:
        yield
    finally:
        os.chdir(previous)


PARAGRAPHS = {
    "add-x": "The entries of `x.h` are new.",
    "add-y": "The entries of `y.h` are new.",
    "remove": "`cyrinx_drop` was removed.",
}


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

    def resolve(self, cwd=None, ours="HEAD", theirs="MERGE_HEAD", base=None):
        with working_directory(cwd or self.path), contextlib.redirect_stdout(io.StringIO()):
            return RESOLVER.resolve(
                self.path, ours, theirs, base, self.regenerate, self.check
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
        for branch, records in (
            ("add-x", [SWIFT, KEEP, DROP, ADD_X]),
            ("add-y", [SWIFT, KEEP, DROP, ADD_Y]),
            ("remove", [SWIFT, KEEP, removed(DROP)]),
        ):
            repository.git("checkout", "-q", "-b", branch, "main")
            repository.commit_state(branch, records, [PARAGRAPHS[branch]])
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
        # The inventory is identical either way. In the document, paragraphs
        # both sides inserted at one spot keep theirs-then-ours order, so the
        # two directions differ only in that order.
        for left, right in (("add-x", "add-y"), ("add-x", "remove"), ("add-y", "remove")):
            with self.subTest(left=left, right=right):
                one_way = self.merge_and_resolve(left, right)
                other_way = self.merge_and_resolve(right, left)
                self.assertEqual(one_way[0], other_way[0])
                self.assertEqual(
                    sorted(one_way[1].split("\n\n")), sorted(other_way[1].split("\n\n"))
                )
                ours_paragraph = one_way[1].index(PARAGRAPHS[left])
                theirs_paragraph = one_way[1].index(PARAGRAPHS[right])
                self.assertLess(theirs_paragraph, ours_paragraph)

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

    def test_one_sided_change_that_reopens_review_stands(self):
        # Review of #187: base and ours reviewed, theirs changes only the
        # decision and marks it pending; the pending change must survive.
        reopened = c_symbol("cyrinx_keep", "a.h", decision="Reconsider.")
        reopened["reviewState"] = "changed_unreviewed"
        self.assertEqual(RESOLVER.merge_symbol(KEEP["id"], KEEP, KEEP, reopened), reopened)
        self.assertEqual(RESOLVER.merge_symbol(KEEP["id"], KEEP, reopened, KEEP), reopened)

    def test_stages_from_a_subdirectory(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "--no-commit", "add-y", check=False)
        self.assertEqual(repository.resolve(cwd=repository.path / "docs"), 0)
        self.assertFalse(repository.git("ls-files", "-u").stdout.strip())

    def test_refuses_to_overwrite_unstaged_edits(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "--no-commit", "add-y", check=False)
        repository.git("checkout", "--theirs", "--", "docs/API_INVENTORY.md")
        repository.git("add", "docs/API_INVENTORY.md")
        with (repository.path / "docs" / "API_INVENTORY.md").open("a") as handle:
            handle.write("\nA local rationale.\n")
        with self.assertRaises(CHECKER.InventoryError) as context:
            repository.resolve()
        self.assertIn("API_INVENTORY.md (unstaged changes)", str(context.exception))
        self.assertIn("A local rationale.", repository.read("docs/API_INVENTORY.md"))

    def test_refuses_to_overwrite_staged_edits_unless_forced(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "--no-commit", "add-y", check=False)
        repository.git("checkout", "--theirs", "--", "docs/API_INVENTORY.md")
        with (repository.path / "docs" / "API_INVENTORY.md").open("a") as handle:
            handle.write("\nA staged rationale.\n")
        repository.git("add", "docs/API_INVENTORY.md")
        with self.assertRaises(CHECKER.InventoryError) as context:
            repository.resolve()
        self.assertIn("API_INVENTORY.md (staged changes)", str(context.exception))
        self.assertIn(
            "A staged rationale.", repository.git("show", ":docs/API_INVENTORY.md").stdout
        )
        with working_directory(repository.path), contextlib.redirect_stdout(io.StringIO()):
            code = RESOLVER.resolve(
                repository.path, "HEAD", "MERGE_HEAD", None, repository.regenerate,
                repository.check, force_overwrite=True,
            )
        self.assertEqual(code, 0)

    def test_refuses_a_hand_edited_conflict(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "--no-commit", "add-y", check=False)
        self.assertTrue(repository.git("ls-files", "-u", "--", "docs/API_INVENTORY.md").stdout)
        (repository.path / "docs" / "API_INVENTORY.md").write_text("hand resolved\n")
        with self.assertRaises(CHECKER.InventoryError) as context:
            repository.resolve()
        self.assertIn("conflict already edited by hand", str(context.exception))

    def test_refuses_an_edit_that_left_the_conflict_markers(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "--no-commit", "add-y", check=False)
        with (repository.path / "docs" / "API_INVENTORY.md").open("a") as handle:
            handle.write("\nA rationale beside the markers.\n")
        self.assertIn("<<<<<<< ", repository.read("docs/API_INVENTORY.md"))
        with self.assertRaises(CHECKER.InventoryError) as context:
            repository.resolve()
        self.assertIn("conflict already edited by hand", str(context.exception))
        self.assertIn("A rationale", repository.read("docs/API_INVENTORY.md"))
        # The way out the message names: git writes its conflict again.
        repository.git("checkout", "--merge", "--", "docs/API_INVENTORY.md")
        self.assertEqual(repository.resolve(), 0)

    def test_refuses_to_undo_a_staged_resolution(self):
        repository = self.repository
        document = "docs/API_INVENTORY.md"
        for commands in (
            (("checkout", "--theirs", "--", document), ("add", document)),
            (("rm", "-qf", document),),
        ):
            with self.subTest(command=commands[0][0]):
                repository.git("checkout", "-q", "add-x")
                repository.git("merge", "--no-commit", "add-y", check=False)
                for command in commands:
                    repository.git(*command)
                before = repository.git("ls-files", "-s", document).stdout
                with self.assertRaises(CHECKER.InventoryError) as context:
                    repository.resolve()
                self.assertIn("API_INVENTORY.md (staged changes)", str(context.exception))
                self.assertEqual(repository.git("ls-files", "-s", document).stdout, before)
                repository.git("reset", "-q", "--hard")

    def test_refuses_to_pick_one_of_several_merge_bases(self):
        # Both sides merge add-x and add-y. The reviewed decision then changes
        # on one side only, but add-x, one of the two bases, lacks ADD_Y.
        repository = self.repository
        both = [SWIFT, KEEP, DROP, ADD_X, ADD_Y]
        for branch, ours, theirs in (("left", "add-x", "add-y"), ("right", "add-y", "add-x")):
            repository.git("checkout", "-q", "-b", branch, ours)
            repository.git("merge", "--no-commit", theirs, check=False)
            repository.commit_state(f"merge {branch}", both)
        decided = c_symbol("cyrinx_y", "y.h", decision="Kept for C3-05.")
        repository.git("checkout", "-q", "left")
        repository.commit_state("decide", [SWIFT, KEEP, DROP, ADD_X, decided])
        bases = repository.git("merge-base", "--all", "left", "right").stdout.split()
        self.assertEqual(len(bases), 2)
        with self.assertRaises(CHECKER.InventoryError) as context:
            repository.resolve(ours="left", theirs="right")
        self.assertIn("2 merge bases", str(context.exception))
        self.assertEqual(repository.resolve(ours="left", theirs="right", base="right"), 0)
        records = json.loads(repository.read("docs/api-inventory.json"))["symbols"]
        self.assertIn("Kept for C3-05.", [record["decision"] for record in records])

    def test_requires_explicit_refs_outside_a_merge(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "-q", "--no-edit", "add-y", check=False)
        repository.git("checkout", "-q", "-f", "add-x")
        with working_directory(repository.path):
            with self.assertRaises(CHECKER.InventoryError) as context:
                RESOLVER.default_refs(None, None)
            self.assertIn("no merge is in progress", str(context.exception))
            self.assertEqual(RESOLVER.default_refs("HEAD", "add-y"), ("HEAD", "add-y"))

    def test_refuses_default_refs_during_a_squash_merge(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "--squash", "add-y", check=False)
        with working_directory(repository.path):
            with self.assertRaises(CHECKER.InventoryError) as context:
                RESOLVER.default_refs(None, None)
        self.assertIn("squash merge", str(context.exception))

    def test_command_works_in_the_checkout_it_is_run_in(self):
        # A checkout without the script is refused rather than having the
        # script's own checkout written.
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("merge", "--no-commit", "add-y", check=False)
        before = (ROOT / "docs" / "api-inventory.json").read_bytes()
        result = subprocess.run(
            [str(DRIVER), "--no-regenerate"],
            cwd=repository.path, capture_output=True, text=True, check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("has no scripts/resolve-api-inventory.py", result.stderr)
        self.assertEqual((ROOT / "docs" / "api-inventory.json").read_bytes(), before)

    def test_rejects_an_invalid_explicit_base(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        with self.assertRaises(CHECKER.InventoryError) as context:
            repository.resolve(theirs="add-y", base="no-such-ref")
        self.assertIn("not a commit: no-such-ref", str(context.exception))

    def test_refuses_default_refs_during_a_cherry_pick(self):
        repository = self.repository
        repository.git("checkout", "-q", "add-x")
        repository.git("cherry-pick", "add-y", check=False)
        with working_directory(repository.path):
            self.assertTrue(RESOLVER.verify("CHERRY_PICK_HEAD"))
            with self.assertRaises(CHECKER.InventoryError) as context:
                RESOLVER.default_refs(None, None)
        self.assertIn("cherry-pick is in progress", str(context.exception))

    def test_list_indentation_is_not_whitespace_noise(self):
        base = SUMMARY_FIXTURE.replace("Intro.", "- one\n- two")
        ours = SUMMARY_FIXTURE.replace("Intro.", "- one\n  - two")
        theirs = base.replace("Stable IDs.", "Stable IDs, revised.")
        merged = RESOLVER.merge_prose(base, ours, theirs)
        self.assertIn("- one\n  - two", merged)
        self.assertIn("Stable IDs, revised.", merged)

    def test_shared_inserted_paragraphs_appear_once(self):
        ours = SUMMARY_FIXTURE.replace("Intro.", "Intro.\n\n## Shared\n\nAbout X.")
        theirs = SUMMARY_FIXTURE.replace("Intro.", "Intro.\n\n## Shared\n\nAbout Y.")
        merged = RESOLVER.merge_prose(SUMMARY_FIXTURE, ours, theirs)
        self.assertEqual(merged.count("## Shared"), 1)
        self.assertIn("## Shared\n\nAbout Y.\n\nAbout X.", merged)

    def test_inserted_paragraphs_stay_under_their_own_heading(self):
        ours = SUMMARY_FIXTURE.replace("Intro.", "Intro.\n\nMore about the intro.")
        theirs = SUMMARY_FIXTURE.replace("Intro.", "Intro.\n\n## New section\n\nIts text.")
        merged = RESOLVER.merge_prose(SUMMARY_FIXTURE, ours, theirs)
        self.assertIn(
            "Intro.\n\nMore about the intro.\n\n## New section\n\nIts text.", merged
        )

    def test_appended_text_stays_under_its_heading_when_the_other_side_adds_one(self):
        appended = SUMMARY_FIXTURE.replace("Intro.", "Intro.\n\nRetention note.")
        revised = SUMMARY_FIXTURE.replace("Intro.", "Intro, revised.\n\n## New\n\nIts text.")
        expected = "Intro, revised.\n\nRetention note.\n\n## New\n\nIts text."
        for ours, theirs in ((appended, revised), (revised, appended)):
            merged = RESOLVER.merge_prose(SUMMARY_FIXTURE, ours, theirs)
            self.assertIn(expected, merged)

    def test_appended_text_is_not_placed_under_a_renamed_heading(self):
        base = SUMMARY_FIXTURE.replace("Intro.", "Intro.\n\n## Retain\n\nOld.")
        appended = base.replace("Old.", "Old.\n\nRetention note.")
        revised = base.replace("## Retain\n\nOld.", "## Deprecate\n\nNew.")
        with self.assertRaises(RESOLVER.MergeConflict) as context:
            RESOLVER.merge_prose(base, appended, revised)
        self.assertIn("Retention note.", str(context.exception))

    def test_hard_breaks_and_trailing_spaces_survive(self):
        base = SUMMARY_FIXTURE.replace("Intro.", "Line one\nline two")
        ours = SUMMARY_FIXTURE.replace("Intro.", "Line one  \nline two")
        theirs = base.replace("Stable IDs.", "Stable IDs, revised.")
        merged = RESOLVER.merge_prose(base, ours, theirs)
        self.assertIn("Line one  \nline two", merged)
        self.assertIn("Stable IDs, revised.", merged)
        self.assertEqual(RESOLVER.merge_prose(ours, ours, ours), ours)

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
        self.assertEqual(results[0][0], results[1][0])
        self.assertEqual(
            sorted(results[0][1].split("\n\n")), sorted(results[1][1].split("\n\n"))
        )

    def test_driver_stops_when_git_would_keep_a_stale_document(self):
        # Each side adds one function to a.h, so both documents read the same
        # and git takes them without calling the driver, at one function short.
        self.configure()
        repository = self.repository
        repository.git(
            "config", "merge.api-inventory.driver", f"{DRIVER} --merge-driver %O %A %B %P"
        )
        for name in ("one", "two"):
            repository.git("checkout", "-q", "-b", name, "main")
            repository.commit_state(name, [SWIFT, KEEP, DROP, c_symbol(f"cyrinx_{name}", "a.h")])
        merge = repository.git("merge", "-m", "merge", "one", check=False)
        self.assertNotEqual(merge.returncode, 0)
        self.assertIn("still has the old totals", merge.stderr)
        self.assertEqual(repository.resolve(), 0)
        self.assertTrue(repository.check())
        self.assertIn("The 5 classified", repository.read("docs/API_INVENTORY.md"))

    def test_driver_stops_when_the_merge_base_is_ambiguous(self):
        # The sides merged each other's history, and each then adds one function to a.h: the documents
        # read the same, so git calls the driver for the JSON only.
        self.configure()
        repository = self.repository
        both = [SWIFT, KEEP, DROP, ADD_X, ADD_Y]
        for branch, ours, theirs in (("left", "add-x", "add-y"), ("right", "add-y", "add-x")):
            repository.git("checkout", "-q", "-b", branch, ours)
            repository.git("merge", "--no-commit", theirs, check=False)
            repository.commit_state(f"merge {branch}", both)
            repository.commit_state(branch, [*both, c_symbol(f"cyrinx_{branch}", "a.h")])
        repository.git(
            "config", "merge.api-inventory.driver", f"{DRIVER} --merge-driver %O %A %B %P"
        )
        merge = repository.git("merge", "-m", "merge", "left", check=False)
        self.assertNotEqual(merge.returncode, 0)
        self.assertIn("2 merge bases", merge.stderr)

    def test_resolver_accepts_what_the_driver_wrote(self):
        # The merge stops on another file; the inventory files are the driver's.
        self.configure()
        repository = self.repository
        repository.git(
            "config", "merge.api-inventory.driver", f"{DRIVER} --merge-driver %O %A %B %P"
        )
        for branch in ("add-x", "add-y"):
            repository.git("checkout", "-q", branch)
            (repository.path / "source.c").write_text(f"{branch}\n", encoding="utf-8")
            repository.git("add", "source.c")
            repository.git("commit", "-qm", "source")
        merge = repository.git("merge", "add-x", check=False)
        self.assertNotEqual(merge.returncode, 0)
        self.assertEqual(
            repository.git("diff", "--name-only", "--diff-filter=U").stdout.split(), ["source.c"]
        )
        self.assertEqual(repository.resolve(), 0)

    def test_driver_fails_when_text_merges_cleanly_but_reviews_conflict(self):
        self.configure()
        repository = self.repository
        repository.git(
            "config", "merge.api-inventory.driver", f"{DRIVER} --merge-driver %O %A %B %P"
        )
        repository.git("checkout", "-q", "-b", "decision", "main")
        repository.commit_state(
            "decision", [SWIFT, c_symbol("cyrinx_keep", "a.h", decision="Kept for C3-05."), DROP]
        )
        repository.git("checkout", "-q", "-b", "replacement", "main")
        moved = c_symbol("cyrinx_keep", "a.h")
        moved["replacement"] = "plan:C3-05"
        repository.commit_state("replacement", [SWIFT, refresh_fingerprint(moved), DROP])
        merge = repository.git("merge", "decision", check=False)
        self.assertNotEqual(merge.returncode, 0)
        self.assertIn(KEEP["id"], merge.stderr)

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
