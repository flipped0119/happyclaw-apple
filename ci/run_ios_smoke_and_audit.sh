#!/usr/bin/env bash
# Runs real iOS Simulator Unit + UI smoke tests AND audits Simulator logs & crash reports
# (modeled after Persona's apple.sh diagnostic gate + SimSlim daemon trimming).
#
# Resource optimizations:
#   - Boots native arm64 simulator when on Apple Silicon
#   - TRIM_SIM_DAEMONS=1: ci/sim_slim.sh disables ~175 background daemons (Siri, Spotlight, iCloud,
#     widgets, photo analysis, ...) before a simulator boots, so it comes up slim: ~80 instead of
#     ~250 processes, about a quarter of the memory, and no first-boot CPU storm
#   - Reuses CLONED_SOURCE_PACKAGES_DIR when set (avoids re-resolving SwiftPM packages)
#   - Builds once (build-for-testing) and runs test-without-building on every destination from the
#     same products in bounded waves (MAX_CONCURRENT_SIMS, default 2 on self-hosted, 1 on hosted):
#     each wave boots, tests, audits, and shuts down before the next wave boots, capping peak
#     booted simulators at <=2 so 4-sim swap thrashing never occurs
#   - Optional Xcode 27.2 native compilation cache (HC_COMPILATION_CACHE_CAS_PATH +
#     HC_COMPILATION_CACHE_LIMIT_SIZE) with path-independent prefix mapping & detached key queries
#   - A destination with several simulators (SIM_GROUPS) splits its plan across them
#     (ci/ui_test_shards.py) instead of Xcode's parallel-testing clones, which boot stock under new
#     UDIDs at test time and escape the log and crash audits
#   - Boots first-wave simulators while building; deferred-wave simulators stay Shutdown until prior
#     wave completes. CI creates fresh simulators per job and deletes them at the end
#     (.github/actions/ci-simulator); persistent simulators (SIM_PERSISTENT=1, local use) are never
#     erased or deleted, only the app is uninstalled before testing
#   - Optionally shuts the simulators down on exit (SHUTDOWN_AFTER_TEST=1), persistent ones too:
#     a warm boot of an existing device takes seconds, while idle booted simulators hold memory
#     that a shared Mac pays for in swap on the data volume
#
# Fails CI immediately if ANY of the following occur during UI navigation:
#   1. Any XCTest / XCUITest failure (including tapping into a chat session)
#   2. Any `UIObservationTrackingFeedbackLoopDetected` layout infinite loop assertion
#   3. Any `BUG IN CLIENT OF KVS` iCloud entitlement fault
#   4. Any `AttributeGraph: cycle` feedback warning
#   5. Any new `HappyClaw*.ips` crash report generated during the test run

set -euo pipefail

resolve_wave_size() {
  local concurrent="${1:-0}" max_sims="${2:-}"
  if [ "$concurrent" != "1" ]; then
    echo 1
    return 0
  fi
  if [ -z "$max_sims" ]; then
    max_sims=2
  fi
  case "$max_sims" in
    [1-9]) echo "$max_sims" ;;
    *) echo "::error::MAX_CONCURRENT_SIMS must be 1-9, got '$max_sims'" >&2; return 2 ;;
  esac
}

resolve_xcodebuild_jobs() {
  local runner_env="${1:-}" explicit="${2:-}" ncpu_override="${3:-}"
  if [ -n "$explicit" ]; then
    case "$explicit" in
      ''|*[!0-9]*|0) echo "::error::HC_XCODEBUILD_JOBS must be a positive integer, got '$explicit'" >&2; return 2 ;;
      *) echo "$explicit"; return 0 ;;
    esac
  fi
  if [ "$runner_env" != "self-hosted" ]; then
    echo ""
    return 0
  fi
  local ncpu="${ncpu_override:-$(sysctl -n hw.ncpu 2>/dev/null || echo 8)}"
  case "$ncpu" in ''|*[!0-9]*|0) ncpu=8 ;; esac
  local jobs=$(( ncpu / 3 ))
  [ "$jobs" -lt 2 ] && jobs=2
  [ "$jobs" -gt 8 ] && jobs=8
  echo "$jobs"
}

resolve_cas_args() {
  local cas_path="${1:-}" cas_limit="${2:-2G}" enabled="${3:-auto}"
  if [ "$enabled" = "0" ] || [ -z "$cas_path" ]; then
    return 0
  fi
  if [[ ! "$cas_limit" =~ ^[1-9][0-9]*([KMGkmg])?$ ]]; then
    cas_limit="2G"
  fi
  printf '%s\n' \
    "COMPILATION_CACHE_ENABLE_CACHING=YES" \
    "COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES=YES" \
    "SWIFT_ENABLE_PREFIX_MAPPING=YES" \
    "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES" \
    "CLANG_ENABLE_PREFIX_MAPPING=YES" \
    "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES" \
    "COMPILATION_CACHE_CAS_PATH=${cas_path}" \
    "COMPILATION_CACHE_LIMIT_SIZE=${cas_limit}"
}

