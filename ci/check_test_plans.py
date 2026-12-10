#!/usr/bin/env python3
"""Checks Apps/iOS/TestPlans/*.xctestplan: valid JSON, target names match project.yml, and every
selected test (Class or Class/testMethod()) exists in the target's sources, so a renamed test
fails here instead of silently dropping out of the release Smoke plan."""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCES = {"HappyClawTests": ROOT / "Apps/iOS/Tests", "HappyClawUITests": ROOT / "Apps/iOS/UITests"}


def tests_in(directory):
    found = set()
    for path in directory.rglob("*.swift"):
        cls = None
        for line in path.read_text(encoding="utf-8").splitlines():
            m = re.match(r"\s*(?:final\s+)?(?:@MainActor\s+)?(?:final\s+)?class\s+(\w+)\s*:", line)
            if m:
                cls = m.group(1)
                found.add(cls)
            m = re.match(r"\s*(?:@MainActor\s+)?func\s+(test\w+)\s*\(", line)
            if m and cls:
                found.add(f"{cls}/{m.group(1)}()")
    return found


def main():
    plans = sorted((ROOT / "Apps/iOS/TestPlans").glob("*.xctestplan"))
    if not plans:
        sys.exit("no test plans found")
    project = (ROOT / "project.yml").read_text(encoding="utf-8")
    errors = []
    for plan in plans:
        data = json.loads(plan.read_text(encoding="utf-8"))
        if f"path: Apps/iOS/TestPlans/{plan.name}" not in project:
            errors.append(f"{plan.name}: not listed in project.yml")
        for entry in data["testTargets"]:
            name = entry["target"]["name"]
            if name not in SOURCES:
                errors.append(f"{plan.name}: unknown target {name}")
                continue
            known = tests_in(SOURCES[name])
            for test in entry.get("selectedTests", []):
                if test not in known:
                    errors.append(f"{plan.name}: {name}/{test} not found in sources")
    for e in errors:
        print(f"::error::{e}", file=sys.stderr)
    if errors:
        sys.exit(1)
    print(f"{len(plans)} test plan(s) OK")


if __name__ == "__main__":
    main()
