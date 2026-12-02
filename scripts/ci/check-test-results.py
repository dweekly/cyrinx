"""Fail a CI job when a test suite skipped a test or ran none.

A skipped test has not passed, and a suite that found no tests proves nothing, yet both exit 0.

    check-test-results.py junit DIR...         JUnit XML under each DIR (Gradle's build/test-results);
                                               every DIR must hold at least one test
    check-test-results.py swift-log FILE       the saved output of `swift test`
    check-test-results.py unittest-log FILE    the saved output of `python -m unittest`
    check-test-results.py --self-test      run the negative controls below

Exit status 1 names every skipped or failed test found, or says that no test ran.
"""
import re
import sys
import tempfile
import xml.etree.ElementTree as ElementTree
from pathlib import Path

# Swift Testing: "Test name() skipped" / "Suite "Display name" skipped"; XCTest:
# "Test Case '-[A b]' skipped" and the summary "Executed 5 tests, with 1 test skipped and 0 failures".
# The outcome is the word right after the test's name (an identifier, or a quoted display name), so a
# passing test whose display name contains "skipped" does not match.
SWIFT_NAME = r'(?:"(?:[^"\\]|\\.)*"|\S+)'
SWIFT_SKIP = re.compile(r"(\b(?:Test|Suite) " + SWIFT_NAME + r" skipped\b|\bTest Case '[^']*' skipped\b"
                        r"|with [1-9][0-9]* tests? skipped)")
SWIFT_TESTING_RAN = re.compile(r"Test run with ([0-9]+) tests?\b.* passed")
XCTEST_RAN = re.compile(r"Executed ([0-9]+) tests?, with 0 failures")
UNITTEST_RAN = re.compile(r"^Ran ([0-9]+) tests? in ")
UNITTEST_RESULT = re.compile(r"^(OK|FAILED)\b(.*)$")


def check_junit(directories):
    """Each directory is one requested test task and must have run at least one test."""
    problems, total = [], 0
    for directory in directories:
        ran = 0
        for path in sorted(Path(directory).rglob("TEST-*.xml")):
            root = ElementTree.parse(path).getroot()
            for case in root.iter("testcase"):
                ran += 1
                name = f"{case.get('classname')}.{case.get('name')}"
                for outcome in ("skipped", "failure", "error"):
                    if case.find(outcome) is not None:
                        problems.append(f"{path}: {name} {outcome}")
        if ran == 0:
            problems.append(f"no test results under {directory}")
        total += ran
    return problems, total


def check_unittest_log(path):
    problems, total, result = [], 0, None
    for line in Path(path).read_text(errors="replace").splitlines():
        found = UNITTEST_RAN.search(line)
        if found:
            total = int(found.group(1))
        found = UNITTEST_RESULT.search(line)
        if found:
            result = line.strip()
            if found.group(1) == "FAILED" or "skipped" in found.group(2) or "expected failures" in found.group(2):
                problems.append(f"{path}: {result}")
    if result is None:
        problems.append(f"{path}: no unittest result line")
    if total == 0:
        problems.append(f"{path}: no unittest test ran")
    return problems, total


def check_swift_log(path):
    problems, total = [], 0
    for line in Path(path).read_text(errors="replace").splitlines():
        if SWIFT_SKIP.search(line):
            problems.append(f"{path}: {line.strip()}")
        for pattern in (SWIFT_TESTING_RAN, XCTEST_RAN):
            found = pattern.search(line)
            if found:
                total = max(total, int(found.group(1))) if pattern is XCTEST_RAN else total + int(found.group(1))
    if total == 0:
        problems.append(f"{path}: no Swift Testing or XCTest test ran")
    return problems, total


def self_test():
    """Each control must be refused; the clean inputs must pass."""
    junit_ok = '<testsuite><testcase classname="A" name="b"/></testsuite>'
    junit_skip = '<testsuite><testcase classname="A" name="b"><skipped/></testcase></testsuite>'
    junit_fail = '<testsuite><testcase classname="A" name="b"><failure/></testcase></testsuite>'
    swift_ok = "✔ Test run with 75 tests in 13 suites passed after 1.195 seconds.\n"
    swift_skip = swift_ok + "􀙟 Test disabledOne() skipped.\n"
    swift_named_skip = swift_ok + '􀙟 Test "a display name" skipped: "not on Linux"\n'
    xctest_case_skip = swift_ok + "Test Case '-[CyrinxTests.A testB]' skipped (0.001 seconds).\n"
    # A passing test whose display name says "skipped" (a real title in this repository).
    swift_name_says_skipped = (
        '✔ Test "unrelated launch arguments (e.g. Xcode/XCTest injected flags) are skipped harmlessly" '
        "passed after 0.001 seconds.\n" + swift_ok)
    xctest_skip = "Executed 4 tests, with 1 test skipped and 0 failures (0 unexpected)\n"
    empty = "Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n"
    unittest_ok = "Ran 53 tests in 0.011s\n\nOK\n"
    unittest_skip = "Ran 53 tests in 0.011s\n\nOK (skipped=1)\n"
    unittest_none = "Ran 0 tests in 0.000s\n\nOK\n"
    cases = [("junit", junit_ok, True), ("junit", junit_skip, False), ("junit", junit_fail, False),
             ("junit", None, False), ("junit-pair", junit_ok, False), ("swift", swift_ok, True),
             ("swift", swift_skip, False), ("swift", swift_named_skip, False),
             ("swift", xctest_case_skip, False), ("swift", swift_name_says_skipped, True),
             ("swift", xctest_skip, False), ("swift", empty, False),
             ("unittest", unittest_ok, True), ("unittest", unittest_skip, False),
             ("unittest", unittest_none, False)]
    with tempfile.TemporaryDirectory() as tmp:
        for index, (kind, text, should_pass) in enumerate(cases):
            directory = Path(tmp) / str(index)
            directory.mkdir()
            if kind == "junit":
                if text is not None:
                    (directory / "TEST-x.xml").write_text(text)
                problems, _ = check_junit([directory])
            elif kind == "junit-pair":
                # One task with results and one that produced none must not pool into a pass.
                (directory / "TEST-x.xml").write_text(text)
                problems, _ = check_junit([directory, directory / "absent"])
            elif kind == "unittest":
                (directory / "log").write_text(text)
                problems, _ = check_unittest_log(directory / "log")
            else:
                (directory / "log").write_text(text)
                problems, _ = check_swift_log(directory / "log")
            if (not problems) != should_pass:
                print(f"self-test failed on control {index} ({kind}): {problems}", file=sys.stderr)
                return 1
    print(f"self-test passed ({len(cases)} controls)")
    return 0


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    if len(argv) >= 3 and argv[1] == "junit":
        problems, total = check_junit(argv[2:])
    elif len(argv) == 3 and argv[1] == "swift-log":
        problems, total = check_swift_log(argv[2])
    elif len(argv) == 3 and argv[1] == "unittest-log":
        problems, total = check_unittest_log(argv[2])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        print(f"{len(problems)} problem(s); a skipped test has not passed", file=sys.stderr)
        return 1
    print(f"{total} tests ran; none skipped or failed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
