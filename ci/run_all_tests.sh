#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# The local CI record (end of this script) may only certify what was tested: the commit checked
# out at the start, with nothing uncommitted. Read both now, before any test runs.
START_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
START_CLEAN=false
if [ -n "$START_HEAD" ] && [ -z "$(git status --porcelain --untracked-files=normal 2>/dev/null)" ]; then
  START_CLEAN=true
fi

INCLUDE_KEYCHAIN_SELFTEST=false
if [ "${CI:-false}" = "true" ] || [ "${1:-}" = "--include-keychain-selftest" ]; then
  INCLUDE_KEYCHAIN_SELFTEST=true
fi

# The SwiftPM suites build and test in 5 lanes that start now, alongside the script checks below:
# HappyClawFeatures and HappyClawChatUI each get a lane of their own, and the remaining eight
# packages share three. Each lane runs its packages one after another at low priority (nice) so
# the machine stays responsive; HC_TEST_LANES=1 runs every package in one lane.
# Each package's output is printed in full, in the usual order, once all lanes are done.
SWIFT_LANES=(
  "Packages/HappyClawFeatures"
  "Packages/HappyClawChatUI"
  "Packages/HappyClawSession Packages/HappyClawVoice"
  "Packages/HappyClawKit Packages/HappyClawDiagnostics Packages/HappyClawDemo"
  "Packages/HappyClawCore Packages/HappyClawDesignSystem Packages/HappyClawFeatureSupport"
)
SWIFT_PACKAGES=(
  Packages/HappyClawKit
  Packages/HappyClawDiagnostics
  Packages/HappyClawCore
  Packages/HappyClawDemo
  Packages/HappyClawSession
  Packages/HappyClawVoice
  Packages/HappyClawDesignSystem
  Packages/HappyClawFeatureSupport
  Packages/HappyClawChatUI
  Packages/HappyClawFeatures
)
# Every package is tested, in exactly one lane.
expected_pkgs="$(for f in Packages/*/Package.swift; do dirname "$f"; done | LC_ALL=C sort)"
if [ "$(printf '%s\n' "${SWIFT_PACKAGES[@]}" | LC_ALL=C sort)" != "$expected_pkgs" ] \
  || [ "$(printf '%s\n' ${SWIFT_LANES[*]} | LC_ALL=C sort)" != "$expected_pkgs" ]; then
  echo "ci/run_all_tests.sh: SWIFT_PACKAGES and SWIFT_LANES must each list every Packages/*/Package.swift exactly once" >&2
  exit 1
fi
effective_lanes="${HC_TEST_LANES:-}"
if [ -z "$effective_lanes" ] && [ "${DEV_TURN:-}" = "1" ]; then
  # Under `dev check` (shared multi-agent host), default to 1 serial lane so a single
  # heavy check respects the host concurrency budget instead of fanning out 5 parallel builds.
  effective_lanes=1
fi
case "$effective_lanes" in
  "") ;;
  1) SWIFT_LANES=("${SWIFT_PACKAGES[*]}") ;;
  *) echo "ci/run_all_tests.sh: HC_TEST_LANES may only be 1 (one serial lane); got '${effective_lanes}'" >&2; exit 2 ;;
esac
SWIFT_LOGS="$(mktemp -d)"
LANE_PIDS=()

# Stops the lanes and everything under them (swift-build, swift-frontend, test runners).
# The parent goes first so a lane cannot start its next package meanwhile.
kill_tree() {
  local children child
  children="$(pgrep -P "$1" 2>/dev/null || true)"
  kill "$1" 2>/dev/null || true
  for child in $children; do kill_tree "$child"; done
}
stop_lanes() {
  local pid
  for pid in ${LANE_PIDS[@]+"${LANE_PIDS[@]}"}; do kill_tree "$pid"; done
  # Let the lanes exit before the logs go (SwiftPM stops its compilers on SIGTERM).
  wait 2>/dev/null || true
  rm -rf "$SWIFT_LOGS"
}
trap stop_lanes EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

log_name() { basename "$1"; }
for lane in "${SWIFT_LANES[@]}"; do
  (
    for pkg in $lane; do
      log="$SWIFT_LOGS/$(log_name "$pkg")"
      start=$(date +%s)
      if nice -n 10 swift test ${DEV_JOBS:+--jobs "$DEV_JOBS"} --package-path "$pkg" > "$log.out" 2>&1; then
        echo "passed in $(( $(date +%s) - start ))s" > "$log.status"
      else
        echo "FAILED after $(( $(date +%s) - start ))s" > "$log.status"
        exit 1
      fi
    done
  ) &
  LANE_PIDS+=($!)