# run_waves <total_shards> <wave_size> <shutdown_after_test> <boot_fn> <prepare_fn> <exec_fn> <audit_fn> <shutdown_fn>
# Executes shards in waves of at most <wave_size>. Between waves, every simulator in the finished
# wave must shut down cleanly before the next wave boots; if shutdown fails while more waves remain,
# aborts remaining waves with FAIL=1 (and returns 0 so callers do not need `|| true`, which would
# disable errexit inside callbacks). Unexpected boot/prepare/exec/audit callback failures propagate
# their non-zero exit code immediately.
run_waves() {
  local total="$1" wave_size="$2" shutdown_after="$3"
  local boot_fn="$4" prepare_fn="$5" exec_fn="$6" audit_fn="$7" shutdown_fn="$8"
  local wave_start=0 wave_end wave_count idx shutdown_ok
  TOTAL_WAVES=0
  PEAK_CONCURRENT_SIMS=0
  WAVE_ABORTED_ON_SHUTDOWN=0
  while [ "$wave_start" -lt "$total" ]; do
    wave_end=$(( wave_start + wave_size ))
    [ "$wave_end" -gt "$total" ] && wave_end="$total"
    wave_count=$(( wave_end - wave_start ))
    TOTAL_WAVES=$(( TOTAL_WAVES + 1 ))
    [ "$wave_count" -gt "$PEAK_CONCURRENT_SIMS" ] && PEAK_CONCURRENT_SIMS="$wave_count"

    echo "=== Wave ${TOTAL_WAVES}: shards $((wave_start + 1))..${wave_end}/${total} (concurrent=${wave_count}, cap=${wave_size}) ==="
    for (( idx = wave_start; idx < wave_end; idx++ )); do
      "$boot_fn" "$idx" || return $?
    done
    for (( idx = wave_start; idx < wave_end; idx++ )); do
      "$prepare_fn" "$idx" || return $?
    done

    "$exec_fn" "$wave_start" "$wave_end" || return $?

    for (( idx = wave_start; idx < wave_end; idx++ )); do
      "$audit_fn" "$idx" || return $?
    done

    if [ "$wave_end" -lt "$total" ] || [ "$shutdown_after" = "1" ]; then
      shutdown_ok=1
      for (( idx = wave_start; idx < wave_end; idx++ )); do
        if ! "$shutdown_fn" "$idx"; then
          shutdown_ok=0
        fi
      done
      if [ "$shutdown_ok" -ne 1 ]; then
        FAIL=1
        if [ "$wave_end" -lt "$total" ]; then
          WAVE_ABORTED_ON_SHUTDOWN=1
          echo "::error::Aborting remaining waves: Wave ${TOTAL_WAVES} simulator(s) did not shut down cleanly; refusing to exceed cap ${wave_size}." >&2
          return 0
        fi
      fi
    fi
    wave_start="$wave_end"
  done
  return 0
}

