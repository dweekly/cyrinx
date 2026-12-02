"""Check that every relative link in the tracked Markdown files points at a tracked file.

A target is checked against the files git tracks (or a directory holding one), not the working
tree, so a link to a local, ignored file such as one under artifacts/ fails here as it would for
a reader of a clean checkout.

Both inline links and reference definitions (`[name]: path`) are checked. Links with a scheme (https:, mailto:) and same-page anchors are not followed; a link's own
#anchor is ignored, only its path is checked. Fenced code blocks and inline code are skipped.

    check-doc-links.py              check the tracked Markdown files of this checkout
    check-doc-links.py --self-test  require planted missing and untracked targets to be reported
"""
import os
import re
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FENCE_OPEN = re.compile(r"^[ \t]*(`{3,}|~{3,})")
INLINE_CODE = re.compile(r"`[^`\n]*`")
# A link destination: <anything but a newline or ">"> (spaces allowed) or a run without spaces.
DEST = r"(?:<([^<>\n]*)>|([^\s()<>]+))"
TITLE = r"""(?:\s+(?:"[^"]*"|'[^']*'|\([^)]*\)))?"""
# Inline links and images. The link text may hold one level of brackets, so the outer link of a
# linked image ([![alt](image.png)](target)) matches too; the lookahead lets the inner image
# match as well.
LINK = re.compile(r"(?=\[((?:[^\[\]]|\[[^\]]*\])*)\]\(\s*" + DEST + TITLE + r"\s*\))")
# Reference definitions, also inside block quotes; the destination may be on the next line.
REFERENCE = re.compile(r"^ {0,3}(?:>[ \t]?)*[ \t]*\[(?!\^)[^\]]+\]:[ \t]*\n?(?:[ \t]*>)*[ \t]*" + DEST, re.M)
SCHEME = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")


def tracked_paths(files):
    """The tracked files and every directory that holds one, as normalized relative paths."""
    paths = {"."}
    for name in files:
        parts = Path(name).parts
        paths.update(Path(*parts[:end]).as_posix() for end in range(1, len(parts) + 1))
    return paths


def strip_fences(text):
    """Drop fenced code blocks, including ones indented inside list items."""
    kept, fence = [], None
    for line in text.splitlines(keepends=True):
        if fence is None:
            found = FENCE_OPEN.match(line)
            if found:
                fence = found.group(1)
            else:
                kept.append(line)
        elif line.strip().startswith(fence) and set(line.strip()) == {fence[0]}:
            fence = None
    return "".join(kept)


def broken_links(root, files, tracked):
    broken, checked = [], 0
    for name in files:
        path = root / name
        text = INLINE_CODE.sub("", strip_fences(path.read_text(errors="replace")))
        targets = [match.group(2) or match.group(3) for match in LINK.finditer(text)]
        targets += [match.group(1) or match.group(2) for match in REFERENCE.finditer(text)]
        for target in targets:
            if SCHEME.match(target) or target.startswith("#"):
                continue
            relative = urllib.parse.unquote(target.split("#", 1)[0].split("?", 1)[0])
            if not relative:
                continue
            checked += 1
            resolved = Path(relative.lstrip("/")) if relative.startswith("/") else Path(name).parent / relative
            if os.path.normpath(resolved).replace(os.sep, "/") not in tracked:
                broken.append(f"{name}: {target}")
    return broken, checked


def self_test():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "docs").mkdir()
        (root / "present.md").write_text("ok\n")
        (root / "untracked.md").write_text("on disk, not tracked\n")
        (root / "docs/doc.md").write_text("[fine](../present.md#top) [dir](.) [web](https://example.com) "
                                          "`[code](absent-in-code.md)`\n[gone](absent.md) "
                                          "[local](../untracked.md)\nSee [spec][spec].\n\n"
                                          "[spec]: ../absent-reference.md\n[ok]: ../present.md\n\n"
                                          "1. A list item with a code sample:\n\n   ```text\n"
                                          "   [example](example-in-fence.md)\n   ```\n\n"
                                          "````\n```\n[nested](nested-in-fence.md)\n````\n\n"
                                          "[titled](absent-titled.md 'Title')\n\n"
                                          "[wrapped]:\n  absent-wrapped.md\n\n"
                                          "[spaced](<../present.md copy>) [r][copy]\n\n"
                                          "[copy]: <../present.md copy>\n\n"
                                          "[![badge](../present.md)](absent-outer.md)\n\n"
                                          "> [quoted]: absent-quoted.md\n")
        files = ["present.md", "docs/doc.md"]
        broken, checked = broken_links(root, files, tracked_paths(files))
    expected = ["docs/doc.md: absent.md", "docs/doc.md: ../untracked.md", "docs/doc.md: absent-titled.md",
                "docs/doc.md: ../present.md copy", "docs/doc.md: absent-outer.md",
                "docs/doc.md: ../absent-reference.md", "docs/doc.md: absent-wrapped.md",
                "docs/doc.md: ../present.md copy", "docs/doc.md: absent-quoted.md"]
    if sorted(broken) != sorted(expected) or checked != 13:
        print(f"self-test failed: broken={broken} checked={checked}", file=sys.stderr)
        return 1
    print("self-test passed: missing, untracked and reference-style targets were reported; links in "
          "code, including indented fences, were not")
    return 0


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    files = subprocess.run(["git", "ls-files", "-z", "*.md"], cwd=ROOT, check=True,
                           capture_output=True).stdout.decode().split("\0")
    # Tracked files that are also in the working tree, so an unstaged deletion counts as missing.
    files = [name for name in files if name and (ROOT / name).exists()]
    tracked = tracked_paths(name for name in subprocess.run(
        ["git", "ls-files", "-z"], cwd=ROOT, check=True, capture_output=True).stdout.decode().split("\0")[:-1]
        if (ROOT / name).exists())
    broken, checked = broken_links(ROOT, files, tracked)
    for line in broken:
        print(f"broken link: {line}", file=sys.stderr)
    if broken:
        return 1
    print(f"Documentation links passed ({checked} relative links checked).")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
