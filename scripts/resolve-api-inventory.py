#!/usr/bin/env python3
"""Resolve merges of docs/api-inventory.json and docs/API_INVENTORY.md.

Every branch that adds a public symbol edits both files, so every merge of
`main` into such a branch used to conflict in both. This script settles those
conflicts from the data instead of by hand:

1. Union the JSON entries of both sides by stable ID. Where only one side
   changed an entry, that change stands, even if it reopens review. Where both
   sides changed the same entry, keep the reviewed one; when both are reviewed and their
   reviewed metadata (presence, disposition, decision, compatibility,
   replacement, removal target, platforms) differ from each other and neither
   matches the merge base, stop and name the IDs: a person must settle those.
   A record one side deleted and the other left unchanged stays deleted.
2. Regenerate the technical fields from the working tree's sources, as
   `check-api-inventory.sh --write` does (skipped with --no-regenerate).
   Removal records, reviewed on either side, keep their review state.
3. Merge the document's prose paragraph by paragraph against the merge base
   and re-render every generated block from the merged JSON.
4. Run ./scripts/check-api-inventory.sh and `git add` both files only if it
   passes.

It refuses to start when either file holds staged or unstaged edits that git's
merge did not produce (--force-overwrite overrides), and outside a merge in
progress it needs explicit --ours/--theirs, and --base where the two sides have
several merge bases whose inventories differ. It always works in the checkout
the command is run in.

As a git merge driver (`--merge-driver %O %A %B %P`) it does steps 1 and 3
only: during a merge the working tree does not yet hold the merged sources, so
nothing is regenerated and nothing is checked; run the check afterwards. Where
git would keep a document with outdated totals without calling the driver for
it, the driver stops the merge on the JSON file so that this script can be run.

Exit codes: 0 resolved; 1 a real conflict or a failing check (details on
stderr); 2 usage error.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Callable

SCRIPTS = Path(__file__).resolve().parent
_SPEC = importlib.util.spec_from_file_location(
    "check_api_inventory", SCRIPTS / "check-api-inventory.py"
)
if _SPEC is None or _SPEC.loader is None:
    raise RuntimeError("cannot load scripts/check-api-inventory.py")
CHECKER = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(CHECKER)

JSON_PATH = "docs/api-inventory.json"
DOC_PATH = "docs/API_INVENTORY.md"
REVIEW_FIELDS = (
    "present",
    "disposition",
    "decision",
    "compatibility",
    "replacement",
    "removalTarget",
    "platforms",
)
MARKER_SIZE = 31


class MergeConflict(CHECKER.InventoryError):
    """A conflict the data cannot settle; a person must decide."""


# --------------------------------------------------------------------------
# JSON


def _review_view(symbol: dict[str, Any]) -> dict[str, Any]:
    return {field: symbol.get(field) for field in REVIEW_FIELDS}


def _canonical(*candidates: dict[str, Any]) -> dict[str, Any]:
    """Pick one of several equivalent candidates independently of side."""
    return min(candidates, key=lambda value: json.dumps(value, sort_keys=True))


def merge_symbol(
    identifier: str,
    base: dict[str, Any] | None,
    ours: dict[str, Any] | None,
    theirs: dict[str, Any] | None,
) -> dict[str, Any] | None:
    """Merge one stable ID; raise MergeConflict for a real conflict."""
    if ours is None or theirs is None:
        remaining = theirs if ours is None else ours
        # One side deleted the record outright and the other left it as it was
        # at the merge base: the deletion stands.
        return None if base is not None and remaining == base else remaining
    if ours == theirs:
        return ours
    # A side that left the record as it was at the base has no say: the other
    # side's change stands, even when that change reopens review.
    if base is not None:
        if ours == base:
            return theirs
        if theirs == base:
            return ours
    ours_reviewed = ours.get("reviewState") == CHECKER.REVIEWED
    theirs_reviewed = theirs.get("reviewState") == CHECKER.REVIEWED
    if ours_reviewed != theirs_reviewed:
        return ours if ours_reviewed else theirs
    ours_view, theirs_view = _review_view(ours), _review_view(theirs)
    if ours_view != theirs_view:
        if base is not None:
            base_view = _review_view(base)
            if ours_view == base_view:
                return theirs
            if theirs_view == base_view:
                return ours
        if ours_reviewed:
            fields = [f for f in REVIEW_FIELDS if ours_view[f] != theirs_view[f]]
            raise MergeConflict(f"{identifier} ({', '.join(fields)})")
    return _canonical(ours, theirs)


def _symbols_by_id(manifest: dict[str, Any] | None) -> dict[str, dict[str, Any]]:
    if manifest is None:
        return {}
    return {
        symbol["id"]: symbol
        for symbol in manifest.get("symbols", [])
        if isinstance(symbol, dict) and isinstance(symbol.get("id"), str)
    }


def _merge_value(base: Any, ours: Any, theirs: Any) -> Any:
    if ours == theirs or theirs == base:
        return ours
    if ours == base:
        return theirs
    return _canonical(ours, theirs) if isinstance(ours, dict) else max(ours, theirs)


def merge_manifests(
    base: dict[str, Any] | None,
    ours: dict[str, Any],
    theirs: dict[str, Any],
) -> tuple[dict[str, Any], dict[str, int]]:
    """Union two inventories by stable ID against their merge base."""
    base_symbols = _symbols_by_id(base)
    ours_symbols = _symbols_by_id(ours)
    theirs_symbols = _symbols_by_id(theirs)
    merged: list[dict[str, Any]] = []
    conflicts: list[str] = []
    provenance = {"both": 0, "ours": 0, "theirs": 0}
    for identifier in sorted(ours_symbols.keys() | theirs_symbols.keys()):
        mine = ours_symbols.get(identifier)
        other = theirs_symbols.get(identifier)
        try:
            chosen = merge_symbol(identifier, base_symbols.get(identifier), mine, other)
        except MergeConflict as conflict:
            conflicts.append(str(conflict))
            continue
        if chosen is None:
            continue
        if chosen == mine and chosen == other:
            provenance["both"] += 1
        elif chosen == mine:
            provenance["ours"] += 1
        else:
            provenance["theirs"] += 1
        merged.append(chosen)
    if conflicts:
        raise MergeConflict(
            "both sides reviewed these entries and classify them differently; "
            "settle each in docs/api-inventory.json by hand:\n"
            + "\n".join(f"  {line}" for line in conflicts)
        )
    toolchain = _merge_value(
        (base or {}).get("toolchain"), ours.get("toolchain"), theirs.get("toolchain")
    )
    return CHECKER.build_manifest(merged, toolchain), provenance


# --------------------------------------------------------------------------
# Markdown


def split_units(text: str) -> list[str]:
    """Split a document into paragraphs, generated blocks emptied."""
    text = CHECKER.upgrade_legacy_summary(text)
    CHECKER.summary_blocks_in(text)
    units: list[str] = []
    position = 0
    for match in CHECKER.SUMMARY_BLOCK_PATTERN.finditer(text):
        units.extend(_paragraphs(text[position : match.start()]))
        units.append(CHECKER.summary_block(match["name"], ""))
        position = match.end()
    units.extend(_paragraphs(text[position:]))
    return units


def _paragraphs(segment: str) -> list[str]:
    # Split on exactly one blank line so that every byte inside a paragraph
    # (trailing spaces of a hard break, extra blank lines) survives a rejoin.
    segment = segment.strip("\n")
    return segment.split("\n\n") if segment else []


def join_units(units: list[str]) -> str:
    return "\n\n".join(units) + "\n"


def _key(unit: str) -> str:
    """Compare paragraphs byte for byte (one line per paragraph for diff3)."""
    return unit.replace("\n", "\x1f")


def _split_at_heading(units: list[str]) -> tuple[list[str], list[str]]:
    for index, unit in enumerate(units):
        if unit.startswith("#"):
            return units[:index], units[index:]
    return units, []


def _append_to_revision(base: list[str], revised: list[str], added: list[str]) -> list[str]:
    """One side appended to `base`, the other revised it: keep the appended text
    under the heading it was written below."""
    lead, sections = _split_at_heading(revised)
    if not sections:
        return revised + added
    if any(unit.startswith("#") for unit in base):
        raise MergeConflict(
            "docs/API_INVENTORY.md: one side changed headings where the other added text; "
            "the section the text belongs to is ambiguous. The text begins:\n"
            + "\n".join(f"  {unit[:72]}" for unit in added)
        )
    added_lead, added_sections = _split_at_heading(added)
    return lead + added_lead + sections + added_sections


def _resolve_hunk(ours: list[str], base: list[str], theirs: list[str]) -> list[str]:
    """Settle a paragraph-level conflict where both sides only added text."""

    def ordered(left: list[str], right: list[str]) -> list[str]:
        # Both sides inserted at the same point (left is ours, right theirs).
        # Paragraphs both inserted appear once. Each side keeps its own order,
        # theirs before ours, and every paragraph stays under the heading it
        # had: text that continues the preceding section goes before either
        # side's new headings.
        prefix = 0
        while prefix < min(len(left), len(right)) and left[prefix] == right[prefix]:
            prefix += 1
        suffix = 0
        while (
            suffix < min(len(left), len(right)) - prefix
            and left[-1 - suffix] == right[-1 - suffix]
        ):
            suffix += 1
        mine = left[prefix : len(left) - suffix]
        other = right[prefix : len(right) - suffix]
        mine_lead, mine_sections = _split_at_heading(mine)
        other_lead, other_sections = _split_at_heading(other)
        if (mine_sections or other_sections) and left[len(left) - suffix :]:
            raise MergeConflict(
                "docs/API_INVENTORY.md: both sides added a section at the same place "
                "before shared text; the placement of the shared text is ambiguous"
            )
        middle = other_lead + mine_lead + other_sections + mine_sections
        return left[:prefix] + middle + left[len(left) - suffix :]

    size = len(base)
    if size == 0:
        return ordered(ours, theirs)
    if ours[:size] == base and theirs[:size] == base:
        return base + ordered(ours[size:], theirs[size:])
    if ours[-size:] == base and theirs[-size:] == base:
        return ordered(ours[:-size], theirs[:-size]) + base
    if ours[:size] == base:
        return _append_to_revision(base, theirs, ours[size:])
    if theirs[:size] == base:
        return _append_to_revision(base, ours, theirs[size:])
    if ours[-size:] == base:
        return ours[:-size] + theirs
    if theirs[-size:] == base:
        return theirs[:-size] + ours
    raise MergeConflict(
        "docs/API_INVENTORY.md: both sides changed the same prose and the change "
        "cannot be placed automatically; the paragraphs involved begin:\n"
        + "\n".join(f"  ours:   {unit[:72]}" for unit in ours)
        + "\n"
        + "\n".join(f"  theirs: {unit[:72]}" for unit in theirs)
    )


def merge_prose(base: str | None, ours: str, theirs: str) -> str:
    """Three-way merge of two documents at paragraph granularity."""
    sides = {
        "ours": split_units(ours),
        "base": split_units(base) if base is not None else [],
        "theirs": split_units(theirs),
    }
    text_for: dict[str, str] = {}
    for name in ("base", "ours", "theirs"):  # later sides win the spelling
        for unit in sides[name]:
            text_for[_key(unit)] = unit
    with tempfile.TemporaryDirectory() as directory:
        paths = {}
        for name, units in sides.items():
            paths[name] = Path(directory) / name
            paths[name].write_text(
                "".join(f"{_key(unit)}\n" for unit in units), encoding="utf-8"
            )
        result = subprocess.run(
            [
                "git",
                "merge-file",
                "-p",
                "--diff3",
                f"--marker-size={MARKER_SIZE}",
                "-L",
                "ours",
                "-L",
                "base",
                "-L",
                "theirs",
                str(paths["ours"]),
                str(paths["base"]),
                str(paths["theirs"]),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
    if result.returncode < 0 or result.returncode > 127:
        raise CHECKER.InventoryError(f"git merge-file failed: {result.stderr.strip()}")
    merged: list[str] = []
    hunk: dict[str, list[str]] | None = None
    section = ""
    for line in result.stdout.split("\n")[:-1]:
        if line == "<" * MARKER_SIZE + " ours":
            hunk, section = {"ours": [], "base": [], "theirs": []}, "ours"
        elif hunk is not None and line == "|" * MARKER_SIZE + " base":
            section = "base"
        elif hunk is not None and line == "=" * MARKER_SIZE:
            section = "theirs"
        elif hunk is not None and line == ">" * MARKER_SIZE + " theirs":
            merged.extend(_resolve_hunk(hunk["ours"], hunk["base"], hunk["theirs"]))
            hunk = None
        elif hunk is not None:
            hunk[section].append(line)
        else:
            merged.append(line)
    return join_units([text_for[key] for key in merged])


def merge_documents(
    base: str | None, ours: str, theirs: str, manifest: dict[str, Any]
) -> str:
    return CHECKER.apply_summary(merge_prose(base, ours, theirs), manifest)


# --------------------------------------------------------------------------
# git plumbing


def git(*arguments: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(["git", *arguments], capture_output=True, text=True, check=False)
    if check and result.returncode != 0:
        raise CHECKER.InventoryError(
            f"git {' '.join(arguments)} failed: {result.stderr.strip()}"
        )
    return result


def show(ref: str, path: str) -> str | None:
    result = git("show", f"{ref}:{path}", check=False)
    return result.stdout if result.returncode == 0 else None


def parse_inventory(text: str | None, label: str) -> dict[str, Any] | None:
    if text is None:
        return None
    try:
        value = json.loads(text)
    except json.JSONDecodeError as error:
        raise CHECKER.InventoryError(f"{label}: {JSON_PATH} is not valid JSON: {error}")
    if not isinstance(value, dict):
        raise CHECKER.InventoryError(f"{label}: {JSON_PATH} is not a JSON object")
    return value


def verify(ref: str) -> str | None:
    result = git("rev-parse", "-q", "--verify", f"{ref}^{{commit}}", check=False)
    return result.stdout.strip() if result.returncode == 0 else None


def operation_in_progress() -> str | None:
    """Name a stopped operation whose sides are not a merge's HEAD/MERGE_HEAD."""
    for marker, name in (
        ("CHERRY_PICK_HEAD", "cherry-pick"),
        ("REVERT_HEAD", "revert"),
        ("rebase-merge", "rebase"),
        ("rebase-apply", "rebase"),
        ("SQUASH_MSG", "squash merge"),
    ):
        path = git("rev-parse", "--git-path", marker).stdout.strip()
        if path and Path(path).exists():
            return name
    if git("ls-files", "-u").stdout.strip():
        return "conflicted operation (the index has unmerged entries)"
    return None


