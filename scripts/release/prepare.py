#!/usr/bin/env python3
"""Turn a checkout of main into a release, or say what still stands in the way. docs/RELEASING.md has the steps.

    scripts/release/prepare.py collect 3.0.0    changes files: the version, and the changelog from changelog.d
    scripts/release/prepare.py check 3.0.0      changes nothing: exit status 1 and a list if something is left

Neither commits, tags or publishes. `collect` needs the whole Git history: entries are put in the order they
were merged, for a person to rearrange.
"""
import argparse
import datetime
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
VERSION = re.compile(r"\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?")
# Every place that names the library's own version: file, text around it. The sample and test apps have
# version numbers of their own.
PLACES = (
    ("Sources/CCyrinx/cyrinx_version_internal.h", '#define CYRINX_VERSION_STR "{}"'),
    ("Tests/CyrinxTests/CyrinxTests.swift", 'XCTAssertEqual(Cyrinx.version, "{}")'),
    ("README.md", "[latest release, {}](https://github.com/dweekly/cyrinx/releases/tag/v{})"),
    ("README.md", '.package(url: "https://github.com/dweekly/cyrinx.git", from: "{}")'),
    ("site/index.html", '"softwareVersion": "{}"'),
    ("site/index.html", 'from: "{}"'),
    ("site/index.html", 'releases/tag/v{}">Release</a>'),
)
# Text that is true only until the release: only a person can rewrite it.
ONLY_BEFORE = (
    ("README.md", "not in 2.0"),
    ("docs/ADD_TO_YOUR_APP.md", "not in a release"),
    ("docs/ADD_TO_YOUR_APP.md", "not in version 2.0"),
    ("docs/ADD_TO_YOUR_APP.md", 'branch: "main"'),
    ("site/index.html", "Version 2.0 is the released library"),
    ("site/index.html", "Released in 2.0"),
    ("CHANGELOG.md", "has public v1.0.0 and v2.0.0 releases;"),
)
WAITING = "## Unreleased — "


def pattern(text):
    number = VERSION.pattern.replace("(-", "(?:-")
    return re.compile(re.escape(text).replace(r"\{\}", number))


def entries(root):
    """The waiting changelog entries, oldest first."""
    log = subprocess.run(
        ["git", "log", "--reverse", "--diff-filter=A", "--format=", "--name-only", "--", "changelog.d"],
        cwd=root, check=True, capture_output=True, text=True).stdout.split("\n")
    files = {path for path in (root / "changelog.d").glob("*.md") if path.name != "README.md"}
    ordered = [path for path in dict.fromkeys(root / line for line in log if line) if path in files]
    return ordered + sorted(files - set(ordered))


def collect(root, version, date):
    for name, text in PLACES:
        path = root / name
        changed, count = pattern(text).subn(lambda _, text=text: text.replace("{}", version), path.read_text())
        if count == 0:
            sys.exit(f"{name}: found nothing like: {text}")
        path.write_text(changed)
    path = root / "CHANGELOG.md"
    before, mark, after = path.read_text().partition(WAITING)
    files = entries(root)
    if not mark and not files:
        sys.exit("CHANGELOG.md: nothing waits for a release")
    if not mark:
        before, mark, after = before.partition("\n## ")
        before += "\n"
        after = "## " + after
    else:
        after = re.sub(f"^{WAITING}(.)", lambda found: "### " + found[1].upper(), mark + after, flags=re.M)
    waiting = "\n".join(file.read_text().strip("\n") for file in files)
    path.write_text(f"{before}## v{version} — {date}\n\n" + (f"{waiting}\n\n" if waiting else "") + after)
    for file in files:
        file.unlink()
    print(f"version {version}; {len(files)} changelog entries collected")


def check(root, version):
    """What is left to do, one line each."""
    left = []
    for name, text in PLACES:
        found = pattern(text).findall((root / name).read_text())
        wrong = [each for each in found if each != text.replace("{}", version)]
        if wrong or not found:
            left.append(f"{name}: does not name {version}: {wrong[0] if wrong else text}")
    for name, text in ONLY_BEFORE:
        if text in (root / name).read_text():
            left.append(f"{name}: no longer true after the release: {text}")
    waiting = entries(root)
    if waiting:
        left.append(f"changelog.d: {len(waiting)} entries not collected")
    changelog = (root / "CHANGELOG.md").read_text()
    if WAITING in changelog:
        left.append("CHANGELOG.md: still has an Unreleased section")
    if f"## v{version} — " not in changelog:
        left.append(f"CHANGELOG.md: no section for v{version}")
    notes = root / f"docs/releases/v{version}.md"
    if not notes.exists():
        left.append(f"docs/releases/v{version}.md: no release notes")
    else:
        for number, line in enumerate(notes.read_text().splitlines(), 1):
            if re.search(r"\bOPEN\b|\*\*Draft", line):
                left.append(f"docs/releases/v{version}.md:{number}: not finished: {line.strip()[:80]}")
    return left


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("collect", "check"))
    parser.add_argument("version")
    parser.add_argument("--date", default=datetime.date.today().isoformat())
    parser.add_argument("--root", type=Path, default=ROOT)
    options = parser.parse_args()
    if not VERSION.fullmatch(options.version):
        parser.error("the version is three numbers, such as 3.0.0, or one with a suffix, such as 3.0.0-beta.1")
    if options.command == "collect":
        collect(options.root, options.version, options.date)
        return 0
    left = check(options.root, options.version)
    print("\n".join(left) if left else f"Ready for v{options.version}.")
    return bool(left)


if __name__ == "__main__":
    sys.exit(main())