self_test() {
  local failures=0 got
  check() {
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$3], got [$2]" >&2; failures=$((failures + 1)); fi
  }
  got="$(resolve_wave_size 1 "")"; check "concurrent default caps wave size at 2" "$got" "2"
  got="$(resolve_wave_size 1 2)"; check "explicit cap 2 yields wave size 2" "$got" "2"
  got="$(resolve_wave_size 1 3)"; check "explicit cap 3 yields wave size 3" "$got" "3"
  got="$(resolve_wave_size 0 4)"; check "non-concurrent always yields wave size 1" "$got" "1"
  if resolve_wave_size 1 0 >/dev/null 2>&1; then check "rejects wave size 0" "0" "2"; else echo "ok   rejects wave size 0"; fi
  if resolve_wave_size 1 12 >/dev/null 2>&1; then check "rejects wave size >9" "0" "2"; else echo "ok   rejects wave size >9"; fi

  got="$(resolve_xcodebuild_jobs self-hosted "" 12)"; check "12-core self-hosted defaults to 4 jobs" "$got" "4"
  got="$(resolve_xcodebuild_jobs self-hosted "" 6)"; check "6-core self-hosted defaults to 2 jobs" "$got" "2"
  got="$(resolve_xcodebuild_jobs self-hosted "" 4)"; check "4-core self-hosted floors at 2 jobs" "$got" "2"
  got="$(resolve_xcodebuild_jobs self-hosted "" 32)"; check "32-core self-hosted caps at 8 jobs" "$got" "8"
  got="$(resolve_xcodebuild_jobs self-hosted 5 12)"; check "explicit jobs overrides ncpu derivation" "$got" "5"
  got="$(resolve_xcodebuild_jobs github-hosted "" 3)"; check "github-hosted leaves xcodebuild jobs unset" "$got" ""

  got="$(resolve_cas_args "" "2G" auto)"; check "empty CAS path emits no CAS args" "$got" ""
  got="$(resolve_cas_args "/tmp/cas" "2G" 0)"; check "disabled CAS emits no CAS args" "$got" ""
  got="$(resolve_cas_args "/tmp/cas" "2G" auto | tr '\n' ' ')"
  check "valid CAS path emits expected relocatable build settings" "$got" \
    "COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES=YES SWIFT_ENABLE_PREFIX_MAPPING=YES SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES CLANG_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES COMPILATION_CACHE_CAS_PATH=/tmp/cas COMPILATION_CACHE_LIMIT_SIZE=2G "
  got="$(resolve_cas_args "/tmp/cas" "2048M" auto | tail -n 1)"
  check "valid MB CAS limit is preserved" "$got" "COMPILATION_CACHE_LIMIT_SIZE=2048M"
  got="$(resolve_cas_args "/tmp/cas" "5" auto | tail -n 1)"
  check "single-digit numeric CAS limit is accepted" "$got" "COMPILATION_CACHE_LIMIT_SIZE=5"
  got="$(resolve_cas_args "/tmp/cas" "bad" auto | tail -n 1)"
  check "non-numeric CAS limit falls back to 2G" "$got" "COMPILATION_CACHE_LIMIT_SIZE=2G"
  got="$(resolve_cas_args "/tmp/cas" "2invalidG" auto | tail -n 1)"
  check "malformed CAS limit with valid endpoints falls back to 2G" "$got" "COMPILATION_CACHE_LIMIT_SIZE=2G"
  got="$(resolve_cas_args "/tmp/cas" "1x2" auto | tail -n 1)"
  check "malformed CAS limit 1x2 falls back to 2G" "$got" "COMPILATION_CACHE_LIMIT_SIZE=2G"

  # Exercise the production run_waves scheduler with stub callbacks.
  local trace="" fail_shut_idx="" fail_prep_idx="" FAIL=0 TOTAL_WAVES=0 PEAK_CONCURRENT_SIMS=0 WAVE_ABORTED_ON_SHUTDOWN=0 rc=0
  _st_boot() { trace="${trace}B$1 "; }
  _st_prep() {
    trace="${trace}P$1 "
    if [ "$fail_prep_idx" = "$1" ]; then return 42; fi
    return 0
  }
  _st_exec() { trace="${trace}E$1..$2 "; }
  _st_audit() { trace="${trace}A$1 "; }
  _st_shut() {
    trace="${trace}S$1 "
    if [ "$fail_shut_idx" = "$1" ]; then return 1; fi
    return 0
  }

  trace=""; fail_shut_idx=""; fail_prep_idx=""; FAIL=0
  run_waves 4 2 1 _st_boot _st_prep _st_exec _st_audit _st_shut >/dev/null
  check "production run_waves: 4 shards cap 2 runs 2 waves with inter-wave shutdown" "$trace" \
    "B0 B1 P0 P1 E0..2 A0 A1 S0 S1 B2 B3 P2 P3 E2..4 A2 A3 S2 S3 "
  check "production run_waves: 4 shards cap 2 reports waves=2 peak=2" "${TOTAL_WAVES}:${PEAK_CONCURRENT_SIMS}:${FAIL}" "2:2:0"

  trace=""; fail_shut_idx=""; fail_prep_idx=""; FAIL=0
  run_waves 3 2 0 _st_boot _st_prep _st_exec _st_audit _st_shut >/dev/null
  check "production run_waves: 3 shards cap 2 shuts down wave 1 and keeps final wave when shutdown_after=0" "$trace" \
    "B0 B1 P0 P1 E0..2 A0 A1 S0 S1 B2 P2 E2..3 A2 "
  check "production run_waves: 3 shards cap 2 reports waves=2 peak=2" "${TOTAL_WAVES}:${PEAK_CONCURRENT_SIMS}:${FAIL}" "2:2:0"

  trace=""; fail_shut_idx="1"; fail_prep_idx=""; FAIL=0; rc=0
  run_waves 4 2 1 _st_boot _st_prep _st_exec _st_audit _st_shut >/dev/null 2>&1 || rc=$?
  check "production run_waves: failed shutdown aborts wave 2 so cap is never exceeded" "$trace" \
    "B0 B1 P0 P1 E0..2 A0 A1 S0 S1 "
  check "production run_waves: failed shutdown sets FAIL=1 and aborted flag" "${rc}:${FAIL}:${WAVE_ABORTED_ON_SHUTDOWN}" "0:1:1"

  trace=""; fail_shut_idx=""; fail_prep_idx="1"; FAIL=0; rc=0
  run_waves 4 2 1 _st_boot _st_prep _st_exec _st_audit _st_shut >/dev/null 2>&1 || rc=$?
  check "production run_waves: prepare failure propagates exit code and stops before exec" "${rc}:${trace}" "42:B0 B1 P0 P1 "

  if [ "$failures" -ne 0 ]; then
    echo "run_ios_smoke_and_audit.sh self-test failed ($failures failure(s))" >&2
    return 1
  fi
  echo "run_ios_smoke_and_audit.sh self-test passed"
}