def default_refs(ours: str | None, theirs: str | None) -> tuple[str, str]:
    """Use HEAD and MERGE_HEAD during a merge; otherwise require both refs."""
    if ours is not None and theirs is not None:
        return ours, theirs
    if verify("MERGE_HEAD") is None:
        operation = operation_in_progress()
        state = (
            f"a {operation} is in progress, and its sides are not HEAD and MERGE_HEAD"
            if operation
            else "no merge is in progress"
        )
        raise CHECKER.InventoryError(
            f"{state}; pass --ours REF --theirs REF (and --base REF where the "
            "merge base is not the right base, e.g. a cherry-pick: --ours HEAD "
            "--theirs CHERRY_PICK_HEAD --base CHERRY_PICK_HEAD^)"
        )
    return ours or "HEAD", theirs or "MERGE_HEAD"


class AmbiguousBase(CHECKER.InventoryError):
    """Several merge bases that differ: what both sides started from is unknown."""


def single_base(ours_ref: str, theirs_ref: str) -> str:
    """The merge base of two refs, refused when there is more than one.

    Two branches that merged each other's history have several. None of them is
    then the common state: one may lack a record another already holds.
    """
    result = git("merge-base", "--all", ours_ref, theirs_ref, check=False)
    bases = result.stdout.split()
    if result.returncode != 0 or not bases:
        raise CHECKER.InventoryError(
            f"{ours_ref} and {theirs_ref} have no merge base; pass --base REF"
        )
    contents = {(show(base, JSON_PATH), show(base, DOC_PATH)) for base in bases}
    if len(contents) > 1:
        raise AmbiguousBase(
            f"{ours_ref} and {theirs_ref} have {len(bases)} merge bases with different "
            "inventories (" + ", ".join(base[:12] for base in bases) + "); pass --base REF, "
            "the commit that holds what both sides started from"
        )
    return bases[0]


