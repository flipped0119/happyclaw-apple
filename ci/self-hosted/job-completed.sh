#!/bin/bash
# Runner hook (ACTIONS_RUNNER_HOOK_JOB_COMPLETED) for the self-hosted Mac. Runs after every job,
# including failed and cancelled ones, as a safety net for the job's own cleanup steps.
#   - delete this runner instance's CI simulators (hc-ci-<instance>-*, created per job by
#     .github/actions/ci-simulator, and the retired persistent ci-iphone / ci-ipad devices) with
#     ci-sims.sh from the same directory; other simulators on the Mac, including the other
#     instance's ones a concurrent job is using, are not touched
#   - publish this instance's resolved Swift packages as the cache shared by the instances
#     (spm-cache.sh from the same directory)
#   - run disk-cleanup.sh from the same directory for this instance only (archive test results,
#     prune caches)
#   - release the machine-wide iOS UI test lock if this job still holds it (ui-test-lock.sh from
#     the same directory; the job releases it itself, this covers a job that never got there)
#   - delete App Store Connect API keys and temporary signing keychains (ci/import_signing_cert.sh)
#     left in the job's temp directory; the login keychain and default keychain are never touched
set -uo pipefail

TEMP_DIR="${RUNNER_TEMP:-${RUNNER_WORK_ROOT:-$HOME/actions-runner-happyclaw-apple/_work}/_temp}"
# <runner>/_work/_temp -> <runner>: the instance that ran this job.
RUNNER_ROOT="$(dirname "$(dirname "$TEMP_DIR")")"
INSTANCE="${HC_RUNNER_INSTANCE:-}"
case "$INSTANCE" in *[!A-Za-z0-9]*) INSTANCE="" ;; esac
rm -f "$TEMP_DIR"/AuthKey_*.p8 2>/dev/null || true

# `security delete-keychain` also removes the keychain from the user search list.
security list-keychains -d user 2>/dev/null | tr -d ' "' | while IFS= read -r kc; do
  case "$kc" in
    "$TEMP_DIR"/happyclaw-signing-*.keychain-db)
      echo "Deleting leftover temporary signing keychain"
      security delete-keychain "$kc" >/dev/null 2>&1 || true ;;
  esac
done
for kc in "$TEMP_DIR"/happyclaw-signing-*.keychain-db; do
  [ -e "$kc" ] && rm -f "$kc"
done
# Standard error goes to the local log: this job log is public and errors carry paths.
mkdir -p "$HOME/Library/Logs" 2>/dev/null
HOOK_DIR="$(dirname "$0")"
if [ -f "$HOOK_DIR/ci-sims.sh" ]; then
  /bin/bash "$HOOK_DIR/ci-sims.sh" purge-instance "${INSTANCE:-1}" \
    2>>"$HOME/Library/Logs/hc-apple-runner-cleanup.log" || true
fi
if [ -f "$HOOK_DIR/ui-test-lock.sh" ]; then
  /bin/bash "$HOOK_DIR/ui-test-lock.sh" release 2>>"$HOME/Library/Logs/hc-apple-runner-cleanup.log" || true
fi
if [ -f "$HOOK_DIR/spm-cache.sh" ] && [ -d "$RUNNER_ROOT/DerivedData/SourcePackages" ]; then
  /bin/bash "$HOOK_DIR/spm-cache.sh" publish "$RUNNER_ROOT/DerivedData/SourcePackages" \
    2>>"$HOME/Library/Logs/hc-apple-runner-cleanup.log" || true
fi
if [ -x "$HOOK_DIR/disk-cleanup.sh" ] && [ -d "$RUNNER_ROOT/bin" ]; then
  HC_RUNNER_DIR="$RUNNER_ROOT" HC_CLEANUP_FROM_HOOK=1 "$HOOK_DIR/disk-cleanup.sh" \
    2>>"$HOME/Library/Logs/hc-apple-runner-cleanup.log" || true
fi
exit 0