if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit $?
fi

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
# Destinations and their simulators, overriding SIM_UDID/EXTRA_SIM_UDIDS: ';' separates
# destinations, spaces separate simulators of one destination (same device type), e.g.
# "<iphone-1> <iphone-2>;<ipad-1> <ipad-2>". A destination's tests are split across its simulators.
SIM_GROUPS="${SIM_GROUPS:-}"
# Runs per failing test (-retry-tests-on-failure -test-iterations): CI retries a failed test up to
# twice; one that passes on a retry passes the run but is reported as flaky. 1 = no retry (local).
if [ -z "${TEST_ITERATIONS+x}" ]; then
  if [ -n "${RUNNER_ENVIRONMENT:-}" ]; then TEST_ITERATIONS=3; else TEST_ITERATIONS=1; fi
fi
case "$TEST_ITERATIONS" in [1-9]) ;; *) echo "::error::TEST_ITERATIONS must be 1-9" >&2; exit 2 ;; esac
# CPU priority (nice) for everything inside the simulators: CoreSimulator starts them, so the job's
# own nice never reaches them, but processes launchd_sim starts later (the app under test, the
# XCUITest runner) inherit its value. Default 10 on self-hosted runners (a Mac also used by hand),
# 0 (unchanged) elsewhere.
if [ -z "${SIM_NICE+x}" ]; then
  if [ "${RUNNER_ENVIRONMENT:-}" = "self-hosted" ]; then SIM_NICE=10; else SIM_NICE=0; fi
fi
case "$SIM_NICE" in ''|*[!0-9]*) echo "::error::SIM_NICE must be 0-20" >&2; exit 2 ;; esac
# Per-test durations measured on this machine, used to balance shards (ci/ui_test_shards.py).
# Default: a cache outside the checkout on self-hosted runners, none elsewhere.
if [ -z "${UI_TEST_DURATIONS+x}" ] && [ "${RUNNER_ENVIRONMENT:-}" = "self-hosted" ]; then
  UI_TEST_DURATIONS="$HOME/Library/Caches/hc-apple-ci/ui-test-durations.json"
fi
UI_TEST_DURATIONS="${UI_TEST_DURATIONS:-}"
# A hung test fails by name after this many seconds instead of holding the job until its timeout.
TEST_ALLOWANCE_SECONDS="${TEST_ALLOWANCE_SECONDS:-300}"
# 1 = the simulators are long-lived CI devices: never erased; uninstall the app before testing.
SIM_PERSISTENT="${SIM_PERSISTENT:-0}"
# 1 = reuse an existing build-for-testing product in DERIVED_DATA.
SKIP_BUILD="${SKIP_BUILD:-0}"
# 1 = run shards in concurrent waves (bounded by MAX_CONCURRENT_SIMS, default 2 on self-hosted);
# 0 = boot, test, audit and shut down one simulator at a time. On the 3-core GitHub-hosted VMs
# concurrent testing made UI test timeouts fail, so it defaults to SIM_PERSISTENT.
CONCURRENT_DESTINATIONS="${CONCURRENT_DESTINATIONS:-$SIM_PERSISTENT}"
MAX_CONCURRENT_SIMS="${MAX_CONCURRENT_SIMS:-}"
WAVE_SIZE="$(resolve_wave_size "$CONCURRENT_DESTINATIONS" "$MAX_CONCURRENT_SIMS")"
XCODEBUILD_JOBS="$(resolve_xcodebuild_jobs "${RUNNER_ENVIRONMENT:-}" "${HC_XCODEBUILD_JOBS:-${DEV_JOBS:-}}")"
ENABLE_COMPILATION_CACHE="${ENABLE_COMPILATION_CACHE:-auto}"
CAS_BUILD_ARGS=()
while IFS= read -r _cas_line; do
  [ -n "$_cas_line" ] && CAS_BUILD_ARGS+=("$_cas_line")
done < <(resolve_cas_args "${HC_COMPILATION_CACHE_CAS_PATH:-}" "${HC_COMPILATION_CACHE_LIMIT_SIZE:-2G}" "$ENABLE_COMPILATION_CACHE")
unset _cas_line
APP_BUNDLE_ID="${APP_BUNDLE_ID:-io.happyclaw.ios}"
# Optional space-separated `-only-testing:` specifiers (e.g. "HappyClawUITests/HappyClawLoopbackE2EUITests").
ONLY_TESTING="${ONLY_TESTING:-}"
# Optional test plan of the HappyClaw scheme (Smoke or Full; empty = the scheme's default plan, Full).
TEST_PLAN="${TEST_PLAN:-}"
# Xcode parallel-testing clones per single-simulator destination (local use; CI shards across its
# own slim simulators instead); 0 or 1 = serial.
PARALLEL_WORKERS="${PARALLEL_WORKERS:-0}"
case "$TEST_PLAN" in ''|Smoke|Full) ;; *) echo "::error::Unknown TEST_PLAN: $TEST_PLAN" >&2; exit 2 ;; esac
case "$PARALLEL_WORKERS" in ''|*[!0-9]*) echo "::error::PARALLEL_WORKERS must be a number" >&2; exit 2 ;; esac
# Test diagnostics (device logs gathered after a failure): auto = never on self-hosted runners, where
# raw .xcresult bundles are never exported so nobody reads them and collecting them only stalls the
# run, xcodebuild's default elsewhere; or never / on-failure.
COLLECT_TEST_DIAGNOSTICS="${COLLECT_TEST_DIAGNOSTICS:-auto}"
case "$COLLECT_TEST_DIAGNOSTICS" in auto|never|on-failure) ;; *) echo "::error::COLLECT_TEST_DIAGNOSTICS must be auto, never or on-failure" >&2; exit 2 ;; esac
if [ "$COLLECT_TEST_DIAGNOSTICS" = "auto" ]; then
  if [ "${RUNNER_ENVIRONMENT:-}" = "self-hosted" ]; then COLLECT_TEST_DIAGNOSTICS=never; else COLLECT_TEST_DIAGNOSTICS=""; fi
