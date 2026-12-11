#!/usr/bin/env python3
"""Checks Apps/iOS/TestPlans/*.xctestplan:
1. Valid JSON, non-empty testTargets, and listed in project.yml.
2. Target names exist in SOURCES, containerPath is 'container:HappyClaw.xcodeproj',
   target.identifier is a 24-character uppercase hex ID consistent across plans, and
   every selected/skipped test (Class or Class/testMethod()) exists in Swift sources.
3. Target identifiers match XcodeGen's generated PBXNativeTarget IDs (from --xcodeproj,
   an existing HappyClaw.xcodeproj, or an ephemeral ci/generate_project.rb run when
   xcodegen is installed)."""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXPECTED_CONTAINER = "container:HappyClaw.xcodeproj"
HEX_ID_RE = re.compile(r"^[0-9A-F]{24}$")
PBX_SECTION_RE = re.compile(
    r"/\*\s*Begin PBXNativeTarget section\s*\*/(.*?)/\*\s*End PBXNativeTarget section\s*\*/",
    re.S,
)
PBX_TARGET_ENTRY_RE = re.compile(
    r"^\s*([0-9A-F]{24})\s*/\*.*?\*/\s*=\s*\{(.*?)^\s*\};",
    re.M | re.S,
)
PBX_NAME_RE = re.compile(r'\bname\s*=\s*(?:"([^"]+)"|([A-Za-z0-9_.-]+))\s*;')


def default_sources(root: pathlib.Path) -> dict[str, pathlib.Path]:
    return {
        "HappyClawTests": root / "Apps/iOS/Tests",
        "HappyClawUITests": root / "Apps/iOS/UITests",
    }


def tests_in(directory: pathlib.Path) -> set[str]:
    found: set[str] = set()
    if not directory.is_dir():
        return found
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


def native_targets_from_pbxproj(pbxproj_text: str) -> dict[str, str]:
    section = PBX_SECTION_RE.search(pbxproj_text)
    if not section:
        raise ValueError("missing PBXNativeTarget section in project.pbxproj")
    targets: dict[str, str] = {}
    for match in PBX_TARGET_ENTRY_RE.finditer(section.group(1)):
        identifier, body = match.group(1), match.group(2)
        if "isa = PBXNativeTarget;" not in body:
            continue
        name_match = PBX_NAME_RE.search(body)
        if not name_match:
            continue
        name = name_match.group(1) or name_match.group(2)
        targets[name] = identifier
    if not targets:
        raise ValueError("no PBXNativeTarget entries parsed from project.pbxproj")
    return targets


def resolve_pbxproj_targets(
    root: pathlib.Path,
    xcodeproj: pathlib.Path | None,
    require_xcodegen: bool,
) -> tuple[dict[str, str] | None, str, list[str]]:
    if xcodeproj is not None:
        pbx = xcodeproj / "project.pbxproj" if xcodeproj.is_dir() else xcodeproj
        if not pbx.is_file():
            return None, "missing", [f"pbxproj not found at {pbx}"]
        try:
            return native_targets_from_pbxproj(pbx.read_text(encoding="utf-8")), str(pbx), []
        except ValueError as exc:
            return None, "invalid", [f"{pbx}: {exc}"]

    # --require-xcodegen compares against a freshly generated project, never a possibly stale checkout copy.
    existing = root / "HappyClaw.xcodeproj/project.pbxproj"
    if existing.is_file() and not require_xcodegen:
        try:
            return native_targets_from_pbxproj(existing.read_text(encoding="utf-8")), "HappyClaw.xcodeproj", []
        except ValueError as exc:
            return None, "invalid", [f"{existing}: {exc}"]

    if shutil.which("xcodegen") and shutil.which("ruby") and (root / "ci/generate_project.rb").is_file():
        with tempfile.TemporaryDirectory(prefix="hc-testplan-check-") as tmp:
            env = {
                **os.environ,
                "HAPPYCLAW_XCODEPROJ_DIR": tmp,
                "HAPPYCLAW_SYSTEM_EXTENSIONS": "",
                "HAPPYCLAW_ICLOUD_KVS": "",
                "HAPPYCLAW_APNS": "",
            }
            proc = subprocess.run(
                ["ruby", str(root / "ci/generate_project.rb")],
                cwd=str(root),
                env=env,
                capture_output=True,
                text=True,
            )
            if proc.returncode != 0:
                detail = (proc.stderr or proc.stdout).strip()
                return None, "failed", [f"XcodeGen generation failed: {detail}"]
            pbx = pathlib.Path(tmp) / "HappyClaw.xcodeproj/project.pbxproj"
            if not pbx.is_file():
                return None, "missing", ["XcodeGen completed without writing HappyClaw.xcodeproj/project.pbxproj"]
            try:
                return native_targets_from_pbxproj(pbx.read_text(encoding="utf-8")), "xcodegen", []
            except ValueError as exc:
                return None, "invalid", [f"generated project.pbxproj: {exc}"]

    if require_xcodegen:
        return None, "unavailable", ["xcodegen is required (--require-xcodegen) but not found on PATH"]
    return None, "skipped (xcodegen not installed)", []