def base_texts(ours_ref: str, theirs_ref: str) -> tuple[str | None, str | None]:
    """Both files at the merge base: git's own base for a conflicted path of the
    merge in progress (with several merge bases it is their merge), else the
    single merge base's."""
    merge_head = verify("MERGE_HEAD")
    in_progress = (
        merge_head is not None
        and verify(ours_ref) == verify("HEAD")
        and verify(theirs_ref) == merge_head
    )
    texts: list[str | None] = []
    for path in (JSON_PATH, DOC_PATH):
        staged = git("show", f":1:{path}", check=False) if in_progress else None
        text = staged.stdout if staged is not None and staged.returncode == 0 else None
        if text is None or "<<<<<<< " in text:  # the bases themselves conflict
            text = show(single_base(ours_ref, theirs_ref), path)
        texts.append(text)
    return texts[0], texts[1]


def c_headers(manifest: dict[str, Any] | None) -> set[str]:
    return {
        str(symbol.get("source", "")).rsplit("/", 1)[-1]
        for symbol in _symbols_by_id(manifest).values()
        if symbol.get("language") == "c" and symbol.get("present") is True
    }


# --------------------------------------------------------------------------
# entry points


def _blob(spec: str, root: Path) -> str | None:
    result = git("-C", str(root), "show", spec, check=False)
    return result.stdout if result.returncode == 0 else None


