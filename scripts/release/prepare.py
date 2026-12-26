#!/usr/bin/env python3
"""Turn a checkout of main into a release, or say what still stands in the way. docs/RELEASING.md has the steps.

    scripts/release/prepare.py collect 3.0.0    changes files: the version, and the changelog from changelog.d
    scripts/release/prepare.py next             prints the version a rehearsal should use
    scripts/release/prepare.py check 3.0.0      changes nothing: exit status 3 and a list if something is left

Neither commits, tags or publishes. `collect` looks at everything before it changes anything, and can run again
when more entries have arrived. It needs the whole Git history: entries go in roughly the order they were
merged, for a person to rearrange.
"""
import argparse
import datetime
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
NUMBER = r"(?:0|[1-9]\d*)"
PART = rf"(?:{NUMBER}|\d*[A-Za-z][0-9A-Za-z]*)"
VERSION = re.compile(rf"{NUMBER}\.{NUMBER}\.{NUMBER}(?:-{PART}(?:\.{PART})*)?")
LONGEST = 31  # characters: the diagnostic records have no room for more
# Every place that names the library's own version: file, text around it. The sample and test apps have
# version numbers of their own.
PLACES = (
    ("Sources/CCyrinx/cyrinx_version_internal.h", '#define CYRINX_VERSION_STR "{}"'),
    ("Tests/CyrinxTests/CyrinxTests.swift", 'XCTAssertEqual(Cyrinx.version, "{}")'),
    ("README.md", "[latest release, {}](https://github.com/dweekly/cyrinx/releases/tag/v{})"),
    ("site/index.html", '"softwareVersion": "{}"'),
    ("site/index.html", 'releases/tag/v{}">Release</a>'),
    ("docs/ADD_TO_YOUR_APP.md", '.package(url: "https://github.com/dweekly/cyrinx.git", exact: "{}")'),
)
# The way to the stable codec: a test version, such as 3.0.0-beta.1, leaves it alone.
STABLE = (
    ("README.md", '.package(url: "https://github.com/dweekly/cyrinx.git", from: "{}")'),
    ("site/index.html", 'from: "{}"'),
)
# Said of something that no release has yet, in the pages people read first. Only a person can rewrite it.
FIRST_PAGES = ("README.md", "CHANGELOG.md", "site/index.html", "docs/ADD_TO_YOUR_APP.md", "docs/MESSAGING.md",
               "docs/RELEASE_3.0.md", "docs/LIVE_LINK.md", "docs/BATCH_PHY.md", "docs/APPLE_AUDIO.md", "docs/ANDROID_AUDIO.md")
ONLY_BEFORE = re.compile(
    r"not (?:yet )?(?:in (?:a|any) release|released|in (?:version )?\d\.\d)|on `main`, not"
    r'|branch:? (?:`main`|"main")|Released in \d|Version \S+ is the released library|and v2\S+ releases;')
TEST_VERSION = re.compile(r"\d+\.\d+\.\d+-[A-Za-z]+\.\d+")  # one that an earlier test version left behind
# A test compares this file with what the library writes, its version included.
FIXTURE = "Tests/Fixtures/diag/bundle-v1.json"
WAITING = re.compile(r"^## Unreleased(?: — )?(.*)$", re.M)
HEADING = re.compile(r"^## ", re.M)


def places(version):
    return PLACES if "-" in version else PLACES + STABLE


def pattern(text):
    return re.compile(re.escape(text).replace(r"\{\}", VERSION.pattern))


def entries(root):
    """The waiting changelog entries, oldest first."""
    log = subprocess.run(
        ["git", "log", "--reverse", "--diff-filter=A", "--format=", "--name-only", "--", "changelog.d"],
        cwd=root, check=True, capture_output=True, text=True).stdout.split("\n")
    files = {path for path in (root / "changelog.d").glob("*.md") if path.name != "README.md"}
    ordered = [path for path in dict.fromkeys(root / line for line in log if line) if path in files]
    return ordered + sorted(files - set(ordered))


def with_entries(changelog, version, date, files):
    """The changelog with one section for this version: the files' text, then what was called unreleased."""
    for file in files:
        if not file.read_text().startswith("- **"):
            sys.exit(f"{file.name}: an entry begins with '- **' (changelog.d/README.md)")
    waiting = "\n".join(file.read_text().strip("\n") for file in files) + "\n\n" if files else ""
    present = re.search(rf"^## v{re.escape(version)} — .*\n\n", changelog, re.M)
    if present:
        return changelog[:present.end()] + waiting + changelog[present.end():]
    first = HEADING.search(changelog)
    if first is None:
        sys.exit("CHANGELOG.md: no section headings")
    older = WAITING.sub(lambda found: "### " + (found[1][:1].upper() + found[1][1:] or "Other changes"),
                        changelog[first.start():])
    return f"{changelog[:first.start()]}## v{version} — {date}\n\n{waiting}{older}"


