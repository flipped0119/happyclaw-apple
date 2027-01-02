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

# The SwiftPM suites build and test across up to 5 logical lanes that start alongside the script
# checks below: HappyClawFeatures and HappyClawChatUI lead the heaviest lanes, and the remaining
# eight packages share three. Effective concurrent lanes auto-scale from available CPUs and current
# load average so high-load or low-core hosts never oversubscribe cores under nice; HC_TEST_LANES
# accepts 1..5 to override (1 = single serial lane).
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

resolve_ncpu() {
  local ncpu="${HC_TEST_NCPU_OVERRIDE:-}"
  if [ -z "$ncpu" ]; then
    ncpu="$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8)"
  fi
  case "$ncpu" in ''|*[!0-9]*|0) ncpu=8 ;; esac
  echo "$ncpu"
}

resolve_load_int() {
  if [ -n "${HC_TEST_LOAD1_OVERRIDE:-}" ]; then
    case "$HC_TEST_LOAD1_OVERRIDE" in ''|*[!0-9]*) echo 0 ;; *) echo "$HC_TEST_LOAD1_OVERRIDE" ;; esac
    return 0
  fi
  local raw=""
  if raw="$(sysctl -n vm.loadavg 2>/dev/null)"; then
    raw="$(printf '%s\n' "$raw" | awk '{ gsub(/[{}]/, ""); print int($1 + 0) }')"
  elif [ -r /proc/loadavg ]; then
    raw="$(awk '{ print int($1 + 0) }' /proc/loadavg)"
  fi
  case "$raw" in ''|*[!0-9]*) raw=0 ;; esac
  echo "$raw"
}

resolve_lane_limit() {
  local max_defined="$1"
  local requested="${HC_TEST_LANES:-}"
  if [ -n "$requested" ]; then
    case "$requested" in
      ''|*[!0-9]*|0)
        echo "ci/run_all_tests.sh: HC_TEST_LANES must be an integer between 1 and ${max_defined}; got '${requested}'" >&2
        return 2
        ;;
    esac
    if [ "$requested" -gt "$max_defined" ]; then
      echo "ci/run_all_tests.sh: HC_TEST_LANES must be between 1 and ${max_defined}; got '${requested}'" >&2
      return 2
    fi
    echo "$requested"
    return 0
  fi
  if [ "${DEV_TURN:-}" = "1" ]; then
    # Under `dev check` (shared multi-agent host), default to 1 serial lane so a single
    # heavy check respects the host concurrency budget instead of fanning out parallel builds.
    echo 1
    return 0
  fi
  local ncpu load1 cap
  ncpu="$(resolve_ncpu)"
  load1="$(resolve_load_int)"
  if [ "$ncpu" -le 8 ]; then
    cap=2
  elif [ "$ncpu" -le 12 ]; then
    cap=3
  elif [ "$ncpu" -le 16 ]; then
    cap=4
  else
    cap="$max_defined"
  fi
  [ "$cap" -gt "$max_defined" ] && cap="$max_defined"
  if [ "$load1" -ge $(( ncpu * 2 )) ]; then
    cap=1
  elif [ "$load1" -ge "$ncpu" ]; then
    cap=$(( cap / 2 ))
    [ "$cap" -lt 1 ] && cap=1
  fi
  echo "$cap"
}

