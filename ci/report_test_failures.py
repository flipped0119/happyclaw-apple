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
import sys

MAX_TEXT = 600


def annotations(summary):
    out = []
    for failure in summary.get("testFailures", []) or []:
        text = " ".join(str(failure.get("failureText", "")).split())
        where = ""
        match = re.search(r"([\w./+-]+\.swift):(\d+)", text)
        if match:
            where = " file=%s,line=%s" % (match.group(1), match.group(2))
        name = failure.get("testName") or "?"
        target = failure.get("targetName")
        if target:
            name = "%s/%s" % (target, name)
        # Annotation messages end at a newline; '%' and ':' need no escaping in the message part.
        out.append("::error%s::%s: %s" % (where, name, text[:MAX_TEXT]))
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
        ],
    }
    got = annotations(fixture)
    want = [
        "::error file=HappyClawScrollRestoreUITests.swift,line=274::HappyClawUITests/"
        "testStayingAtBottomReturnsToNewestMessage(): HappyClawScrollRestoreUITests.swift:274: "
        "XCTAssertFalse failed - Resuming at the bottom must not leave the view in the history",
        "::error::testNoLocation(): Crash: HappyClaw (1234) signal 11",
    ]
    assert got == want, "\n".join(got)
    assert annotations({}) == []
    assert annotations({"testFailures": None}) == []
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
