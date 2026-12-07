#!/bin/bash
# Runner hook (ACTIONS_RUNNER_HOOK_JOB_COMPLETED) for the self-hosted Mac. Runs after every job,
# including failed and cancelled ones, as a safety net for the job's own cleanup steps.
#   - shut down the persistent CI simulators (ci-iphone / ci-ipad) if a cancelled job left them
#     booted; they are never erased or deleted, and other simulators on the Mac are not touched
#   - run disk-cleanup.sh from the same directory (archive test results, prune caches)
#   - delete App Store Connect API keys and temporary signing keychains (ci/import_signing_cert.sh)
#     left in the job's temp directory; the login keychain and default keychain are never touched
set -uo pipefail

TEMP_DIR="${RUNNER_TEMP:-${RUNNER_WORK_ROOT:-$HOME/actions-runner-happyclaw-apple/_work}/_temp}"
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
xcrun simctl list devices -j 2>/dev/null | /usr/bin/python3 -c '
import json, sys
for devs in json.load(sys.stdin).get("devices", {}).values():
    for d in devs:
        if d.get("name") in ("ci-iphone", "ci-ipad") and d.get("state") == "Booted":
            print(d["udid"])
' 2>/dev/null | while IFS= read -r udid; do
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
done
CLEANUP="$(dirname "$0")/disk-cleanup.sh"
if [ -x "$CLEANUP" ]; then
  # Standard error goes to the local log: this job log is public and errors carry paths.
  mkdir -p "$HOME/Library/Logs" 2>/dev/null
  HC_CLEANUP_FROM_HOOK=1 "$CLEANUP" 2>>"$HOME/Library/Logs/hc-apple-runner-cleanup.log" || true
fi
exit 0