def _clean_text_merge(base: str | None, ours: str, theirs: str) -> str | None:
    with tempfile.TemporaryDirectory() as directory:
        files = []
        for name, text in (("ours", ours), ("base", base or ""), ("theirs", theirs)):
            path = Path(directory) / name
            path.write_text(text, encoding="utf-8")
            files.append(str(path))
        result = subprocess.run(
            ["git", "merge-file", "-p", *files], capture_output=True, text=True, check=False
        )
    return result.stdout if result.returncode == 0 else None


def _without_labels(text: str | None) -> str | None:
    """Conflict markers without their labels, which `git checkout --merge` changes."""
    if text is None:
        return None
    return re.sub(r"^(<{7}|\|{7}|>{7}) .*$", r"\1", text, flags=re.MULTILINE)


def local_edits(root: Path) -> list[str]:
    """List target files holding work this script would overwrite.

    A target is safe to rewrite only in a state git itself produced. During a
    merge git's default strategy records what it wrote, conflict markers and
    merge driver results included, as the tree AUTO_MERGE: the file, and the
    index unless the path is still unmerged, must hold exactly that. Outside a
    merge both must hold HEAD's version.

    Without AUTO_MERGE (an older git, another strategy) a file is accepted when
    it is unmerged with conflict markers still in it, or when index and working
    tree both hold HEAD's version, the incoming side's version, or git's clean
    text merge of the two.
    """
    merging = verify("MERGE_HEAD") is not None
    automatic = (
        merging
        and git("rev-parse", "-q", "--verify", "AUTO_MERGE^{tree}", check=False).returncode == 0
    )
    edited: list[str] = []
    for path in (JSON_PATH, DOC_PATH):
        file_path = root / path
        worktree = file_path.read_text(encoding="utf-8") if file_path.exists() else None
        unmerged = bool(git("-C", str(root), "ls-files", "-u", "--", path).stdout.strip())
        if automatic:
            written = _blob(f"AUTO_MERGE:{path}", root)
            if unmerged:
                if _without_labels(worktree) != _without_labels(written):
                    edited.append(f"{path} (conflict already edited by hand, not staged)")
            else:
                index = _blob(f":{path}", root)
                if index != written:
                    edited.append(f"{path} (staged changes)")
                if worktree != index:
                    edited.append(f"{path} (unstaged changes)")
            continue
        if unmerged:
            if worktree is None or "<<<<<<< " not in worktree:
                edited.append(f"{path} (conflict already edited by hand, not staged)")
            continue
        index = _blob(f":{path}", root)
        if worktree != index:
            edited.append(f"{path} (unstaged changes)")
            continue
        head = _blob(f"HEAD:{path}", root)
        accepted = [head]
        if merging and head is not None:
            incoming = _blob(f"MERGE_HEAD:{path}", root)
            if incoming is not None:
                accepted.append(incoming)
                base_ref = git("-C", str(root), "merge-base", "HEAD", "MERGE_HEAD", check=False)
                base = (
                    _blob(f"{base_ref.stdout.split()[0]}:{path}", root)
                    if base_ref.returncode == 0 and base_ref.stdout.strip()
                    else None
                )
                clean = _clean_text_merge(base, head, incoming)
                if clean is not None:
                    accepted.append(clean)
        if index not in accepted:
            edited.append(f"{path} (staged changes)")
    return edited


