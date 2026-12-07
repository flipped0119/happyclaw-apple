#!/bin/bash
# Runner hook (ACTIONS_RUNNER_HOOK_JOB_COMPLETED) for the self-hosted Mac. Runs after every job,
# including failed and cancelled ones, as a safety net for the job's own cleanup steps.
#   - shut down this runner instance's persistent CI simulators (ci-iphone / ci-ipad, with
#     -<HC_RUNNER_INSTANCE> on additional instances) if a cancelled job left them booted; they are
#     never erased or deleted, and other simulators on the Mac, including the other instances'
#     ones a concurrent job is using, are not touched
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
SUFFIX="${INSTANCE:+-$INSTANCE}"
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
xcrun simctl list devices -j 2>/dev/null | SUFFIX="$SUFFIX" /usr/bin/python3 -c '
import json, os, sys
names = ("ci-iphone" + os.environ["SUFFIX"], "ci-ipad" + os.environ["SUFFIX"])
for devs in json.load(sys.stdin).get("devices", {}).values():
    for d in devs:
        if d.get("name") in names and d.get("state") == "Booted":
            print(d["udid"])
' 2>/dev/null | while IFS= read -r udid; do
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
done
# Standard error goes to the local log: this job log is public and errors carry paths.
mkdir -p "$HOME/Library/Logs" 2>/dev/null
HOOK_DIR="$(dirname "$0")"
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