fi
COLLECT_DIAGNOSTICS_ARGS=()
if [ -n "$COLLECT_TEST_DIAGNOSTICS" ]; then COLLECT_DIAGNOSTICS_ARGS=(-collect-test-diagnostics "$COLLECT_TEST_DIAGNOSTICS"); fi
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

if [ -n "$SIM_GROUPS" ]; then
  SIM_UDID="$(printf '%s' "$SIM_GROUPS" | tr ';' ' ' | awk '{print $1}')"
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

SLIM="$(dirname "$0")/sim_slim.sh"
SHARDS_PY="$(dirname "$0")/ui_test_shards.py"

if [ -z "$SIM_GROUPS" ]; then
  SIM_GROUPS="$SIM_UDID"
  for extra in $EXTRA_SIM_UDIDS; do
    SIM_GROUPS="$SIM_GROUPS;$extra"
  done
fi
DEST_GROUPS=()
IFS=';' read -r -a DEST_GROUPS <<< "$SIM_GROUPS"
ALL_UDIDS=()
for _group in "${DEST_GROUPS[@]}"; do
  for _udid in $_group; do
    if [[ ! "$_udid" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
      echo "::error::Invalid simulator UDID in SIM_GROUPS: $_udid" >&2
      exit 2
    fi
    ALL_UDIDS+=("$_udid")
  done
done
unset _group _udid

sim_field() {
  xcrun simctl list devices -j 2>/dev/null | UDID="$1" FIELD="$2" python3 -I -c '
import json, os, sys
for ds in json.load(sys.stdin).get("devices", {}).values():
    for d in ds:
        if d.get("udid") == os.environ["UDID"]:
            print(d.get(os.environ["FIELD"], ""))
'
}

boot_simulator() {
  local udid="$1"
  # Slim before the first boot: launchd_sim reads the overrides when it starts (ci/sim_slim.sh).
  # CI simulators are slimmed and booted by .github/actions/ci-simulator already; an already
  # booted simulator that is not slim yet (local or hosted) is slimmed live, which takes longer.
  if [ "$TRIM_SIM_DAEMONS" = "1" ]; then
    case "$(sim_field "$udid" state)" in
      Shutdown) bash "$SLIM" apply "$udid" || echo "::warning::Could not slim simulator $udid; it boots stock." ;;
      Booted) bash "$SLIM" is-slim "$udid" || bash "$SLIM" apply "$udid" || true ;;
    esac
  fi
  if [ "$(uname -m)" = "arm64" ]; then
    xcrun simctl boot "$udid" --arch=arm64 2>/dev/null || xcrun simctl boot "$udid" 2>/dev/null || true
  else
    xcrun simctl boot "$udid" 2>/dev/null || true
  fi
}

MARKER_FILE="$(mktemp)"
SHARD_PIDS=""
# kill_tree <pid>: TERM a process and all its descendants (xcodebuild is a grandchild of a shard).
kill_tree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
  kill -TERM "$1" 2>/dev/null || true
}
cleanup() {
  local pid
  # Shards still running (cancelled job, early exit): stop them before their simulators go away.
  for pid in $SHARD_PIDS; do
    kill_tree "$pid"
  done
  rm -f "$MARKER_FILE"
  if [ "$SHUTDOWN_AFTER_TEST" = "1" ]; then
    for udid in "${ALL_UDIDS[@]}"; do
      xcrun simctl shutdown "$udid" 2>/dev/null || true
    done
  fi
}
trap cleanup EXIT

# On the self-hosted Mac, which is also used by hand, xcodebuild (compilers, app installs, test
# orchestration) runs at lower CPU priority; the simulators get SIM_NICE (lower_simulator_priority).
HOST_NICE=()
if [ "${RUNNER_ENVIRONMENT:-}" = "self-hosted" ]; then HOST_NICE=(nice -n 10); fi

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
  if [ -n "$XCODEBUILD_JOBS" ]; then
    BUILD_ARGS+=(-jobs "$XCODEBUILD_JOBS")
  fi
  _cas_note=""
  [ "${#CAS_BUILD_ARGS[@]}" -gt 0 ] && _cas_note=", CAS=on"
  echo "=== Building for testing (once for all destinations${XCODEBUILD_JOBS:+, jobs=$XCODEBUILD_JOBS}${_cas_note}) ==="
  unset _cas_note
  _build_start_epoch="$(date +%s)"
  # Ad-hoc signing stays on: the app and UI test runner need their entitlements applied in the simulator.
  ${HOST_NICE[@]+"${HOST_NICE[@]}"} xcodebuild build-for-testing \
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
    DEBUG_INFORMATION_FORMAT=dwarf \
    ${CAS_BUILD_ARGS[@]+"${CAS_BUILD_ARGS[@]}"}
  BUILD_DURATION_SECONDS="$(( $(date +%s) - _build_start_epoch ))"
  unset _build_start_epoch
