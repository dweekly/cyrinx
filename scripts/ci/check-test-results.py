"""Fail a CI job when a test suite skipped a test or ran none.

A skipped test has not passed, and a suite that found no tests proves nothing, yet both exit 0.

    check-test-results.py junit DIR...     JUnit XML under each DIR (Gradle's build/test-results)
    check-test-results.py swift-log FILE   the saved output of `swift test`
    check-test-results.py --self-test      run the negative controls below

Exit status 1 names every skipped or failed test found, or says that no test ran.
"""
import re
import sys
import tempfile
import xml.etree.ElementTree as ElementTree
from pathlib import Path

# Swift Testing: "Test name() skipped" / "Suite Name skipped"; XCTest: "Test Case '...' skipped"
# and the summary "Executed 5 tests, with 1 test skipped and 0 failures".
SWIFT_SKIP = re.compile(r"(\bTest\b.* skipped\b|\bSuite\b.* skipped\b|with [1-9][0-9]* tests? skipped)")
SWIFT_TESTING_RAN = re.compile(r"Test run with ([0-9]+) tests?\b.* passed")
XCTEST_RAN = re.compile(r"Executed ([0-9]+) tests?, with 0 failures")


def check_junit(directories):
    problems, total = [], 0
    reports = [path for directory in directories for path in sorted(Path(directory).rglob("TEST-*.xml"))]
    for path in reports:
        root = ElementTree.parse(path).getroot()
        for case in root.iter("testcase"):
            total += 1
            name = f"{case.get('classname')}.{case.get('name')}"
            for outcome in ("skipped", "failure", "error"):
                if case.find(outcome) is not None:
                    problems.append(f"{path}: {name} {outcome}")
    if total == 0:
        problems.append(f"no test results under {', '.join(map(str, directories))}")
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
    xctest_skip = "Executed 4 tests, with 1 test skipped and 0 failures (0 unexpected)\n"
    empty = "Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n"
    cases = [("junit", junit_ok, True), ("junit", junit_skip, False), ("junit", junit_fail, False),
             ("junit", None, False), ("swift", swift_ok, True), ("swift", swift_skip, False),
             ("swift", xctest_skip, False), ("swift", empty, False)]
    with tempfile.TemporaryDirectory() as tmp:
        for index, (kind, text, should_pass) in enumerate(cases):
            directory = Path(tmp) / str(index)
            directory.mkdir()
            if kind == "junit":
                if text is not None:
                    (directory / "TEST-x.xml").write_text(text)
                problems, _ = check_junit([directory])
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
