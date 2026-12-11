#!/usr/bin/env bash
# Runs real iOS Simulator Unit + UI smoke tests AND audits Simulator logs & crash reports
# (modeled after Persona's apple.sh diagnostic gate + SimSlim daemon trimming).
#
# Resource optimizations:
#   - Boots native arm64 simulator when on Apple Silicon
#   - Disables heavyweight non-essential background daemons inside the simulator
#     (Siri, Spotlight indexing, PhotoAnalysis, FitnessIntelligence, News, CloudKit)
#     cutting simulator RAM footprint by ~50% and accelerating XCUITest startup
#   - Reuses CLONED_SOURCE_PACKAGES_DIR when set (avoids re-resolving SwiftPM packages)
#   - Builds once (build-for-testing) and runs test-without-building on every destination
#     (SIM_UDID plus EXTRA_SIM_UDIDS) from the same products: concurrently on the self-hosted Mac,
#     one simulator at a time on GitHub-hosted runners (CONCURRENT_DESTINATIONS)
#   - Boots simulators after the build. CI creates a fresh simulator per job and deletes it at the
#     end (.github/actions/ci-simulator); persistent simulators (SIM_PERSISTENT=1, local use) are
#     never erased or deleted, only the app is uninstalled before testing
#   - Optionally shuts the simulators down on exit (SHUTDOWN_AFTER_TEST=1), persistent ones too:
#     a warm boot of an existing device takes seconds, while idle booted simulators hold memory
#     that a shared 16 GB Mac pays for in swap on the data volume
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
CLONED_SOURCE_PACKAGES_DIR="${CLONED_SOURCE_PACKAGES_DIR:-}"
SHUTDOWN_AFTER_TEST="${SHUTDOWN_AFTER_TEST:-0}"
# Default off locally so developer simulators keep Siri/Spotlight intact; CI sets TRIM_SIM_DAEMONS=1 explicitly.
TRIM_SIM_DAEMONS="${TRIM_SIM_DAEMONS:-0}"
# On a shared Mac other tools may run HappyClaw in their own simulators; set to 1 to count only
# crash reports that come from SIM_UDID (simulator crash reports embed the device's data path).
CRASH_REPORT_FILTER_UDID="${CRASH_REPORT_FILTER_UDID:-0}"
# Space-separated UDIDs tested together with SIM_UDID from the same build (e.g. an iPad).
EXTRA_SIM_UDIDS="${EXTRA_SIM_UDIDS:-}"
# A hung test fails by name after this many seconds instead of holding the job until its timeout.
TEST_ALLOWANCE_SECONDS="${TEST_ALLOWANCE_SECONDS:-300}"
# 1 = the simulators are long-lived CI devices: never erased; uninstall the app before testing.
SIM_PERSISTENT="${SIM_PERSISTENT:-0}"
# 1 = reuse an existing build-for-testing product in DERIVED_DATA.
SKIP_BUILD="${SKIP_BUILD:-0}"
# 1 = boot all simulators and test them in one concurrent xcodebuild run; 0 = boot, test, audit and
# shut down one simulator at a time. Concurrent testing needs the self-hosted Mac's CPU and memory;
# on the 3-core GitHub-hosted VMs it made UI test timeouts fail, so it defaults to SIM_PERSISTENT.
CONCURRENT_DESTINATIONS="${CONCURRENT_DESTINATIONS:-$SIM_PERSISTENT}"
APP_BUNDLE_ID="${APP_BUNDLE_ID:-io.happyclaw.ios}"
# Optional space-separated `-only-testing:` specifiers (e.g. "HappyClawUITests/HappyClawLoopbackE2EUITests").
ONLY_TESTING="${ONLY_TESTING:-}"
# Optional test plan of the HappyClaw scheme (Smoke or Full; empty = the scheme's default plan, Full).
TEST_PLAN="${TEST_PLAN:-}"
# Parallel test workers (simulator clones) per destination, split by test class; 0 or 1 = serial.
PARALLEL_WORKERS="${PARALLEL_WORKERS:-0}"
case "$TEST_PLAN" in ''|Smoke|Full) ;; *) echo "::error::Unknown TEST_PLAN: $TEST_PLAN" >&2; exit 2 ;; esac
case "$PARALLEL_WORKERS" in ''|*[!0-9]*) echo "::error::PARALLEL_WORKERS must be a number" >&2; exit 2 ;; esac
# Optional directory where extracted XCTAttachment screenshots, .ips crash reports, and .xcresult bundles are copied.
ARTIFACT_DIR="${ARTIFACT_DIR:-}"
# Whether to copy raw .xcresult bundles into ARTIFACT_DIR/xcresults: auto (only on test failure), always, or never.
# On self-hosted runners (RUNNER_ENVIRONMENT=self-hosted) raw .xcresult export is unconditionally disabled so
# host computer names and absolute paths are never published as public CI artifacts.
EXPORT_XCRESULTS="${EXPORT_XCRESULTS:-auto}"
if [ "${RUNNER_ENVIRONMENT:-}" = "self-hosted" ] && [ "$EXPORT_XCRESULTS" != "never" ]; then
  echo "Note: skipping raw .xcresult export on self-hosted runner to avoid publishing host metadata."
  EXPORT_XCRESULTS="never"