fi

# lower_simulator_priority <udid>: renice the simulator's launchd_sim and what already runs under it.
lower_simulator_priority() {
  local udid="$1" root pid n=0
  [ "$SIM_NICE" -gt 0 ] || return 0
  root="$(pgrep -f "launchd_sim .*$udid" | head -n 1)" || true
  [ -n "$root" ] || { echo "Note: no launchd_sim found for $udid; priority unchanged."; return 0; }
  renice -n "$SIM_NICE" -p "$root" >/dev/null 2>&1 || true
  for pid in $(pgrep -P "$root"); do
    renice -n "$SIM_NICE" -p "$pid" >/dev/null 2>&1 && n=$((n + 1))
  done
  echo "Simulator $udid runs at nice $SIM_NICE ($n processes now, new ones inherit it)."
}

prepare_simulator() {
  local udid="$1"
  xcrun simctl bootstatus "$udid" -b
  lower_simulator_priority "$udid"
  if [ "$TRIM_SIM_DAEMONS" = "1" ]; then
    bash "$SLIM" verify "$udid" || true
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

# Shards: one xcodebuild run each, on one simulator, with its share of the plan.
SHARD_UDIDS=()
SHARD_ARGS=()
SHARD_FAMILY=()
SHARD_PARALLEL=()

# plan_shards <simulators> <family>: one line of extra xcodebuild arguments per shard.
plan_shards() {
  local count="$1" family="$2" plan="Apps/iOS/TestPlans/${TEST_PLAN:-Full}.xctestplan"
  if [ "$count" -le 1 ] || [ "${#ONLY_TESTING_ARGS[@]}" -gt 0 ] || [ ! -f "$plan" ]; then
    echo ""
    return 0
  fi
  local out
  # A planner failure must never drop tests: fall back to the whole plan on the first simulator.
  if ! out="$(python3 -I "$SHARDS_PY" plan --plan "$plan" --target HappyClawUITests --sources Apps/iOS/UITests \
      --shards "$count" --family "$family" ${UI_TEST_DURATIONS:+--durations "$UI_TEST_DURATIONS"})" || [ -z "$out" ]; then
    echo "::warning::Could not split $plan across $count simulators; running it on one." >&2
    echo ""
    return 0
  fi
  printf '%s\n' "$out"
}

for _group in "${DEST_GROUPS[@]}"; do
  read -r -a _udids <<< "$_group"
  # deviceTypeIdentifier, not the name: CI names end in a lowercase "-ipad".
  case "$(sim_field "${_udids[0]}" deviceTypeIdentifier)" in *iPad*) _family=ipad ;; *) _family=iphone ;; esac
  _i=0
  while IFS= read -r _line; do
    SHARD_UDIDS+=("${_udids[$_i]}")
    SHARD_ARGS+=("$_line")
    SHARD_FAMILY+=("$_family")
    # Xcode's own clones only for a destination with one simulator (local use).
    if [ "${#_udids[@]}" -eq 1 ] && [ "$PARALLEL_WORKERS" -gt 1 ]; then SHARD_PARALLEL+=(1); else SHARD_PARALLEL+=(0); fi
    _i=$((_i + 1))
  done < <(plan_shards "${#_udids[@]}" "$_family")
done
unset _group _udids _family _i _line

# Simulators left without a shard (fewer tests than simulators, ONLY_TESTING, planner fallback):
# shut them down now instead of holding their memory for the whole run.
for _udid in "${ALL_UDIDS[@]}"; do
  case " ${SHARD_UDIDS[*]} " in
    *" $_udid "*) ;;
    *) echo "Simulator $_udid has no shard; shutting it down."; xcrun simctl shutdown "$_udid" 2>/dev/null || true ;;
  esac
done
unset _udid

# Run from the .xctestrun that build-for-testing wrote for the plan: concurrent shards then never
# load the project or resolve packages in the shared DerivedData. Falls back to the scheme.
# DerivedData persists between runs, so take the newest one: an older SDK's file may still be there.
XCTESTRUN=""
for _f in "$DERIVED_DATA/Build/Products/${SCHEME}_${TEST_PLAN:-Full}_iphonesimulator"*.xctestrun; do
  [ -f "$_f" ] || continue
  if [ -z "$XCTESTRUN" ] || [ "$_f" -nt "$XCTESTRUN" ]; then XCTESTRUN="$_f"; fi
done
unset _f

shard_bundle() { echo "$DERIVED_DATA/Logs/Test/ci-run-$(( $1 + 1 )).xcresult"; }