def validate_plans(
    root: pathlib.Path,
    sources: dict[str, pathlib.Path] | None = None,
    native_targets: dict[str, str] | None = None,
) -> tuple[int, list[str]]:
    src_map = sources if sources is not None else default_sources(root)
    plans = sorted((root / "Apps/iOS/TestPlans").glob("*.xctestplan"))
    if not plans:
        return 0, ["no test plans found"]
    project_yml = root / "project.yml"
    if not project_yml.is_file():
        return len(plans), ["project.yml not found"]
    project = project_yml.read_text(encoding="utf-8")

    errors: list[str] = []
    seen_id_by_name: dict[str, tuple[str, str]] = {}
    seen_name_by_id: dict[str, tuple[str, str]] = {}
    known_tests_cache: dict[str, set[str]] = {}

    for plan in plans:
        try:
            data = json.loads(plan.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errors.append(f"{plan.name}: invalid JSON ({exc})")
            continue

        if f"path: Apps/iOS/TestPlans/{plan.name}" not in project:
            errors.append(f"{plan.name}: not listed in project.yml")

        test_targets = data.get("testTargets")
        if not isinstance(test_targets, list) or not test_targets:
            errors.append(f"{plan.name}: testTargets must be a non-empty list")
            continue

        for entry in test_targets:
            target = entry.get("target") if isinstance(entry, dict) else None
            if not isinstance(target, dict):
                errors.append(f"{plan.name}: testTargets entry missing target object")
                continue

            name = target.get("name")
            if not isinstance(name, str) or name not in src_map:
                errors.append(f"{plan.name}: unknown target {name!r}")
                continue

            container = target.get("containerPath")
            if container != EXPECTED_CONTAINER:
                errors.append(
                    f"{plan.name}: {name} containerPath {container!r} != {EXPECTED_CONTAINER!r}"
                )

            identifier = target.get("identifier")
            if not isinstance(identifier, str) or not HEX_ID_RE.fullmatch(identifier):
                errors.append(
                    f"{plan.name}: {name} identifier {identifier!r} is not a 24-char uppercase hex ID"
                )
            else:
                prev = seen_id_by_name.get(name)
                if prev and prev[0] != identifier:
                    errors.append(
                        f"{plan.name}: {name} identifier {identifier} disagrees with {prev[1]} ({prev[0]})"
                    )
                else:
                    seen_id_by_name[name] = (identifier, plan.name)

                other = seen_name_by_id.get(identifier)
                if other and other[0] != name:
                    errors.append(
                        f"{plan.name}: {name} shares identifier {identifier} with {other[0]} in {other[1]}"
                    )
                else:
                    seen_name_by_id[identifier] = (name, plan.name)

                if native_targets is not None:
                    expected_id = native_targets.get(name)
                    if expected_id is None:
                        errors.append(
                            f"{plan.name}: target {name} missing from XcodeGen PBXNativeTarget section"
                        )
                    elif identifier != expected_id:
                        errors.append(
                            f"{plan.name}: {name} identifier {identifier} != XcodeGen PBXNativeTarget {expected_id}"
                        )

            known = known_tests_cache.get(name)
            if known is None:
                known = tests_in(src_map[name])
                known_tests_cache[name] = known

            for field in ("selectedTests", "skippedTests"):
                for test in entry.get(field, []) or []:
                    if test not in known:
                        errors.append(f"{plan.name}: {name}/{test} ({field}) not found in sources")

    return len(plans), errors


def self_test() -> None:
    sample_pbx = """// !$*UTF8*$!
{
\tobjects = {
/* Begin PBXNativeTarget section */
\t\t59FCDDC8D163B7F65B7F3C98 /* HappyClawTests */ = {
\t\t\tisa = PBXNativeTarget;
\t\t\tname = HappyClawTests;
\t\t\tproductName = HappyClawTests;
\t\t};
\t\t86F32002B43509D0D1F3E4E3 /* HappyClawUITests */ = {
\t\t\tisa = PBXNativeTarget;
\t\t\tname = "HappyClawUITests";
\t\t\tproductName = HappyClawUITests;
\t\t};
/* End PBXNativeTarget section */
\t};
}
"""
    parsed = native_targets_from_pbxproj(sample_pbx)
    assert parsed == {
        "HappyClawTests": "59FCDDC8D163B7F65B7F3C98",
        "HappyClawUITests": "86F32002B43509D0D1F3E4E3",
    }, f"unexpected parsed targets: {parsed}"

    with tempfile.TemporaryDirectory(prefix="hc-check-test-plans-selftest-") as tmp:
        root = pathlib.Path(tmp)
        (root / "Apps/iOS/TestPlans").mkdir(parents=True)
        (root / "Apps/iOS/Tests").mkdir(parents=True)
        (root / "Apps/iOS/UITests").mkdir(parents=True)
        (root / "project.yml").write_text(
            "schemes:\n  HappyClaw:\n    test:\n      testPlans:\n"
            "        - path: Apps/iOS/TestPlans/Smoke.xctestplan\n"
            "        - path: Apps/iOS/TestPlans/Full.xctestplan\n",
            encoding="utf-8",
        )
        (root / "Apps/iOS/Tests/SampleTests.swift").write_text(
            "final class SampleTests: XCTestCase {\n    func testAlpha() {}\n}\n",
            encoding="utf-8",
        )
        (root / "Apps/iOS/UITests/SampleUITests.swift").write_text(
            "final class SampleUITests: XCTestCase {\n    @MainActor func testSmoke() {}\n}\n",
            encoding="utf-8",
        )

        def write_plan(name: str, unit_id: str, ui_id: str, selected_ui: list[str] | None = None,
                       container: str = EXPECTED_CONTAINER) -> None:
            ui_entry: dict[str, object] = {
                "target": {"containerPath": container, "identifier": ui_id, "name": "HappyClawUITests"}
            }
            if selected_ui is not None:
                ui_entry["selectedTests"] = selected_ui
            payload = {
                "configurations": [{"id": "1", "name": " Test Scheme Action", "options": {}}],
                "defaultOptions": {},
                "testTargets": [
                    {"target": {"containerPath": container, "identifier": unit_id, "name": "HappyClawTests"}},
                    ui_entry,
                ],
                "version": 1,
            }
            (root / "Apps/iOS/TestPlans" / name).write_text(json.dumps(payload), encoding="utf-8")

        write_plan(
            "Smoke.xctestplan",
            "59FCDDC8D163B7F65B7F3C98",
            "86F32002B43509D0D1F3E4E3",
            ["SampleUITests/testSmoke()"],
        )
        write_plan(
            "Full.xctestplan",
            "59FCDDC8D163B7F65B7F3C98",
            "86F32002B43509D0D1F3E4E3",
        )

        count, errs = validate_plans(root, native_targets=parsed)
        assert count == 2 and errs == [], f"expected clean plans, got {errs}"

        # Wrong XcodeGen PBXNativeTarget ID fails.
        _, errs = validate_plans(
            root,
            native_targets={
                "HappyClawTests": "000000000000000000000000",
                "HappyClawUITests": "86F32002B43509D0D1F3E4E3",
            },
        )
        assert any("!= XcodeGen PBXNativeTarget" in e for e in errs), f"expected ID mismatch error, got {errs}"

        # Missing target in PBXNativeTarget fails.
        _, errs = validate_plans(root, native_targets={"HappyClawTests": "59FCDDC8D163B7F65B7F3C98"})
        assert any("missing from XcodeGen PBXNativeTarget" in e for e in errs), f"expected missing target, got {errs}"

        # Cross-plan ID disagreement fails even when native_targets is None (Linux fallback).
        write_plan(
            "Full.xctestplan",
            "111111111111111111111111",
            "86F32002B43509D0D1F3E4E3",
        )
        _, errs = validate_plans(root, native_targets=None)
        assert any("disagrees with" in e for e in errs), f"expected cross-plan disagreement, got {errs}"

        # Wrong containerPath and missing selectedTests fail.
        write_plan(
            "Full.xctestplan",
            "59FCDDC8D163B7F65B7F3C98",
            "86F32002B43509D0D1F3E4E3",
            selected_ui=["SampleUITests/testRenamed()"],
            container="container:Other.xcodeproj",
        )
        _, errs = validate_plans(root, native_targets=parsed)
        assert any("containerPath" in e for e in errs), f"expected containerPath error, got {errs}"
        assert any("not found in sources" in e for e in errs), f"expected missing test error, got {errs}"

    print("check_test_plans self-test passed")


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate iOS .xctestplan files and target IDs.")
    parser.add_argument(
        "--xcodeproj",
        type=pathlib.Path,
        default=None,
        help="Path to HappyClaw.xcodeproj (or project.pbxproj) for PBXNativeTarget ID comparison.",
    )
    parser.add_argument(
        "--require-xcodegen",
        action="store_true",
        help="Fail if neither --xcodeproj/HappyClaw.xcodeproj nor xcodegen is available.",
    )
    parser.add_argument("--self-test", action="store_true", help="Run built-in unit tests.")
    args = parser.parse_args()

    if args.self_test:
        self_test()
        return 0

    native_targets, source_label, pbx_errors = resolve_pbxproj_targets(
        ROOT, args.xcodeproj, args.require_xcodegen
    )
    count, plan_errors = validate_plans(ROOT, native_targets=native_targets)
    errors = pbx_errors + plan_errors
    for err in errors:
        print(f"::error::{err}", file=sys.stderr)
    if errors:
        return 1
    print(f"{count} test plan(s) OK (target IDs: {source_label})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