fi

# Validate ONLY_TESTING upfront so typos or invalid specifiers fail before building or booting simulators.
ONLY_TESTING_ARGS=()
if [ -n "$ONLY_TESTING" ]; then
  read -r -a _only_targets <<< "$ONLY_TESTING"
  for _target in "${_only_targets[@]}"; do
    if [[ ! "$_target" =~ ^[A-Za-z0-9_]+(/[A-Za-z0-9_]+){0,2}$ ]]; then
      echo "::error::Invalid ONLY_TESTING target identifier: $_target" >&2
      exit 1
    fi
    ONLY_TESTING_ARGS+=("-only-testing:$_target")
  done
  unset _only_targets _target
fi

# Regenerate with the same opt-in capability flags as the archive. Custom projects remain caller-owned.
if [ "$PROJECT_PATH" = "HappyClaw.xcodeproj" ]; then
  ruby ci/generate_project.rb
  python3 -I "$(dirname "$0")/check_test_plans.py" --xcodeproj "$PROJECT_PATH"
fi

SCRIPT_START_EPOCH="$(date +%s)"
BUILD_DURATION_SECONDS=0
TEST_DURATION_SECONDS=0

format_mmss() {
  local s="${1:-0}"
  printf '%dm %02ds' "$((s / 60))" "$((s % 60))"
}

if [ -z "$SIM_UDID" ]; then
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
candidates = []
for runtime, devs in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devs:
        if d.get("isAvailable") and "iPhone" in d.get("name", "") and "Duo" not in d.get("name", ""):
            candidates.append((runtime, d.get("state") == "Booted", d["udid"], d["name"]))
candidates.sort(key=lambda x: (x[1], x[0]), reverse=True)
print(candidates[0][2] if candidates else "")
')"
fi

if [ -z "$SIM_UDID" ]; then
  echo "ERROR: No available iPhone Simulator found." >&2
  exit 1
fi

trim_simulator_background_daemons() {
  local udid="$1"
  local services=(
    com.apple.assistantd
    com.apple.siriactionsd
    com.apple.siriknowledged
    com.apple.suggestd
    com.apple.corespotlightd
    com.apple.photoanalysisd
    com.apple.mediaanalysisd
    com.apple.cloudd
    com.apple.bird
    com.apple.fitnessintelligenced
    com.apple.newsd
    com.apple.parsec-fbf
    com.apple.duetexpertd
    com.apple.triald
  )
  local disabled=0
  for svc in "${services[@]}"; do
    if xcrun simctl spawn "$udid" launchctl disable "system/$svc" >/dev/null 2>&1; then
      disabled=$((disabled + 1))
    fi
    xcrun simctl spawn "$udid" launchctl kill SIGTERM "system/$svc" >/dev/null 2>&1 || true
  done
  echo "SimSlim daemon trim applied to $udid ($disabled non-essential daemons disabled)."
}

ALL_UDIDS=("$SIM_UDID")
for extra in $EXTRA_SIM_UDIDS; do
  ALL_UDIDS+=("$extra")
done

boot_simulator() {
  local udid="$1"
  if [ "$(uname -m)" = "arm64" ]; then
    xcrun simctl boot "$udid" --arch=arm64 2>/dev/null || xcrun simctl boot "$udid" 2>/dev/null || true
  else
    xcrun simctl boot "$udid" 2>/dev/null || true
  fi
}

MARKER_FILE="$(mktemp)"
cleanup() {
  rm -f "$MARKER_FILE"
  if [ "$SHUTDOWN_AFTER_TEST" = "1" ]; then
    for udid in "${ALL_UDIDS[@]}"; do
      xcrun simctl shutdown "$udid" 2>/dev/null || true
    done
  fi
}
trap cleanup EXIT