def resolve(
    root: Path,
    ours_ref: str,
    theirs_ref: str,
    base_ref: str | None,
    regenerate: Callable[[dict[str, Any]], dict[str, Any]] | None,
    check: Callable[[], bool] | None,
    force_overwrite: bool = False,
) -> int:
    for ref in (ours_ref, theirs_ref, base_ref):
        if ref is not None and verify(ref) is None:
            raise CHECKER.InventoryError(f"not a commit: {ref}")
    edited = local_edits(root)
    if edited and not force_overwrite:
        raise CHECKER.InventoryError(
            "refusing to overwrite work in progress:\n"
            + "\n".join(f"  {item}" for item in edited)
            + "\nCommit it first (and pass --ours/--theirs to include that commit), "
            "or discard it with git checkout --merge -- <file> during a merge. "
            "--force-overwrite replaces it."
        )
    if base_ref is None:
        base_json, base_doc = base_texts(ours_ref, theirs_ref)
    else:
        base_json, base_doc = show(base_ref, JSON_PATH), show(base_ref, DOC_PATH)
    ours = parse_inventory(show(ours_ref, JSON_PATH), ours_ref)
    theirs = parse_inventory(show(theirs_ref, JSON_PATH), theirs_ref)
    base = parse_inventory(base_json, base_ref or "merge base")
    if ours is None or theirs is None:
        raise CHECKER.InventoryError(f"{JSON_PATH} is missing on one side")
    manifest, provenance = merge_manifests(base, ours, theirs)
    if regenerate is not None:
        manifest = regenerate(manifest)
    ours_doc, theirs_doc = show(ours_ref, DOC_PATH), show(theirs_ref, DOC_PATH)
    if ours_doc is None or theirs_doc is None:
        raise CHECKER.InventoryError(f"{DOC_PATH} is missing on one side")
    document = merge_documents(base_doc, ours_doc, theirs_doc, manifest)
    (root / JSON_PATH).write_text(CHECKER.manifest_text(manifest), encoding="utf-8")
    (root / DOC_PATH).write_text(document, encoding="utf-8")

    symbols = manifest["symbols"]
    present = [symbol for symbol in symbols if symbol.get("present") is True]
    pending = [s["id"] for s in symbols if s.get("reviewState") != CHECKER.REVIEWED]
    print(
        f"entries: {provenance['both']} identical on both sides, "
        f"{provenance['ours']} from ours ({ours_ref}), "
        f"{provenance['theirs']} from theirs ({theirs_ref})"
    )
    result_headers = c_headers(manifest)
    print(
        "C headers new relative to theirs: "
        + (", ".join(sorted(result_headers - c_headers(theirs))) or "none")
        + "; relative to ours: "
        + (", ".join(sorted(result_headers - c_headers(ours))) or "none")
    )
    by_language = {
        language: sum(1 for s in present if s.get("language") == language)
        for language in ("swift", "c")
    }
    print(
        f"totals: {len(present)} classified identities "
        f"(swift={by_language['swift']}, c={by_language['c']}), "
        f"{len(symbols) - len(present)} removal records, {len(pending)} pending review"
    )
    for identifier in pending[:20]:
        print(f"  pending review: {identifier}")
    if check is None:
        print(f"wrote {JSON_PATH} and {DOC_PATH} (not checked, not staged)")
        return 0
    if not check():
        print(
            f"wrote {JSON_PATH} and {DOC_PATH}, but the inventory check fails; "
            "fix what it reports, then git add both files",
            file=sys.stderr,
        )
        return 1
    git("-C", str(root), "add", "--", JSON_PATH, DOC_PATH)
    print(f"check passed; staged {JSON_PATH} and {DOC_PATH}")
    return 0