done

echo "=== 1. Engineering & crash-safety guards ==="
bash ci/check_engineering_guards.sh

echo ""
echo "=== 2. CI script syntax, YAML, and self-tests ==="
bash -n ci/check_engineering_guards.sh
bash -n ci/check_binary_symbols.sh
bash ci/check_binary_symbols.sh --self-test
bash -n ci/check_architecture_guards.sh
bash ci/check_architecture_guards.sh --self-test
bash ci/check_architecture_guards.sh
bash -n ci/run_all_tests.sh
bash -n ci/clean_test_defaults.sh
bash -n ci/import_signing_cert.sh
bash ci/actionlint.sh
bash ci/sim_slim.sh --self-test
bash ci/self-hosted/spm-budget.sh --self-test
bash ci/self-hosted/ui-test-lock.sh --self-test
bash ci/self-hosted/ci-sims.sh --self-test
python3 -I ci/ui_test_shards.py --self-test
python3 -I ci/affected_packages.py --self-test
python3 -I ci/stable_mtimes.py --self-test
ruby -c ci/asc_jwt.rb
ruby -c ci/select_testflight_build_number.rb
ruby -c ci/attach_testflight_groups.rb
ruby -c ci/cleanup_ephemeral_dev_certs.rb
ruby -c ci/provision_reusable_dev_cert.rb
ruby -c ci/ensure_apple_capabilities.rb
ruby -c ci/generate_project.rb
ruby -c ci/test_project_capabilities.rb
ruby -c ci/audit_regression_test.rb
ruby -c ci/generate_release_notes.rb
ruby -c ci/sync_testflight_localizations.rb
ruby ci/asc_jwt.rb --self-test
ruby ci/generate_release_notes.rb --self-test
ruby ci/cleanup_ephemeral_dev_certs.rb --self-test
ruby ci/provision_reusable_dev_cert.rb --self-test
ruby ci/ensure_apple_capabilities.rb --self-test
ruby ci/audit_regression_test.rb
if [ "$INCLUDE_KEYCHAIN_SELFTEST" = "true" ]; then
  bash ci/import_signing_cert.sh --self-test
else
  echo "Skipping ci/import_signing_cert.sh --self-test on local dev machine (pass --include-keychain-selftest or set CI=true to run keychain round-trip)."
fi
python3 -I ci/opus_review_gate.py --self-test
python3 -I -B ci/local_ci_gate.py --self-test
ruby -ryaml -e 'Dir[".github/workflows/*.yml"].each { |f| YAML.load_file(f) }'
echo "All CI scripts & workflow YAML checks passed."

echo ""
echo "=== 3. SwiftPM tests (${#SWIFT_LANES[@]} lanes, started with the checks above) ==="
swift_failed=0
for pid in "${LANE_PIDS[@]}"; do
  wait "$pid" || swift_failed=1
done
LANE_PIDS=()
for pkg in "${SWIFT_PACKAGES[@]}"; do
  log="$SWIFT_LOGS/$(log_name "$pkg")"
  echo ""
  if [ -f "$log.status" ]; then
    echo "=== swift test in ${pkg}: $(cat "$log.status") ==="
    cat "$log.out"
  else
    echo "=== swift test in ${pkg}: not run (its lane stopped early: an earlier package failed or the lane was killed) ==="
  fi
done
if [ "$swift_failed" -ne 0 ]; then
  echo ""
  echo "SwiftPM tests failed:" >&2
  for pkg in "${SWIFT_PACKAGES[@]}"; do
    log="$SWIFT_LOGS/$(log_name "$pkg")"
    if grep -q FAILED "$log.status" 2>/dev/null; then echo "  ${pkg} ($(cat "$log.status"))" >&2; fi
  done
  exit 1
fi

echo ""
echo "=== 3b. Binary symbol compatibility guard (SwiftPM xctest bundles) ==="
for pkg in "${SWIFT_PACKAGES[@]}"; do
  bin_dir="$(swift build --package-path "$pkg" --show-bin-path)"
  bash ci/check_binary_symbols.sh --xctest-dir "$bin_dir"