def tagged(root, version):
    return bool(subprocess.run(["git", "tag", "--list", f"v{version}"], cwd=root, check=True,
                               capture_output=True).stdout)


def collect(root, version, date):
    if tagged(root, version):
        sys.exit(f"v{version} exists already, and a version is never used twice")
    files = entries(root)
    changed = {}
    for name, text in places(version):
        before = changed.get(name) or (root / name).read_text()
        changed[name], count = pattern(text).subn(lambda _, text=text: text.replace("{}", version), before)
        if count == 0:
            sys.exit(f"{name}: found nothing like: {text}")
    changed["CHANGELOG.md"] = with_entries((root / "CHANGELOG.md").read_text(), version, date, files)
    for name, text in changed.items():
        (root / name).write_text(text)
    for file in files:
        file.unlink()
    print(f"version {version}; {len(files)} changelog entries collected")


def next_version(root):
    """The newest version in the changelog if it has no tag yet; otherwise one that no release will have."""
    newest = re.search(rf"^## v({VERSION.pattern}) — ", (root / "CHANGELOG.md").read_text(), re.M)[1]
    return "99.0.0" if tagged(root, newest) else newest


def check(root, version):
    """What is left to do, one line each."""
    left = []
    for name, text in places(version):
        found = pattern(text).findall((root / name).read_text())
        wrong = [each for each in found if each != text.replace("{}", version)]
        if wrong or not found:
            left.append(f"{name}: does not name {version}: {wrong[0] if wrong else text}")
    for name in FIRST_PAGES:
        page = (root / name).read_text()
        if name == "CHANGELOG.md":
            page = page[:HEADING.search(page).start()]
        # A phrase can be broken over two lines.
        page_text = re.sub(r"\s", " ", page)
        others = (found for found in TEST_VERSION.finditer(page_text) if found[0] != version)
        preview = [] if "-" in version else re.finditer(r"test version", page_text)
        for found in (*ONLY_BEFORE.finditer(page_text), *others, *preview):
            line = page.count("\n", 0, found.start()) + 1
            left.append(f"{name}:{line}: still true after the release? {found[0]}")
    if f'"library_version":"{version}"' not in (root / FIXTURE).read_text():
        left.append(f"{FIXTURE}: written by another version. On a Mac: "
                    "CYRINX_DIAG_WRITE_FIXTURES=1 swift test --filter exportMatchesTheCommittedFixture")
    waiting = entries(root)
    if waiting:
        left.append(f"changelog.d: {len(waiting)} entries not collected")
    changelog = (root / "CHANGELOG.md").read_text()
    if WAITING.search(changelog):
        left.append("CHANGELOG.md: still has an Unreleased section")
    sections = len(re.findall(rf"^## v{re.escape(version)} — ", changelog, re.M))
    if sections != 1:
        left.append(f"CHANGELOG.md: {sections} sections for v{version}, not 1")
    notes = root / f"docs/releases/v{version}.md"
    if not notes.exists() or not notes.read_text().strip():
        left.append(f"docs/releases/v{version}.md: no release notes")
    else:
        for number, line in enumerate(notes.read_text().splitlines(), 1):
            if re.search(r"\bOPEN\b|\*\*Draft", line):
                left.append(f"docs/releases/v{version}.md:{number}: not finished: {line.strip()[:80]}")
    return left


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("next", "collect", "check"))
    parser.add_argument("version", nargs="?", default="")
    parser.add_argument("--date", default=datetime.date.today().isoformat())
    parser.add_argument("--root", type=Path, default=ROOT)
    options = parser.parse_args()
    if options.command == "next":
        print(next_version(options.root))
        return 0
    if not VERSION.fullmatch(options.version) or len(options.version) > LONGEST:
        parser.error("the version is three numbers, such as 3.0.0, or one with a suffix, such as 3.0.0-beta.1")
    if options.command == "collect":
        collect(options.root, options.version, options.date)
        return 0
    left = check(options.root, options.version)
    print("\n".join(left) if left else f"Ready for v{options.version}.")
    return 3 if left else 0


if __name__ == "__main__":
    sys.exit(main())