def merging_ref() -> str:
    """`git merge` names the commit being merged in a GITHEAD_<sha> variable;
    a rebase or cherry-pick does not."""
    heads = [
        key.removeprefix("GITHEAD_")
        for key in os.environ
        if re.fullmatch(r"GITHEAD_[0-9a-f]{40,64}", key)
    ]
    if len(heads) != 1:
        raise CHECKER.InventoryError(
            "cannot identify the commit being merged; run "
            "./scripts/resolve-api-inventory.sh after the merge stops"
        )
    return heads[0]


def document_left_stale(merged: dict[str, Any]) -> bool:
    """Whether git will take the document from one side without calling this
    driver (the sides agree, or only one changed it) although its generated
    blocks do not describe the merged JSON."""
    try:
        theirs_ref = merging_ref()
        base = show(single_base("HEAD", theirs_ref), DOC_PATH)
    except AmbiguousBase:
        raise  # git may not call the document's driver, so nothing else would report it
    except CHECKER.InventoryError:
        return False  # not a plain merge: the document's own driver call decides
    ours, theirs = show("HEAD", DOC_PATH), show(theirs_ref, DOC_PATH)
    taken = theirs if ours == base else ours if theirs in (ours, base) else None
    return taken is not None and CHECKER.apply_summary(taken, merged) != taken