XCODE_COMMON_ARGS=(
  -project "$PROJECT_PATH"
  -scheme "$SCHEME"
  -derivedDataPath "$DERIVED_DATA"
)
if [ -n "$CLONED_SOURCE_PACKAGES_DIR" ]; then
  XCODE_COMMON_ARGS+=(-clonedSourcePackagesDirPath "$CLONED_SOURCE_PACKAGES_DIR")
fi

if [ "$SKIP_BUILD" != "1" ]; then
  BUILD_ARGS=(
    -skipPackagePluginValidation
    -skipMacroValidation
    -enableCodeCoverage NO
  )
  # Only pin package versions when a resolved file exists; otherwise the first resolution must run.
  if [ -f "$PROJECT_PATH/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" ]; then
    BUILD_ARGS+=(-disableAutomaticPackageResolution)
  fi
  echo "=== Building for testing (once for all destinations) ==="
  _build_start_epoch="$(date +%s)"
  # Ad-hoc signing stays on: the app and UI test runner need their entitlements applied in the simulator.
  xcodebuild build-for-testing \
    "${XCODE_COMMON_ARGS[@]}" \
    -destination "id=$SIM_UDID" \
    "${BUILD_ARGS[@]}" \
    -showBuildTimingSummary \
    CODE_SIGNING_ALLOWED=YES \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="" \
    PROVISIONING_PROFILE_SPECIFIER="" \
    ONLY_ACTIVE_ARCH=YES \
    COMPILER_INDEX_STORE_ENABLE=NO \
    DEBUG_INFORMATION_FORMAT=dwarf
  BUILD_DURATION_SECONDS="$(( $(date +%s) - _build_start_epoch ))"
  unset _build_start_epoch
fi

prepare_simulator() {
  local udid="$1"
  xcrun simctl bootstatus "$udid" -b
  if [ "$TRIM_SIM_DAEMONS" = "1" ]; then
    trim_simulator_background_daemons "$udid"
  fi
  if [ "$SIM_PERSISTENT" = "1" ]; then
    # Start from a clean app install instead of erasing the whole device.
    for bundle in "$APP_BUNDLE_ID" "$APP_BUNDLE_ID.tests" "$APP_BUNDLE_ID.uitests.xctrunner" "$APP_BUNDLE_ID.uitests"; do
      xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
      xcrun simctl uninstall "$udid" "$bundle" >/dev/null 2>&1 || true
    done
  fi
}

FAIL=0
RUN_INDEX=0

# run_tests <udid>...: one xcodebuild test-without-building run on the given destinations.
run_tests() {
  local args=() udid status=0
  for udid in "$@"; do
    args+=(-destination "id=$udid")
  done
  if [ -n "$TEST_PLAN" ]; then
    args+=(-testPlan "$TEST_PLAN")
  fi
  if [ "${#ONLY_TESTING_ARGS[@]}" -gt 0 ]; then
    args+=("${ONLY_TESTING_ARGS[@]}")
  fi
  if [ "$PARALLEL_WORKERS" -gt 1 ]; then
    args+=(-parallel-testing-enabled YES -parallel-testing-worker-count "$PARALLEL_WORKERS")
  else
    args+=(-parallel-testing-enabled NO)
  fi
  echo "=== Running tests${TEST_PLAN:+ (plan $TEST_PLAN)}${PARALLEL_WORKERS:+, $PARALLEL_WORKERS worker(s)} (Unit + XCUITest) on $* ${ONLY_TESTING:+(filter: $ONLY_TESTING)} ==="
  RUN_INDEX=$((RUN_INDEX + 1))
  local bundle="$DERIVED_DATA/Logs/Test/ci-run-$RUN_INDEX.xcresult"
  local _test_start_epoch
  _test_start_epoch="$(date +%s)"
  rm -rf "$bundle"
  xcodebuild test-without-building \
    "${XCODE_COMMON_ARGS[@]}" \
    "${args[@]}" \
    -resultBundlePath "$bundle" \
    -test-iterations 10 \
    -run-tests-until-failure \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance "${TEST_ALLOWANCE_SECONDS:-300}" \
    -maximum-test-execution-time-allowance "${TEST_ALLOWANCE_SECONDS:-300}" \
    -enableCodeCoverage NO || status=$?
  TEST_DURATION_SECONDS="$(( TEST_DURATION_SECONDS + $(date +%s) - _test_start_epoch ))"
  export_run_artifacts "$bundle" "$RUN_INDEX" "$status"
  if [ "$status" -ne 0 ]; then
    echo "::error::xcodebuild test-without-building failed with exit code $status" >&2
    report_test_failures "$bundle"
    FAIL=1
  fi
}