pack_swift_lanes() {
  local target="$1"
  if [ "$target" -le 1 ]; then
    SWIFT_LANES=("${SWIFT_PACKAGES[*]}")
    return 0
  fi
  if [ "$target" -ge "${#SWIFT_LANES[@]}" ]; then
    return 0
  fi
  local packed=() i bucket
  for ((i = 0; i < target; i++)); do
    packed+=("${SWIFT_LANES[$i]}")
  done
  # Keep lane 0 (HappyClawFeatures) solo whenever target >= 2; pack remaining lanes into 1..(target-1).
  local span=$(( target - 1 ))
  for ((i = target; i < ${#SWIFT_LANES[@]}; i++)); do
    bucket=$(( 1 + ((i - target) % span) ))
    packed[$bucket]="${packed[$bucket]} ${SWIFT_LANES[$i]}"
  done
  SWIFT_LANES=("${packed[@]}")
}

# Derive compile parallelism dynamically from DEV_JOBS or hw.ncpu so concurrent lanes never
# oversubscribe all cores (lanes x jobs <= ncpu) and single-lane runs scale cleanly per host.
resolve_jobs() {
  local lane_count="$1"
  if [ -n "${DEV_JOBS:-}" ]; then
    case "$DEV_JOBS" in ''|*[!0-9]*|0) ;; *) echo "$DEV_JOBS"; return 0 ;; esac
  fi
  local ncpu jobs
  ncpu="$(resolve_ncpu)"
  if [ "$lane_count" -le 1 ]; then
    jobs=$(( ncpu / 2 ))
    [ "$jobs" -lt 2 ] && jobs=2
  else
    jobs=$(( ncpu / lane_count ))
    [ "$jobs" -lt 1 ] && jobs=1
  fi
  [ "$jobs" -gt 8 ] && jobs=8
  echo "$jobs"
}

if [ "${1:-}" = "--self-test" ]; then
  _expected_pkgs="$(for f in Packages/*/Package.swift; do dirname "$f"; done | LC_ALL=C sort)"
  _orig_lanes=("${SWIFT_LANES[@]}")
  for _k in 1 2 3 4 5; do
    SWIFT_LANES=("${_orig_lanes[@]}")
    pack_swift_lanes "$_k"
    [ "${#SWIFT_LANES[@]}" -eq "$_k" ] || { echo "SELF-TEST FAIL: expected $_k lanes, got ${#SWIFT_LANES[@]}" >&2; exit 1; }
    [ "$(printf '%s\n' ${SWIFT_LANES[*]} | LC_ALL=C sort)" = "$_expected_pkgs" ] || { echo "SELF-TEST FAIL: lane packing for $_k lost or duplicated packages" >&2; exit 1; }
  done
  [ "$(HC_TEST_LANES='' DEV_TURN='' HC_TEST_NCPU_OVERRIDE=4 HC_TEST_LOAD1_OVERRIDE=0 resolve_lane_limit 5)" -eq 2 ] || { echo "SELF-TEST FAIL: 4-core idle should use 2 lanes" >&2; exit 1; }
  [ "$(HC_TEST_LANES='' DEV_TURN='' HC_TEST_NCPU_OVERRIDE=8 HC_TEST_LOAD1_OVERRIDE=8 resolve_lane_limit 5)" -eq 1 ] || { echo "SELF-TEST FAIL: 8-core saturated should throttle to 1 lane" >&2; exit 1; }
  [ "$(HC_TEST_LANES='' DEV_TURN='' HC_TEST_NCPU_OVERRIDE=12 HC_TEST_LOAD1_OVERRIDE=0 resolve_lane_limit 5)" -eq 3 ] || { echo "SELF-TEST FAIL: 12-core idle should use 3 lanes" >&2; exit 1; }
  [ "$(HC_TEST_LANES='' DEV_TURN='' HC_TEST_NCPU_OVERRIDE=20 HC_TEST_LOAD1_OVERRIDE=0 resolve_lane_limit 5)" -eq 5 ] || { echo "SELF-TEST FAIL: 20-core idle should use 5 lanes" >&2; exit 1; }
  [ "$(HC_TEST_LANES=3 DEV_TURN='' resolve_lane_limit 5)" -eq 3 ] || { echo "SELF-TEST FAIL: explicit HC_TEST_LANES=3 must be honored" >&2; exit 1; }
  [ "$(DEV_JOBS='' HC_TEST_NCPU_OVERRIDE=4 resolve_jobs 2)" -eq 2 ] || { echo "SELF-TEST FAIL: 4-core/2-lane jobs should be 2" >&2; exit 1; }
  [ "$(DEV_JOBS='' HC_TEST_NCPU_OVERRIDE=2 resolve_jobs 2)" -eq 1 ] || { echo "SELF-TEST FAIL: 2-core/2-lane jobs should be 1 (no oversubscription)" >&2; exit 1; }
  echo "run_all_tests.sh self-test passed."
  exit 0
fi

# Every package is tested, in exactly one lane.
expected_pkgs="$(for f in Packages/*/Package.swift; do dirname "$f"; done | LC_ALL=C sort)"
if [ "$(printf '%s\n' "${SWIFT_PACKAGES[@]}" | LC_ALL=C sort)" != "$expected_pkgs" ] \
  || [ "$(printf '%s\n' ${SWIFT_LANES[*]} | LC_ALL=C sort)" != "$expected_pkgs" ]; then
  echo "ci/run_all_tests.sh: SWIFT_PACKAGES and SWIFT_LANES must each list every Packages/*/Package.swift exactly once" >&2
  exit 1
fi
effective_lanes="$(resolve_lane_limit "${#SWIFT_LANES[@]}")"
pack_swift_lanes "$effective_lanes"
SWIFT_JOBS="$(resolve_jobs "${#SWIFT_LANES[@]}")"
IOS_JOBS="$(resolve_jobs 1)"

SWIFT_LOGS="$(mktemp -d)"
IOS_RUN_TMP=""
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
  rm -rf "$SWIFT_LOGS" ${IOS_RUN_TMP:+"$IOS_RUN_TMP"}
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
      if nice -n 10 swift test --jobs "$SWIFT_JOBS" --package-path "$pkg" > "$log.out" 2>&1; then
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
python3 -I ci/check_baseline_monotonicity.py --self-test
python3 -I ci/check_perf_guards.py --self-test
python3 -I ci/check_apple_crash_guards.py --self-test
python3 -I ci/test_apple_crash_guards.py
bash -n ci/check_architecture_guards.sh
bash ci/check_architecture_guards.sh --self-test
bash ci/check_architecture_guards.sh
bash -n ci/run_all_tests.sh
bash ci/run_all_tests.sh --self-test
bash -n ci/run_ios_smoke_and_audit.sh
bash ci/run_ios_smoke_and_audit.sh --self-test
bash -n ci/clean_test_defaults.sh
bash -n ci/import_signing_cert.sh
bash -n ci/pick_runner.sh
bash ci/pick_runner.sh --self-test
bash ci/actionlint.sh
bash ci/sim_slim.sh --self-test
bash -n ci/self-hosted/job-started.sh
bash ci/self-hosted/job-started.sh --self-test
bash -n ci/self-hosted/disk-cleanup.sh
bash ci/self-hosted/disk-cleanup.sh --self-test
bash -n ci/self-hosted/spm-cache.sh
bash ci/self-hosted/spm-cache.sh --self-test
bash -n ci/self-hosted/ephemeral-runner.sh
bash ci/self-hosted/ephemeral-runner.sh --self-test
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
  # Reuse a booted iPhone simulator, else the first available one; never creates or shuts down
  # shared developer simulators (another concurrent worktree check may select the same device).
  IOS_SIM=$(xcrun simctl list devices available -j 2>/dev/null | python3 -I -c '
import json, sys
devs = [d for rt, ds in json.load(sys.stdin).get("devices", {}).items() if "iOS" in rt for d in ds if d.get("name", "").startswith("iPhone") and "Duo" not in d.get("name", "")]
devs.sort(key=lambda d: d.get("state") != "Booted")
print(devs[0]["udid"] if devs else "")
' || true)
  if [ -z "$IOS_SIM" ]; then
    echo "Skipped: no available iPhone simulator."
  else
    # Share one per-run temporary DerivedData directory across all three iOS packages so
    # ModuleCache, SDKStatCaches, and compiled Build/Products artifacts are reused across packages
    # while keeping each package's SourcePackages isolated. Claiming a deterministic per-worktree
    # temp path atomically via mkdir (and enabling Xcode 27 relocatable CAS prefix-mapping flags)
    # lets CAS hit across worktrees and temporary DerivedData paths while still deleting all
    # DerivedData on exit (falls back to mktemp -d if busy).
    _wt_hash="$(printf '%s' "$ROOT_DIR" | shasum -a 256 | cut -c1-12)"
    _preferred_tmp="${TMPDIR:-/tmp}/hc-ios-tests-${_wt_hash}"
    if mkdir "$_preferred_tmp" 2>/dev/null; then
      IOS_RUN_TMP="$_preferred_tmp"
    else
      IOS_RUN_TMP="$(mktemp -d)"
    fi
    unset _wt_hash _preferred_tmp
    IOS_DD="$IOS_RUN_TMP/DerivedData"
    mkdir -p "$IOS_DD"
    IOS_CAS_ARGS=()
    if [ "${HC_ENABLE_LOCAL_CAS:-1}" != "0" ]; then
      _cas_path="${HC_COMPILATION_CACHE_CAS_PATH:-$HOME/Library/Caches/hc-apple-ci/CompilationCache.noindex}"
      _cas_limit="${HC_COMPILATION_CACHE_LIMIT_SIZE:-2G}"
      [[ "$_cas_limit" =~ ^[1-9][0-9]*([KMGkmg])?$ ]] || _cas_limit="2G"
      IOS_CAS_ARGS=(
        COMPILATION_CACHE_ENABLE_CACHING=YES
        COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES=YES
        SWIFT_ENABLE_PREFIX_MAPPING=YES
        SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES
        CLANG_ENABLE_PREFIX_MAPPING=YES
        CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES
        COMPILATION_CACHE_CAS_PATH="$_cas_path"
        COMPILATION_CACHE_LIMIT_SIZE="$_cas_limit"
      )
      unset _cas_path _cas_limit
    fi
    IOS_PKGS=(HappyClawFeatureSupport HappyClawChatUI HappyClawFeatures)
    for ios_pkg in "${IOS_PKGS[@]}"; do
      IOS_LOG=$(mktemp)
      ios_start=$(date +%s)
      if (cd "Packages/${ios_pkg}" && nice -n 10 xcodebuild test -jobs "$IOS_JOBS" -scheme "${ios_pkg}" \
            -destination "platform=iOS Simulator,id=$IOS_SIM" \
            -derivedDataPath "$IOS_DD" \
            -clonedSourcePackagesDirPath "$IOS_RUN_TMP/sp-${ios_pkg}" \
            -skipPackagePluginValidation -skipMacroValidation -enableCodeCoverage NO \
            ARCHS=arm64 ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
            ${IOS_CAS_ARGS[@]+"${IOS_CAS_ARGS[@]}"}) > "$IOS_LOG" 2>&1; then
        # Summary only; under pipefail a grep with no match must not end the script.
        printf '[%s] %s (%ds)\n' "$ios_pkg" "$({ grep -E "Test run with" "$IOS_LOG" || echo "iOS tests passed."; } | tail -1)" "$(( $(date +%s) - ios_start ))"
        rm -f "$IOS_LOG"
      else
        { grep -E "error:|✘|Terminating app|Test run with|TEST FAILED" "$IOS_LOG" || tail -40 "$IOS_LOG"; } | sort -u | head -40 >&2
        echo "iOS ${ios_pkg} tests failed (full log kept for inspection: $IOS_LOG)." >&2
        exit 1
      fi
    done
    rm -rf "$IOS_RUN_TMP"
    IOS_RUN_TMP=""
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