def merge_driver(base_path: str, current_path: str, other_path: str, path: str) -> int:
    """Git merge driver: write the merge of %O/%A/%B into %A (= current)."""
    texts = {
        name: Path(file).read_text(encoding="utf-8")
        for name, file in (("base", base_path), ("ours", current_path), ("theirs", other_path))
    }
    try:
        if path.endswith("api-inventory.json"):
            merged, _ = merge_manifests(
                parse_inventory(texts["base"] or None, "base"),
                parse_inventory(texts["ours"], "ours") or {},
                parse_inventory(texts["theirs"], "theirs") or {},
            )
            result = CHECKER.manifest_text(merged)
            if document_left_stale(merged):
                Path(current_path).write_text(result, encoding="utf-8")
                print(
                    f"api-inventory merge driver: {path} is merged, but {DOC_PATH} still has "
                    "the old totals; run ./scripts/resolve-api-inventory.sh",
                    file=sys.stderr,
                )
                return 1
        else:
            # The document's numbers come from the merged JSON, which git has
            # not written yet.
            theirs_ref = merging_ref()
            base_ref = single_base("HEAD", theirs_ref)
            merged, _ = merge_manifests(
                parse_inventory(show(base_ref, JSON_PATH), "base"),
                parse_inventory(show("HEAD", JSON_PATH), "ours") or {},
                parse_inventory(show(theirs_ref, JSON_PATH), "theirs") or {},
            )
            result = merge_documents(texts["base"] or None, texts["ours"], texts["theirs"], merged)
    except CHECKER.InventoryError as error:
        print(f"api-inventory merge driver: {path}: {error}", file=sys.stderr)
        # Leave git's ordinary text merge in the file, but always report a
        # conflict: a text merge that happens to apply cleanly can still
        # combine two contradictory reviewed decisions.
        subprocess.run(
            ["git", "merge-file", "-L", "ours", "-L", "base", "-L", "theirs",
             current_path, base_path, other_path],
            check=False,
        )
        return 1
    Path(current_path).write_text(result, encoding="utf-8")
    return 0


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--ours", help="our side (default HEAD)")
    parser.add_argument("--theirs", help="their side (default MERGE_HEAD)")
    parser.add_argument("--base", help="merge base (default: git merge-base)")
    parser.add_argument(
        "--no-regenerate",
        action="store_true",
        help="do not re-extract technical fields from the working tree",
    )
    parser.add_argument(
        "--force-overwrite",
        action="store_true",
        help="replace staged or unstaged edits to the two files (never the default)",
    )
    parser.add_argument(
        "--merge-driver",
        nargs=4,
        metavar=("BASE", "CURRENT", "OTHER", "PATH"),
        help="act as a git merge driver (%%O %%A %%B %%P)",
    )
    return parser.parse_args()


