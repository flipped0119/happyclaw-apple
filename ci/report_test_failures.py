#!/usr/bin/env python3
"""Turn `xcrun xcresulttool get test-results summary --compact` JSON into GitHub annotations.

xcodebuild prints only test names, not failure reasons, when it runs several destinations in
parallel. ci/run_ios_smoke_and_audit.sh pipes the result bundle summary through this script, which
prints one `::error` line per failure, with file and line when the failure text carries them.

    report_test_failures.py < summary.json
    report_test_failures.py --self-test
"""
import json
import re
import subprocess
import sys

MAX_TEXT = 600


def escape_data(text):
    """Workflow command data: '%', CR and LF are percent-encoded, or GitHub decodes them."""
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def escape_property(text):
    return escape_data(text).replace(":", "%3A").replace(",", "%2C")


def repo_files():
    """Tracked files, so a bare file name from the failure text can become a repository path."""
    try:
        out = subprocess.run(["git", "ls-files"], capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    return out.splitlines()


def resolve_path(name, files):
    """The repository path for `name` when exactly one tracked file ends with it, else `name`."""
    if "/" in name and name in files:
        return name
    matches = [f for f in files if f == name or f.endswith("/" + name)]
    return matches[0] if len(matches) == 1 else name


def annotations(summary, files=None):
    files = repo_files() if files is None else files
    out = []
    for failure in summary.get("testFailures", []) or []:
        text = " ".join(str(failure.get("failureText", "")).split())
        where = ""
        match = re.search(r"([\w./+-]+\.swift):(\d+)", text)
        if match:
            path = resolve_path(match.group(1), files)
            where = " file=%s,line=%s" % (escape_property(path), match.group(2))
        name = failure.get("testName") or "?"
        target = failure.get("targetName")
        if target:
            name = "%s/%s" % (target, name)
        out.append("::error%s::%s" % (where, escape_data("%s: %s" % (name, text[:MAX_TEXT]))))
    return out


def self_test():
    fixture = {
        "title": "Test - HappyClaw",
        "result": "Failed",
        "testFailures": [
            {
                "testName": "testStayingAtBottomReturnsToNewestMessage()",
                "targetName": "HappyClawUITests",
                "failureText": "HappyClawScrollRestoreUITests.swift:274: XCTAssertFalse failed -\n Resuming at the bottom must not leave the view in the history",
                "testIdentifier": 1,
            },
            {"testName": "testNoLocation()", "failureText": "Crash: HappyClaw (1234) signal 11"},
            {"testName": "testPercent()", "failureText": "Expected 100% but got %0A"},
        ],
    }
    files = ["Apps/iOS/UITests/HappyClawScrollRestoreUITests.swift", "README.md"]
    got = annotations(fixture, files)
    want = [
        "::error file=Apps/iOS/UITests/HappyClawScrollRestoreUITests.swift,line=274::HappyClawUITests/"
        "testStayingAtBottomReturnsToNewestMessage(): HappyClawScrollRestoreUITests.swift:274: "
        "XCTAssertFalse failed - Resuming at the bottom must not leave the view in the history",
        "::error::testNoLocation(): Crash: HappyClaw (1234) signal 11",
        "::error::testPercent(): Expected 100%25 but got %250A",
    ]
    assert got == want, "\n".join(got)
    assert annotations({}, files) == []
    assert annotations({"testFailures": None}, files) == []
    # Ambiguous or unknown names stay as they are.
    assert resolve_path("A.swift", ["x/A.swift", "y/A.swift"]) == "A.swift"
    assert resolve_path("Missing.swift", files) == "Missing.swift"
    print("report_test_failures.py self-test passed")


def main():
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        return
    try:
        summary = json.load(sys.stdin)
    except ValueError:
        print("::warning::Could not read the test result summary (xcresulttool needs Xcode 16 or later)")
        return
    for line in annotations(summary):
        print(line)


if __name__ == "__main__":
    main()
