#!/usr/bin/env bash
# Architecture guards for RFC-0001. Baseline values may only go down.
#   bash ci/check_architecture_guards.sh            check against ci/architecture-baseline.txt
#   bash ci/check_architecture_guards.sh --print    print current values in baseline format
#   bash ci/check_architecture_guards.sh --tighten  rewrite the baseline with current values (refuses to raise any value)
# Compatible with bash 3.2 (no associative arrays).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
BASELINE="ci/architecture-baseline.txt"
FILE_CAP=800
SRC_DIRS=(Packages/*/Sources Apps)

swift_sources() {
  find "${SRC_DIRS[@]}" -type f -name '*.swift' -not -path '*/Tests/*' 2>/dev/null | LC_ALL=C sort
}

count_token() {
  # count occurrences (not lines) of a fixed string in production sources
  swift_sources | tr '\n' '\0' | xargs -0 grep -oF -- "$1" 2>/dev/null | wc -l | tr -d ' '
}

current_values() {
  local appstore_lines
  appstore_lines="$(find Packages -type f -name 'AppStore*.swift' -path '*/Sources/*' -print0 | xargs -0 cat 2>/dev/null | wc -l | tr -d ' ')"
  echo "metric appstore_lines ${appstore_lines}"
  echo "metric is_demo_mode $(count_token 'isDemoMode')"
  echo "metric is_current_generation $(count_token 'isCurrentGeneration(')"
  local view_api
  view_api="$(find Packages/HappyClawFeatures/Sources -type f -name '*.swift' \( -path '*/Features/*' -o -path '*/Shell/*' \) -print0 \
    | xargs -0 grep -oF '.apiClient' 2>/dev/null | wc -l | tr -d ' ')"
  echo "metric view_api_client ${view_api}"
  swift_sources | while IFS= read -r f; do
    n="$(wc -l < "$f" | tr -d ' ')"
    if [ "$n" -gt "$FILE_CAP" ]; then echo "file ${f} ${n}"; fi
  done
}

baseline_value() {
  # $1 = kind (metric|file), $2 = key
  awk -v k="$1" -v n="$2" '$1==k && $2==n {print $3; found=1} END {if(!found) print ""}' "$BASELINE"
}

mode="${1:-check}"
CURRENT="$(current_values)"

if [ "$mode" = "--print" ]; then
  echo "$CURRENT"
  exit 0
fi

[ -f "$BASELINE" ] || { echo "ERROR: missing $BASELINE" >&2; exit 1; }

fail=0
while read -r kind key value; do
  [ -n "$kind" ] || continue
  limit="$(baseline_value "$kind" "$key")"
  if [ -z "$limit" ]; then
    if [ "$kind" = "file" ]; then
      echo "ERROR: $key has $value lines (cap $FILE_CAP). Split it; new files must not exceed the cap." >&2
    else
      echo "ERROR: metric $key missing from $BASELINE" >&2
    fi
    fail=1
  elif [ "$value" -gt "$limit" ]; then
    echo "ERROR: $kind $key = $value, baseline $limit. This number may only go down (see ARCHITECTURE.md §5)." >&2
    fail=1
  fi
done <<< "$CURRENT"

if [ "$mode" = "--tighten" ]; then
  [ "$fail" -eq 0 ] || { echo "Refusing to tighten: current values exceed baseline." >&2; exit 1; }
  {
    echo "# Architecture baseline (RFC-0001). Values may only go down."
    echo "# Regenerate after shrinking: bash ci/check_architecture_guards.sh --tighten"
    echo "$CURRENT"
  } > "$BASELINE"
  echo "Baseline tightened."
  exit 0
fi

# Hard rules (no baseline)
if grep -rlE --include='*.swift' '^[[:space:]]*import[[:space:]]+SwiftUI' \
  Packages/HappyClawKit/Sources \
  Packages/HappyClawCore/Sources \
  Packages/HappyClawDiagnostics/Sources \
  Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens 2>/dev/null; then
  echo "ERROR: HappyClawKit / HappyClawCore / HappyClawDiagnostics / HappyClawDesignTokens must not import SwiftUI." >&2
  fail=1
fi

# Package split (#85): DesignTokens stays free of business packages; Kit stays free of diagnostics/MetricKit/ASR.
if grep -rlE --include='*.swift' '^[[:space:]]*import[[:space:]]+(HappyClawCore|HappyClawKit|HappyClawDiagnostics|HappyClawFeatures)' \
  Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens 2>/dev/null; then
  echo "ERROR: HappyClawDesignTokens must not import any business package (#85)." >&2
  fail=1
fi
if grep -rlE --include='*.swift' '^[[:space:]]*import[[:space:]]+(MetricKit|HappyClawDiagnostics|SherpaOnnx)' \
  Packages/HappyClawKit/Sources 2>/dev/null; then
  echo "ERROR: HappyClawKit must stay pure (no MetricKit, HappyClawDiagnostics, or SherpaOnnx) (#85)." >&2
  fail=1
fi
if grep -rlF --include='*.swift' 'NSSetUncaughtExceptionHandler' Packages/HappyClawKit/Sources 2>/dev/null; then
  echo "ERROR: Uncaught exception handler belongs in HappyClawDiagnostics, not HappyClawKit (#85)." >&2
  fail=1
fi

# Native iOS UX guards (moved from ios-ci.yml per #85 / R0-7.7): keyed by Swift type or module
# directory instead of individual filenames so refactors splitting files do not break CI.
require_in_dir() {
  local dir="$1" pattern="$2" reason="$3"
  if ! grep -rqF --include='*.swift' -- "$pattern" "$dir" 2>/dev/null; then
    echo "ERROR: UX guard failed ($reason): expected '$pattern' under $dir" >&2
    fail=1
  fi
}

forbid_in_dir() {
  local dir="$1" pattern="$2" reason="$3"
  if grep -rnF --include='*.swift' -- "$pattern" "$dir" 2>/dev/null; then
    echo "ERROR: UX guard failed ($reason): forbidden '$pattern' under $dir" >&2
    fail=1
  fi
}

# Checks the Swift file(s) declaring `struct <type_name>` (file-level scope, not AST-scoped
# to the struct body), so moving or renaming files keeps working without brittle path pinning.
require_in_type() {
  local type_name="$1" pattern="$2" reason="$3"
  local files
  files="$(grep -rlE --include='*.swift' "^[[:space:]]*(public[[:space:]]+|internal[[:space:]]+|private[[:space:]]+|fileprivate[[:space:]]+)?struct[[:space:]]+${type_name}[[:space:]]*[:<]" Packages/HappyClawFeatures/Sources 2>/dev/null || true)"
  if [ -z "$files" ]; then
    echo "ERROR: UX guard failed ($reason): could not find 'struct $type_name' in HappyClawFeatures" >&2
    fail=1
    return
  fi
  if ! printf '%s\n' "$files" | tr '\n' '\0' | xargs -0 grep -qF -- "$pattern" 2>/dev/null; then
    echo "ERROR: UX guard failed ($reason): expected '$pattern' in file defining struct $type_name" >&2
    fail=1
  fi
}

require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures" ".hcDirectoryRowActions(for:" "directory rows apply .hcDirectoryRowActions(for:)"
forbid_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell" "DisclosureGroup(" "Shell directory views must not use DisclosureGroup (swipe-action leakage)"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell" ".searchable(" "Shell session directory stays searchable"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell" "HCToastCapsule(" "Shell renders feedback via HCToastCapsule"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" "onScrollGeometryChange" "Chat uses native onScrollGeometryChange"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" "HCApprovalCard(" "Chat uses HCApprovalCard"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" "HCTaskRows(" "Chat uses HCTaskRows"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" "fileImporter(" "Chat supports fileImporter"
require_in_type "ModelPickerSheet" "List {" "ModelPickerSheet uses native List"
require_in_type "ModelPickerSheet" ".searchable(" "ModelPickerSheet is searchable"
require_in_type "ModelPickerSheet" "HCSheetClose" "ModelPickerSheet uses HCSheetClose"
require_in_type "PlatformHubView" "List {" "PlatformHubView uses native List"
require_in_type "AppearanceSettingsView" "Form {" "AppearanceSettingsView uses native Form"
require_in_type "ServerLoginView" "Form {" "ServerLoginView uses native Form"
require_in_type "AgentsFeatureView" "List {" "AgentsFeatureView uses native List"
require_in_type "AutomationsFeatureView" "List {" "AutomationsFeatureView uses native List"
require_in_type "MemoryFeatureView" "List {" "MemoryFeatureView uses native List"
require_in_type "MonitorFeatureView" "List {" "MonitorFeatureView uses native List"

# Resume/reconnect (#109): scene phases reach sync only through HappyClawSceneView → AppResumeController.
phase_feeders="$(swift_sources | tr '\n' '\0' | xargs -0 grep -lE 'resume\.(update|remove)\(scene:' 2>/dev/null | grep -vx 'Apps/Shared/HappyClawSceneView.swift' || true)"
if [ -n "$phase_feeders" ]; then
  echo "ERROR: only Apps/Shared/HappyClawSceneView.swift may feed scene phases to AppResumeController:" >&2
  echo "$phase_feeders" >&2
  fail=1
fi
if swift_sources | tr '\n' '\0' | xargs -0 grep -lF 'handleAppDidBecomeActive' 2>/dev/null; then
  echo "ERROR: handleAppDidBecomeActive is gone; foreground sync goes through AppResumeController (#109)." >&2
  fail=1
fi

# Stale baseline entries for files that shrank under the cap or were removed: ask to tighten
stale="$(awk '$1=="file" {print $2}' "$BASELINE" | while IFS= read -r f; do
  if ! grep -q "^file ${f} " <<< "$CURRENT"; then echo "$f"; fi
done)"
if [ -n "$stale" ]; then
  echo "NOTE: these files are now under the cap or gone; run --tighten to drop them from the baseline:" >&2
  echo "$stale" >&2
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "Architecture guards passed."