done

# SwiftPM on macOS skips every `#if canImport(UIKit)` / `#if os(iOS)` test, so HappyClawFeatureSupport,
# HappyClawChatUI, and HappyClawFeatures also run on an iOS simulator: UIKit-only tests and iOS-only
# crash paths (e.g. UNUserNotificationCenter in a hostless runner) are otherwise never compiled or run
# before release. HC_SKIP_IOS_TESTS=1 skips it.
echo ""
echo "=== 4. HappyClawFeatureSupport, HappyClawChatUI & HappyClawFeatures on iOS Simulator ==="
IOS_SKIPPED=1
if [ "${HC_SKIP_IOS_TESTS:-0}" = "1" ]; then
  echo "Skipped (HC_SKIP_IOS_TESTS=1)."
elif ! command -v xcodebuild >/dev/null 2>&1; then
  echo "Skipped: xcodebuild not found."
else
  # Reuse a booted iPhone simulator, else the first available one; never creates devices.
  IOS_SIM=$(xcrun simctl list devices available -j 2>/dev/null | python3 -I -c '
import json, sys
devs = [d for rt, ds in json.load(sys.stdin).get("devices", {}).items() if "iOS" in rt for d in ds if d.get("name", "").startswith("iPhone")]
devs.sort(key=lambda d: d.get("state") != "Booted")
print(devs[0]["udid"] if devs else "")
' || true)
  if [ -z "$IOS_SIM" ]; then
    echo "Skipped: no available iPhone simulator."
  else
    IOS_PKGS=(HappyClawFeatureSupport HappyClawChatUI HappyClawFeatures)
    for ios_pkg in "${IOS_PKGS[@]}"; do
      IOS_LOG=$(mktemp)
      # Per-run build directory, deleted afterwards (test DerivedData must not pile up on the Mac).
      IOS_DD=$(mktemp -d)
      if (cd "Packages/${ios_pkg}" && nice -n 10 xcodebuild test ${DEV_JOBS:+-jobs "$DEV_JOBS"} -scheme "${ios_pkg}" \
            -destination "platform=iOS Simulator,id=$IOS_SIM" -derivedDataPath "$IOS_DD") > "$IOS_LOG" 2>&1; then
        # Summary only; under pipefail a grep with no match must not end the script.
        printf '[%s] %s\n' "$ios_pkg" "$({ grep -E "Test run with" "$IOS_LOG" || echo "iOS tests passed."; } | tail -1)"
        rm -rf "$IOS_LOG" "$IOS_DD"
      else
        { grep -E "error:|✘|Terminating app|Test run with|TEST FAILED" "$IOS_LOG" || tail -40 "$IOS_LOG"; } | sort -u | head -40 >&2
        rm -rf "$IOS_DD"
        echo "iOS ${ios_pkg} tests failed (full log kept for inspection: $IOS_LOG)." >&2
        exit 1
      fi
    done
    IOS_SKIPPED=0
  fi
fi

echo ""
if [ "$IOS_SKIPPED" = 1 ]; then
  echo "All guards, CI self-tests, and SwiftPM test suites passed; iOS tests were SKIPPED."
  echo "No local CI record: the iOS lane did not run (it must pass before the remote job can be skipped)."
  exit 0
fi
echo "All guards, CI self-tests, SwiftPM and iOS test suites passed."

# Evidence for the PR (CONTRIBUTING.md): paste this into the PR description and the remote
# "SwiftPM Unit Tests" job is skipped for this exact diff instead of running the same suites again.
if [ "$START_CLEAN" != true ]; then
  echo ""
  echo "No local CI record: the tree had uncommitted changes when the tests started (commit, then re-run)."
elif [ "$(git rev-parse HEAD)" != "$START_HEAD" ]; then
  echo ""
  echo "No local CI record: HEAD moved while the tests ran (re-run on the commit you want to certify)."
else
  # Fingerprint against main as GitHub sees it (a stale origin/main can change the merge base).
  git fetch -q origin main 2>/dev/null || echo "(could not fetch origin/main; using the local copy)"
  if git rev-parse --verify -q origin/main >/dev/null 2>&1; then
    echo ""
    echo "Local CI record for the PR description:"
    python3 -I -B ci/local_ci_gate.py stamp --head "$START_HEAD" || echo "(no record: see the message above)"
  fi
fi
