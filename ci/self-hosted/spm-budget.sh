#!/bin/bash
# How hard SwiftPM tests may push the self-hosted Mac right now. The Mac is also used by hand, and an
# iOS UI test job (several booted simulator clones) on the other runner instance already takes most
# of its CPU and memory: SwiftPM then backs off instead of competing with it.
#
#   spm-budget.sh            prints "<jobs> <wave>": `swift test -j <jobs>` (0 = no -j, SwiftPM's
#                            default) and how many packages to test side by side
#   spm-budget.sh --self-test
#
# Inputs (environment):
#   HC_RUNNER_ENVIRONMENT  runner.environment; anything but self-hosted prints "0 1"
#   HC_SPM_JOBS            -j while no UI test runs on the Mac (default 4)
#   HC_SPM_WAVE            packages side by side while no UI test runs (default 2)
#   HC_SPM_JOBS_SHARED     -j while a UI test job holds ui-test-lock.sh (default 2, one package)
#   HC_UI_LOCK_SCRIPT      lock script (default: ui-test-lock.sh next to this one)
# The answer is read once per package wave, so a UI test that starts or ends mid-job is picked up
# by the next wave.
set -uo pipefail

positive() { case "$1" in ''|*[!0-9]*|0) return 1 ;; *) return 0 ;; esac; }

budget() {
  if [ "${HC_RUNNER_ENVIRONMENT:-}" != "self-hosted" ]; then
    echo "0 1"
    return 0
  fi
  local jobs="${HC_SPM_JOBS:-4}" wave="${HC_SPM_WAVE:-2}" shared="${HC_SPM_JOBS_SHARED:-2}"
  positive "$jobs" || jobs=4
  positive "$wave" || wave=2
  positive "$shared" || shared=2
  local lock="${HC_UI_LOCK_SCRIPT:-$(cd "$(dirname "$0")" && pwd)/ui-test-lock.sh}"
  if [ -f "$lock" ] && bash "$lock" held 2>/dev/null; then
    echo "$shared 1"
  else
    echo "$jobs $wave"
  fi
}

self_test() {
  local tmp failures=0 got
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  printf '#!/bin/bash\nexit 0\n' > "$tmp/held.sh"
  printf '#!/bin/bash\nexit 1\n' > "$tmp/free.sh"
  check() {
    got="$(env -i PATH="$PATH" "${@:3}" bash "$SCRIPT_PATH")"
    if [ "$got" = "$2" ]; then echo "ok   $1"; else echo "FAIL $1: got '$got', want '$2'"; failures=$((failures + 1)); fi
  }
  check "hosted runners keep SwiftPM defaults, one package at a time" "0 1" HC_RUNNER_ENVIRONMENT=github-hosted
  check "self-hosted, no UI test running" "4 2" HC_RUNNER_ENVIRONMENT=self-hosted HC_UI_LOCK_SCRIPT="$tmp/free.sh"
  check "self-hosted while a UI test holds the lock" "2 1" HC_RUNNER_ENVIRONMENT=self-hosted HC_UI_LOCK_SCRIPT="$tmp/held.sh"
  check "repository overrides" "6 3" HC_RUNNER_ENVIRONMENT=self-hosted HC_UI_LOCK_SCRIPT="$tmp/free.sh" HC_SPM_JOBS=6 HC_SPM_WAVE=3
  check "shared override" "3 1" HC_RUNNER_ENVIRONMENT=self-hosted HC_UI_LOCK_SCRIPT="$tmp/held.sh" HC_SPM_JOBS_SHARED=3
  check "invalid values fall back to the defaults" "4 2" HC_RUNNER_ENVIRONMENT=self-hosted HC_UI_LOCK_SCRIPT="$tmp/free.sh" HC_SPM_JOBS=x HC_SPM_WAVE=0
  check "a missing lock script counts as no UI test" "4 2" HC_RUNNER_ENVIRONMENT=self-hosted HC_UI_LOCK_SCRIPT="$tmp/none.sh"
  if [ "$failures" -ne 0 ]; then echo "spm-budget.sh self-test: $failures failure(s)"; return 1; fi
  echo "spm-budget.sh self-test passed"
}

SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
case "${1:-}" in
  --self-test) self_test; exit $? ;;
  "") budget ;;
  *) echo "Usage: $0 [--self-test]" >&2; exit 2 ;;
esac