# Export extracted XCTAttachment files (screenshots, accessibility trees) on every run, plus raw
# .xcresult bundles when tests fail (or EXPORT_XCRESULTS=always) so CI artifacts stay fast to download.
export_run_artifacts() {
  local bundle="$1" run_idx="$2" run_status="${3:-0}"
  [ -n "$ARTIFACT_DIR" ] || return 0
  [ -d "$bundle" ] || return 0
  local attach_dir="$ARTIFACT_DIR/attachments/ci-run-$run_idx"
  mkdir -p "$attach_dir"
  if xcrun xcresulttool export attachments --path "$bundle" --output-path "$attach_dir" >/dev/null 2>&1; then
    local exported_count
    exported_count="$(find "$attach_dir" -type f ! -name 'manifest.json' 2>/dev/null | wc -l | tr -d ' ')"
    echo "Exported $exported_count test attachment(s) from ci-run-$run_idx.xcresult into $attach_dir."
  else
    echo "Note: xcresulttool export attachments returned non-zero for ci-run-$run_idx.xcresult."
  fi
  if [ "$EXPORT_XCRESULTS" = "always" ] || [ "$EXPORT_XCRESULTS" = "1" ] || { [ "$EXPORT_XCRESULTS" = "auto" ] && [ "$run_status" -ne 0 ]; }; then
    local xcresults_dir="$ARTIFACT_DIR/xcresults"
    mkdir -p "$xcresults_dir"
    rm -rf "$xcresults_dir/ci-run-$run_idx.xcresult"
    cp -R "$bundle" "$xcresults_dir/ci-run-$run_idx.xcresult" || true
  fi
}

# Parallel destinations print only test names, not why they failed. Read the reasons back from the
# result bundle and emit one annotation per failure (file and line when the message carries them).
report_test_failures() {
  local bundle="$1"
  [ -d "$bundle" ] || return 0
  xcrun xcresulttool get test-results summary --path "$bundle" --compact 2>/dev/null \
    | python3 -I "$(dirname "$0")/report_test_failures.py" || true
}

audit_simulator_logs() {
  local udid="$1" log_audit count
  echo "=== Auditing Simulator $udid logs since $START_ISO for layout loops, KVS faults, and crashes ==="
  log_audit="$(xcrun simctl spawn "$udid" log show --start "$START_ISO" \
    --predicate 'process == "HappyClaw" AND (eventMessage CONTAINS "UIObservationTrackingFeedbackLoopDetected" OR eventMessage CONTAINS "Observation tracking feedback loop" OR eventMessage CONTAINS "BUG IN CLIENT OF KVS" OR eventMessage CONTAINS "AttributeGraph: cycle")' \
    --style compact 2>/dev/null | grep -E "UIObservationTrackingFeedbackLoopDetected|Observation tracking feedback loop|BUG IN CLIENT OF KVS|AttributeGraph: cycle" || true)"
  if [ -n "$log_audit" ]; then
    count="$(printf '%s\n' "$log_audit" | wc -l | tr -d ' ')"
    echo "::error::Detected $count fatal SwiftUI/UIKit runtime fault(s) in Simulator $udid logs!" >&2
    printf '%s\n' "$log_audit" | head -n 15 >&2
    FAIL=1
  else
    echo "Runtime log audit clean: 0 feedback loops, 0 KVS faults, 0 AttributeGraph cycles."
  fi
}

START_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
touch "$MARKER_FILE"

# Simulators are booted after the build so compilation does not compete with a cold boot;
# persistent CI simulators are already booted (or were booting during the build).
if [ "$CONCURRENT_DESTINATIONS" = "1" ]; then
  for udid in "${ALL_UDIDS[@]}"; do
    echo "=== Preparing Simulator $udid ==="
    boot_simulator "$udid"
  done
  for udid in "${ALL_UDIDS[@]}"; do
    prepare_simulator "$udid"
  done
  run_tests "${ALL_UDIDS[@]}"
  for udid in "${ALL_UDIDS[@]}"; do
    audit_simulator_logs "$udid"
  done
else
  for udid in "${ALL_UDIDS[@]}"; do
    echo "=== Preparing Simulator $udid ==="
    boot_simulator "$udid"
    prepare_simulator "$udid"
    run_tests "$udid"
    audit_simulator_logs "$udid"
    if [ "$SHUTDOWN_AFTER_TEST" = "1" ]; then
      # Free the VM's memory before the next simulator boots.
      xcrun simctl shutdown "$udid" 2>/dev/null || true
    fi
  done
fi

