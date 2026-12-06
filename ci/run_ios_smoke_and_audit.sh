#!/usr/bin/env bash
# Runs real iOS Simulator Unit + UI smoke tests AND audits Simulator logs & crash reports
# (modeled after Persona's apple.sh diagnostic gate).
#
# Fails CI immediately if ANY of the following occur during UI navigation:
#   1. Any XCTest / XCUITest failure (including tapping into a chat session)
#   2. Any `UIObservationTrackingFeedbackLoopDetected` layout infinite loop assertion
#   3. Any `BUG IN CLIENT OF KVS` iCloud entitlement fault
#   4. Any `AttributeGraph: cycle` feedback warning
#   5. Any new `HappyClaw*.ips` crash report generated during the test run

set -euo pipefail

PROJECT_PATH="${PROJECT_PATH:-HappyClaw.xcodeproj}"
SCHEME="${SCHEME:-HappyClaw}"
DERIVED_DATA="${DERIVED_DATA:-DerivedData}"
SIM_UDID="${SIM_UDID:-}"

# Regenerate with the same opt-in capability flags as the archive. Custom projects remain caller-owned.
if [ "$PROJECT_PATH" = "HappyClaw.xcodeproj" ]; then
  ruby ci/generate_project.rb
fi

if [ -z "$SIM_UDID" ]; then
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
candidates = []
for runtime, devs in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devs:
        if d.get("isAvailable") and "iPhone" in d.get("name", ""):
            candidates.append((runtime, d.get("state") == "Booted", d["udid"], d["name"]))
candidates.sort(key=lambda x: (x[1], x[0]), reverse=True)
print(candidates[0][2] if candidates else "")
')"
fi

if [ -z "$SIM_UDID" ]; then
  echo "ERROR: No available iPhone Simulator found." >&2
  exit 1
fi

echo "=== Booting Simulator $SIM_UDID ==="
xcrun simctl boot "$SIM_UDID" 2>/dev/null || true
xcrun simctl bootstatus "$SIM_UDID" -b

START_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
MARKER_FILE="$(mktemp)"
trap 'rm -f "$MARKER_FILE"' EXIT
touch "$MARKER_FILE"

echo "=== Running xcodebuild test (Unit + XCUITest) on $SIM_UDID ==="
xcodebuild test \
  -project "$PROJECT_PATH" \
  -scheme "$SCHEME" \
  -destination "id=$SIM_UDID" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=YES \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  ONLY_ACTIVE_ARCH=YES

echo "=== Auditing Simulator logs since $START_ISO for layout loops, KVS faults, and crashes ==="
LOG_AUDIT="$(xcrun simctl spawn "$SIM_UDID" log show --start "$START_ISO" \
  --predicate 'process == "HappyClaw" AND (eventMessage CONTAINS "UIObservationTrackingFeedbackLoopDetected" OR eventMessage CONTAINS "Observation tracking feedback loop" OR eventMessage CONTAINS "BUG IN CLIENT OF KVS" OR eventMessage CONTAINS "AttributeGraph: cycle")' \
  --style compact 2>/dev/null | grep -E "UIObservationTrackingFeedbackLoopDetected|Observation tracking feedback loop|BUG IN CLIENT OF KVS|AttributeGraph: cycle" || true)"

FAIL=0
if [ -n "$LOG_AUDIT" ]; then
  COUNT="$(printf '%s\n' "$LOG_AUDIT" | wc -l | tr -d ' ')"
  echo "::error::Detected $COUNT fatal SwiftUI/UIKit runtime fault(s) in Simulator logs!" >&2
  printf '%s\n' "$LOG_AUDIT" | head -n 15 >&2
  FAIL=1
else
  echo "Runtime log audit clean: 0 feedback loops, 0 KVS faults, 0 AttributeGraph cycles."
fi

CRASH_REPORTS="$(find "$HOME/Library/Logs/DiagnosticReports" -name "*HappyClaw*.ips" -newer "$MARKER_FILE" 2>/dev/null || true)"
if [ -n "$CRASH_REPORTS" ]; then
  echo "::error::Detected HappyClaw crash report(s) during UI smoke tests:" >&2
  printf '%s\n' "$CRASH_REPORTS" >&2
  FAIL=1
else
  echo "Crash report audit clean: 0 new .ips crash reports."
fi

exit "$FAIL"