# run_shard <index>: the xcodebuild run of one shard; prints its output, returns its status.
run_shard() {
  local idx="$1" udid="${SHARD_UDIDS[$1]}" args=() extra
  read -r -a extra <<< "${SHARD_ARGS[$1]}"
  args+=(-destination "id=$udid")
  if [ -n "$XCTESTRUN" ]; then
    args+=(-xctestrun "$XCTESTRUN")
  else
    args+=("${XCODE_COMMON_ARGS[@]}")
    if [ -n "$TEST_PLAN" ]; then
      args+=(-testPlan "$TEST_PLAN")
    fi
  fi
  if [ "${#ONLY_TESTING_ARGS[@]}" -gt 0 ]; then
    args+=("${ONLY_TESTING_ARGS[@]}")
  fi
  if [ "$TEST_ITERATIONS" -gt 1 ]; then
    args+=(-retry-tests-on-failure -test-iterations "$TEST_ITERATIONS")
  fi
  if [ "${SHARD_PARALLEL[$idx]}" = "1" ]; then
    args+=(-parallel-testing-enabled YES -parallel-testing-worker-count "$PARALLEL_WORKERS")
  else
    args+=(-parallel-testing-enabled NO)
  fi
  local bundle
  bundle="$(shard_bundle "$idx")"
  rm -rf "$bundle"
  echo "=== Running tests${TEST_PLAN:+ (plan $TEST_PLAN)} shard $((idx + 1))/${#SHARD_UDIDS[@]} on $udid: ${#extra[@]} filter(s)${ONLY_TESTING:+ (filter: $ONLY_TESTING)} ==="
  ${HOST_NICE[@]+"${HOST_NICE[@]}"} xcodebuild test-without-building \
    "${args[@]}" \
    ${extra[@]+"${extra[@]}"} \
    -resultBundlePath "$bundle" \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance "${TEST_ALLOWANCE_SECONDS:-300}" \
    -maximum-test-execution-time-allowance "${TEST_ALLOWANCE_SECONDS:-300}" \
    -enableCodeCoverage NO \
    ${COLLECT_DIAGNOSTICS_ARGS[@]+"${COLLECT_DIAGNOSTICS_ARGS[@]}"}
}

# finish_shard <index> <status>: artifacts, failure annotations and measured durations.
finish_shard() {
  local idx="$1" status="$2" bundle
  bundle="$(shard_bundle "$idx")"
  export_run_artifacts "$bundle" "$((idx + 1))" "$status"
  if [ "$status" -ne 0 ]; then
    echo "::error::xcodebuild test-without-building failed with exit code $status (shard $((idx + 1)), ${SHARD_UDIDS[$idx]})" >&2
    report_test_failures "$bundle"
    FAIL=1
  fi
  [ -d "$bundle" ] || return 0
  local tests
  tests="$(xcrun xcresulttool get test-results tests --path "$bundle" --compact 2>/dev/null)" || return 0
  printf '%s' "$tests" | python3 -I "$SHARDS_PY" flaky || true
  if [ -n "$UI_TEST_DURATIONS" ]; then
    printf '%s' "$tests" \
      | python3 -I "$SHARDS_PY" record --durations "$UI_TEST_DURATIONS" --family "${SHARD_FAMILY[$idx]}" --target HappyClawUITests || true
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

shutdown_and_wait() {
  local udid="$1" tries=20 state=""
  xcrun simctl shutdown "$udid" 2>/dev/null || true
  while [ "$tries" -gt 0 ]; do
    state="$(sim_field "$udid" state)"
    [ "$state" = "Shutdown" ] && return 0
    sleep 0.5
    tries=$((tries - 1))
  done
  # Retry shutdown once before giving up so a slow CoreSimulator transition gets a second chance.
  xcrun simctl shutdown "$udid" 2>/dev/null || true
  tries=10
  while [ "$tries" -gt 0 ]; do
    state="$(sim_field "$udid" state)"
    [ "$state" = "Shutdown" ] && return 0
    sleep 0.5
    tries=$((tries - 1))
  done
  echo "::error::Simulator $udid did not reach Shutdown state after 15s (state=${state:-unknown})." >&2
  return 1
}

START_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
touch "$MARKER_FILE"

# Enforce concurrency cap up front across ALL_UDIDS (both unused simulators and deferred-wave
# simulators): every device outside Wave 1 that is not already Shutdown (including Booted or
# Booting) must reach confirmed Shutdown before Wave 1 starts.
TOTAL_SHARDS="${#SHARD_UDIDS[@]}"
_wave1_limit="$WAVE_SIZE"
[ "$_wave1_limit" -gt "$TOTAL_SHARDS" ] && _wave1_limit="$TOTAL_SHARDS"
_wave1_udids=" "
for (( _idx = 0; _idx < _wave1_limit; _idx++ )); do
  _wave1_udids="${_wave1_udids}${SHARD_UDIDS[$_idx]} "
done
for _udid in "${ALL_UDIDS[@]}"; do
  case "$_wave1_udids" in
    *" $_udid "*) continue ;;
  esac
  _st="$(sim_field "$_udid" state)"
  if [ -n "$_st" ] && [ "$_st" != "Shutdown" ]; then
    echo "Deferring non-shutdown simulator $_udid (state=${_st}, concurrency cap ${WAVE_SIZE}); waiting for Shutdown before Wave 1."
    if ! shutdown_and_wait "$_udid"; then
      FAIL=1
      exit "$FAIL"
    fi
  fi