CRASH_REPORTS="$(find "$HOME/Library/Logs/DiagnosticReports" -name "*HappyClaw*.ips" -newer "$MARKER_FILE" 2>/dev/null || true)"
if [ -n "$CRASH_REPORTS" ] && [ "$CRASH_REPORT_FILTER_UDID" = "1" ]; then
  OURS=""
  OTHER_REPORTS=""
  while IFS= read -r report; do
    [ -n "$report" ] || continue
    matched=0
    for udid in "${ALL_UDIDS[@]}"; do
      if grep -q "$udid" "$report"; then matched=1; break; fi
    done
    if [ "$matched" = "1" ]; then
      OURS="${OURS}${report}"$'\n'
    else
      OTHER_REPORTS="${OTHER_REPORTS}${report}"$'\n'
    fi
  done <<< "$CRASH_REPORTS"
  CRASH_REPORTS="${OURS%$'\n'}"
  if [ -n "$OTHER_REPORTS" ]; then
    echo "Ignoring $(printf '%s' "$OTHER_REPORTS" | grep -c .) crash report(s) from other simulators on this Mac."
  fi
fi
if [ -n "$CRASH_REPORTS" ]; then
  echo "::error::Detected HappyClaw crash report(s) during UI smoke tests:" >&2
  while IFS= read -r report; do
    [ -n "$report" ] || continue
    echo "${report/#$HOME/~}" >&2
  done <<< "$CRASH_REPORTS"
  if [ -n "$ARTIFACT_DIR" ]; then
    mkdir -p "$ARTIFACT_DIR/crash-reports"
    while IFS= read -r report; do
      [ -f "$report" ] || continue
      if ! python3 -I "$(dirname "$0")/sanitize_crash_report.py" "$report" "$ARTIFACT_DIR/crash-reports/$(basename "$report")"; then
        echo "Warning: failed to sanitize crash report $(basename "$report"); skipping artifact copy." >&2
      fi
    done <<< "$CRASH_REPORTS"
  fi
  FAIL=1
else
  echo "Crash report audit clean: 0 new .ips crash reports."
fi

TOTAL_DURATION_SECONDS="$(( $(date +%s) - SCRIPT_START_EPOCH ))"
EFFECTIVE_PLAN="${TEST_PLAN:-Full}"
RUNNER_KIND="${RUNNER_ENVIRONMENT:-local}"
if [ "$EFFECTIVE_PLAN" = "Smoke" ]; then
  BUDGET_MINUTES=30
elif [ "$RUNNER_KIND" = "self-hosted" ]; then
  BUDGET_MINUTES=50
else
  BUDGET_MINUTES=120
fi
BUDGET_SECONDS="$(( BUDGET_MINUTES * 60 ))"
HEADROOM_SECONDS="$(( BUDGET_SECONDS - TOTAL_DURATION_SECONDS ))"
if [ "$HEADROOM_SECONDS" -ge 0 ]; then
  BUDGET_NOTE="within ${BUDGET_MINUTES}m budget ($(format_mmss "$HEADROOM_SECONDS") remaining)"
else
  BUDGET_NOTE="exceeded ${BUDGET_MINUTES}m budget by $(format_mmss "$(( -HEADROOM_SECONDS ))")"
fi

echo "::notice title=iOS UI Test Duration::plan=${EFFECTIVE_PLAN} runner=${RUNNER_KIND} destinations=${#ALL_UDIDS[@]} workers=${PARALLEL_WORKERS} build=$(format_mmss "$BUILD_DURATION_SECONDS") test=$(format_mmss "$TEST_DURATION_SECONDS") total=$(format_mmss "$TOTAL_DURATION_SECONDS") (${BUDGET_NOTE})"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### iOS UI Test Duration (\`${EFFECTIVE_PLAN}\`)"
    echo ""
    echo "| Metric | Value |"
    echo "|---|---|"
    echo "| Runner | \`${RUNNER_KIND}\` |"
    echo "| Destinations | ${#ALL_UDIDS[@]} (concurrent=${CONCURRENT_DESTINATIONS}, workers=${PARALLEL_WORKERS}) |"
    echo "| Build (\`build-for-testing\`) | $(format_mmss "$BUILD_DURATION_SECONDS") |"
    echo "| Tests (\`test-without-building\`) | $(format_mmss "$TEST_DURATION_SECONDS") |"
    echo "| Total script wall-clock | **$(format_mmss "$TOTAL_DURATION_SECONDS")** |"
    echo "| Job timeout budget | ${BUDGET_MINUTES}m 00s (${BUDGET_NOTE}) |"
    echo ""
  } >> "$GITHUB_STEP_SUMMARY" || true
fi

exit "$FAIL"