def main() -> int:
    arguments = parse_arguments()
    if arguments.merge_driver:
        return merge_driver(*arguments.merge_driver)
    # Work in the checkout the command was run in, with that checkout's own
    # copy of the tooling, never in the checkout this script happens to live in.
    top = git("rev-parse", "--show-toplevel").stdout.strip()
    root = Path(top).resolve()
    if root != CHECKER.ROOT.resolve():
        local = root / "scripts" / "resolve-api-inventory.py"
        if not local.is_file():
            raise CHECKER.InventoryError(
                f"{root} has no scripts/resolve-api-inventory.py; run the script "
                "from within the checkout whose merge you are resolving"
            )
        os.execv(sys.executable, [sys.executable, str(local), *sys.argv[1:]])
    ours_ref, theirs_ref = default_refs(arguments.ours, arguments.theirs)

    def regenerate(manifest: dict[str, Any]) -> dict[str, Any]:
        # Re-pinning the toolchain is --write's job, not a merge's: refuse to
        # regenerate under a compiler other than the one both sides agreed on.
        active = CHECKER.active_toolchain_identity()
        drift = CHECKER.toolchain_drift_diagnostic(manifest["toolchain"], active)
        if drift is not None:
            raise CHECKER.InventoryError(
                drift + "\nOr resolve without extraction: --no-regenerate"
            )
        live_symbols, swift_platform = CHECKER.extract_live_surface()
        return CHECKER.refreshed_manifest(manifest, live_symbols, swift_platform, active)

    def check() -> bool:
        return subprocess.run([str(root / "scripts" / "check-api-inventory.sh")]).returncode == 0

    return resolve(
        root,
        ours_ref,
        theirs_ref,
        arguments.base,
        None if arguments.no_regenerate else regenerate,
        check,
        force_overwrite=arguments.force_overwrite,
    )


if __name__ == "__main__":
    try:
        sys.exit(main())
    except CHECKER.InventoryError as error:
        print(f"resolve-api-inventory: {error}", file=sys.stderr)
        sys.exit(1)