done
unset _idx _wave1_limit _wave1_udids _udid _st

wave_boot_shard() {
  local udid="${SHARD_UDIDS[$1]}"
  echo "=== Preparing Simulator $udid ==="
  boot_simulator "$udid"
}

wave_prepare_shard() {
  prepare_simulator "${SHARD_UDIDS[$1]}"
}

wave_exec_shards() {
  local wave_start="$1" wave_end="$2" wave_count=$(( $2 - $1 ))
  local _test_start_epoch status idx pos
  _test_start_epoch="$(date +%s)"
  if [ "$wave_count" -eq 1 ]; then
    status=0
    run_shard "$wave_start" || status=$?
    finish_shard "$wave_start" "$status"
  else
    # Shards in this wave run concurrently, each output line prefixed with its shard and streamed as
    # it comes, so a hung or cancelled run still shows how far every shard got.
    local pids=() wave_indices=() statuses=()
    for (( idx = wave_start; idx < wave_end; idx++ )); do
      (
        set -o pipefail
        run_shard "$idx" 2>&1 | awk -v p="[shard $((idx + 1))] " '{ print p $0; fflush() }'
      ) &
      pids+=($!)
      wave_indices+=("$idx")
      SHARD_PIDS="$SHARD_PIDS $!"
    done
    for pos in "${!pids[@]}"; do
      status=0
      wait "${pids[$pos]}" || status=$?
      statuses+=("$status")
    done
    SHARD_PIDS=""
    for pos in "${!wave_indices[@]}"; do
      idx="${wave_indices[$pos]}"
      echo "Shard $((idx + 1))/${TOTAL_SHARDS} on ${SHARD_UDIDS[$idx]}: exit ${statuses[$pos]}"
      finish_shard "$idx" "${statuses[$pos]}"
    done
  fi
  TEST_DURATION_SECONDS="$(( TEST_DURATION_SECONDS + $(date +%s) - _test_start_epoch ))"
}

wave_audit_shard() {
  audit_simulator_logs "${SHARD_UDIDS[$1]}"
}

wave_shutdown_shard() {
  local udid="${SHARD_UDIDS[$1]}"
  echo "Shutting down Simulator $udid after Wave ${TOTAL_WAVES}..."
  shutdown_and_wait "$udid"
}

# Execute shards in bounded waves of at most WAVE_SIZE simulators (default <=2 on self-hosted Mac,
# 1 on GitHub-hosted runners). Each wave boots, tests, audits logs, and shuts down completely before
# the next wave boots, preventing 4-simulator CoreSimulator boot storms and swap thrashing.
TOTAL_WAVES=0
PEAK_CONCURRENT_SIMS=0
WAVE_ABORTED_ON_SHUTDOWN=0
run_waves "$TOTAL_SHARDS" "$WAVE_SIZE" "$SHUTDOWN_AFTER_TEST" \
  wave_boot_shard wave_prepare_shard wave_exec_shards wave_audit_shard wave_shutdown_shard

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

echo "::notice title=iOS UI Test Duration::plan=${EFFECTIVE_PLAN} runner=${RUNNER_KIND} destinations=${#DEST_GROUPS[@]} simulators=${#ALL_UDIDS[@]} shards=${#SHARD_UDIDS[@]} waves=${TOTAL_WAVES} max_concurrent=${PEAK_CONCURRENT_SIMS} workers=${PARALLEL_WORKERS} build=$(format_mmss "$BUILD_DURATION_SECONDS") test=$(format_mmss "$TEST_DURATION_SECONDS") total=$(format_mmss "$TOTAL_DURATION_SECONDS") (${BUDGET_NOTE})"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### iOS UI Test Duration (\`${EFFECTIVE_PLAN}\`)"
    echo ""
    echo "| Metric | Value |"
    echo "|---|---|"
    echo "| Runner | \`${RUNNER_KIND}\` |"
    echo "| Destinations | ${#DEST_GROUPS[@]} on ${#ALL_UDIDS[@]} simulator(s), ${#SHARD_UDIDS[@]} shard(s), ${TOTAL_WAVES} wave(s) (max_concurrent=${PEAK_CONCURRENT_SIMS}, cap=${WAVE_SIZE}, workers=${PARALLEL_WORKERS}) |"
    echo "| Build (\`build-for-testing\`) | $(format_mmss "$BUILD_DURATION_SECONDS") |"
    echo "| Tests (\`test-without-building\`) | $(format_mmss "$TEST_DURATION_SECONDS") |"
    echo "| Total script wall-clock | **$(format_mmss "$TOTAL_DURATION_SECONDS")** |"
    echo "| Job timeout budget | ${BUDGET_MINUTES}m 00s (${BUDGET_NOTE}) |"
    echo ""
  } >> "$GITHUB_STEP_SUMMARY" || true
fi

exit "$FAIL"
