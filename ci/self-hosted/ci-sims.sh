#!/bin/bash
# Disposable CI simulators on the self-hosted Mac.
#
# iOS test jobs create their own simulators, named hc-ci-<instance>-<run id>-<attempt>-<family>
# (.github/actions/ci-simulator), and delete them when the job ends, so simulator data never
# piles up across runs (persistent ci-iphone / ci-ipad devices once grew to 44 GB). Simulators
# of other tools and ones used by hand are never touched: only names starting with hc-ci-, and
# the retired persistent ci-iphone[-N] / ci-ipad[-N] devices, are ever deleted.
#
#   ci-sims.sh delete <udid>...            shut down and delete these simulators (the job's own)
#   ci-sims.sh purge-instance <instance> [keep-prefix]
#                                          delete every CI simulator of one runner instance, booted
#                                          or not, except names starting with keep-prefix. Only for
#                                          that instance's own job or its job-completed hook: an
#                                          instance runs one job at a time.
#   ci-sims.sh purge-idle                  delete CI simulators of any instance that are not booted,
#                                          and not-booted clones in the XCTest device set, then the
#                                          launchd directories of simulators that no longer exist in
#                                          either set (deleted by hand or by Xcode; daily run, only
#                                          while no job is running)
#   ci-sims.sh --self-test
#
# Standard output gets one summary line without paths (job logs are public).
set -uo pipefail
XCRUN="${HC_SIMS_XCRUN:-xcrun}"
# launchd_sim keeps each simulator's launchd.log and disable overrides here, per UDID (ci/sim_slim.sh);
# simctl delete leaves the directory behind.
STORE_ROOT="${HC_SIMS_STORE_ROOT:-/private/var/tmp}"
PY="${HC_SIMS_PYTHON:-/usr/bin/python3}"
[ -x "$PY" ] || PY=python3

# select <mode> <instance> <keep-prefix> < simctl-json: prints the UDIDs to delete.
select_udids() {
  MODE="$1" INSTANCE="$2" KEEP="$3" "$PY" -c '
import json, os, re, sys
mode, inst, keep = os.environ["MODE"], os.environ["INSTANCE"], os.environ["KEEP"]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
legacy = re.compile(r"^ci-(iphone|ipad)(-[A-Za-z0-9]+)?$")
for devices in data.get("devices", {}).values():
    for d in devices:
        name, udid, booted = d.get("name", ""), d.get("udid", ""), d.get("state") == "Booted"
        if not udid:
            continue
        if mode == "testing":
            if not booted:
                print(udid)
            continue
        own = name.startswith("hc-ci-")
        m = legacy.match(name)
        if mode == "instance":
            suffix = "" if inst == "1" else "-" + inst
            own_inst = name.startswith("hc-ci-%s-" % inst) or (m is not None and (m.group(2) or "") == suffix)
            if own_inst and not (keep and name.startswith(keep)):
                print(udid)
        elif mode == "idle":
            if (own or m) and not booted:
                print(udid)
'
}

delete_udids() {
  local n=0 u
  for u in "$@"; do
    case "$u" in *[!A-Fa-f0-9-]*|'') continue ;; esac
    "$XCRUN" simctl shutdown "$u" >/dev/null 2>&1 || true
    if "$XCRUN" simctl delete "$u" >/dev/null 2>&1; then n=$((n + 1)); fi
    # Also when the device is already gone: the directory outlives it.
    rm -rf "$STORE_ROOT/com.apple.CoreSimulator.SimDevice.$u"
  done
  echo "$n"
}

# prune_stores: remove launchd directories whose UDID is in neither device set. Both lists must
# succeed and the default set must not be empty: a failed or wrong-HOME list would make every
# directory look orphaned. Simulators in other device sets (Xcode Previews, playgrounds,
# `simctl --set <path>`) are not listed, so a directory is also kept while it holds a socket (a
# running simulator's syslog) or was modified within PRUNE_MIN_AGE_MIN (one day). Prints the count.
PRUNE_MIN_AGE_MIN="${HC_SIMS_PRUNE_MIN_AGE_MIN:-1440}"
prune_stores() {
  local known testing d u found n=0
  case "$PRUNE_MIN_AGE_MIN" in ''|*[!0-9]*) echo 0; return 0 ;; esac
  known="$("$XCRUN" simctl list devices -j 2>/dev/null | udids_of)" || { echo 0; return 0; }
  [ -n "$known" ] || { echo 0; return 0; }
  testing="$("$XCRUN" simctl --set testing list devices -j 2>/dev/null | udids_of)" || { echo 0; return 0; }
  known="$known
$testing"
  for d in "$STORE_ROOT"/com.apple.CoreSimulator.SimDevice.*; do
    [ -d "$d" ] || continue
    u="${d##*.}"
    case "$u" in *[!A-Fa-f0-9-]*|'') continue ;; esac
    [ "${#u}" -eq 36 ] || continue
    printf '%s\n' "$known" | grep -qix "$u" && continue
    # A find that fails (unreadable entry, unsupported option) keeps the directory.
    found="$(find "$d" -type s -print -quit 2>/dev/null)" || continue
    [ -z "$found" ] || continue
    found="$(find "$d" -newermt "-${PRUNE_MIN_AGE_MIN} minutes" -print -quit 2>/dev/null)" || continue
    [ -z "$found" ] || continue
    rm -rf "$d" && n=$((n + 1))
  done
  echo "$n"
}

# udids_of < simctl-json: every UDID in the list; fails on input that is not a device list.
udids_of() {
  "$PY" -c '
import json, sys
try:
    data = json.load(sys.stdin)
    devices = data["devices"]
except Exception:
    sys.exit(1)
for group in devices.values():
    for d in group:
        if d.get("udid"):
            print(d["udid"])
'
}

valid_instance() { case "$1" in ''|*[!A-Za-z0-9]*) return 1 ;; *) return 0 ;; esac; }

main() {
  local cmd="${1:-}" udids n
  case "$cmd" in
    delete)
      shift
      n="$(delete_udids "$@")"
      echo "ci simulators: deleted ${n}"
      ;;
    purge-instance)
      valid_instance "${2:-}" || { echo "ci-sims: invalid instance" >&2; return 2; }
      udids="$("$XCRUN" simctl list devices -j 2>/dev/null | select_udids instance "$2" "${3:-}")"
      # shellcheck disable=SC2086
      n="$(delete_udids $udids)"
      echo "ci simulators: deleted ${n} left over by earlier jobs of this runner instance"
      ;;
    purge-idle)
      udids="$("$XCRUN" simctl list devices -j 2>/dev/null | select_udids idle "" "")"
      # shellcheck disable=SC2086
      n="$(delete_udids $udids)"
      # Parallel-testing clones live in a separate device set that `simctl list` does not show.
      udids="$("$XCRUN" simctl --set testing list devices -j 2>/dev/null | select_udids testing "" "")"
      local t=0 u
      for u in $udids; do
        case "$u" in *[!A-Fa-f0-9-]*) continue ;; esac
        "$XCRUN" simctl --set testing delete "$u" >/dev/null 2>&1 && t=$((t + 1))
      done
      local p; p="$(prune_stores)"
      echo "ci simulators: deleted ${n} idle, ${t} test clones, ${p} orphaned launchd directories"
      ;;
    --self-test) self_test ;;
    *) echo "usage: ci-sims.sh delete <udid>... | purge-instance <instance> [keep-prefix] | purge-idle | --self-test" >&2; return 2 ;;
  esac
}

self_test() {
  local tmp fail=0
  tmp="$(mktemp -d)"
  cat > "$tmp/devices.json" <<'JSON'
{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
  {"name": "ci-iphone", "udid": "AAAA0001-0000-0000-0000-000000000001", "state": "Shutdown"},
  {"name": "ci-ipad", "udid": "AAAA0002-0000-0000-0000-000000000002", "state": "Booted"},
  {"name": "ci-iphone-2", "udid": "AAAA0003-0000-0000-0000-000000000003", "state": "Booted"},
  {"name": "ci-ipad-2", "udid": "AAAA0004-0000-0000-0000-000000000004", "state": "Shutdown"},
  {"name": "hc-ci-1-111-1-iphone", "udid": "AAAA0005-0000-0000-0000-000000000005", "state": "Booted"},
  {"name": "hc-ci-1-222-1-iphone", "udid": "AAAA0006-0000-0000-0000-000000000006", "state": "Booted"},
  {"name": "hc-ci-2-333-1-ipad", "udid": "AAAA0007-0000-0000-0000-000000000007", "state": "Booted"},
  {"name": "hc-ci-2-444-1-ipad", "udid": "AAAA0008-0000-0000-0000-000000000008", "state": "Shutdown"},
  {"name": "iPhone 17", "udid": "AAAA0009-0000-0000-0000-000000000009", "state": "Booted"},
  {"name": "tfr-ipad", "udid": "AAAA0010-0000-0000-0000-000000000010", "state": "Shutdown"},
  {"name": "ci-iphone-old-name", "udid": "AAAA0011-0000-0000-0000-000000000011", "state": "Shutdown"}
]}}
JSON
  cat > "$tmp/testing.json" <<'JSON'
{"devices": {"x": [
  {"name": "Clone 1 of iPhone", "udid": "BBBB0001-0000-0000-0000-000000000001", "state": "Shutdown"},
  {"name": "Clone 2 of iPhone", "udid": "BBBB0002-0000-0000-0000-000000000002", "state": "Booted"}
]}}
JSON
  cat > "$tmp/xcrun" <<EOF
#!/bin/bash
echo "\$*" >> "$tmp/calls"
if [ "\$*" = "simctl list devices -j" ]; then cat "$tmp/devices.json"; fi
if [ "\$*" = "simctl --set testing list devices -j" ]; then cat "$tmp/testing.json"; fi
exit 0
EOF
  chmod +x "$tmp/xcrun"
  XCRUN="$tmp/xcrun"
  STORE_ROOT="$tmp/store"

  deleted() { grep '^simctl delete \|^simctl --set testing delete ' "$tmp/calls" 2>/dev/null | awk '{print $NF}' | cut -c1-8 | sort | tr '\n' ' '; }
  check() {
    if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: expected [$3] got [$2]" >&2; fail=1; fi
  }

  : > "$tmp/calls"; main purge-instance 1 >/dev/null
  check "instance 1 deletes its hc-ci and legacy devices only" "$(deleted)" \
    "AAAA0001 AAAA0002 AAAA0005 AAAA0006 "
  : > "$tmp/calls"; main purge-instance 1 hc-ci-1-222-1- >/dev/null
  check "keep-prefix spares the running job's devices" "$(deleted)" "AAAA0001 AAAA0002 AAAA0005 "
  : > "$tmp/calls"; main purge-instance 2 >/dev/null
  check "instance 2 deletes its own only" "$(deleted)" "AAAA0003 AAAA0004 AAAA0007 AAAA0008 "
  : > "$tmp/calls"; main purge-idle >/dev/null
  check "idle purge deletes not-booted CI devices and test clones" "$(deleted)" \
    "AAAA0001 AAAA0004 AAAA0008 BBBB0001 "
  : > "$tmp/calls"; main delete AAAA0005-0000-0000-0000-000000000005 'bad;id' >/dev/null
  check "delete shuts down and deletes only well-formed UDIDs" "$(deleted)" "AAAA0005 "
  grep -q '^simctl shutdown AAAA0005' "$tmp/calls"; check "delete shuts the device down first" "$?" "0"
  mkdir -p "$STORE_ROOT/com.apple.CoreSimulator.SimDevice.AAAA0006-0000-0000-0000-000000000006" "$STORE_ROOT/com.apple.CoreSimulator.SimDevice.AAAA0009-0000-0000-0000-000000000009"
  main delete AAAA0006-0000-0000-0000-000000000006 >/dev/null
  check "delete removes the deleted device's launchd directory only" \
    "$(ls "$STORE_ROOT" | tr '\n' ' ')" "com.apple.CoreSimulator.SimDevice.AAAA0009-0000-0000-0000-000000000009 "
  # Orphan candidates: CCCC0001 (old), cccc0002 (old, lower case), CCCC0003 (recently modified),
  # CCCC0004 (old, holds a socket); BBBB0002 is a test clone.
  local s="$STORE_ROOT/com.apple.CoreSimulator.SimDevice"
  store_fixture() {
    rm -rf "$STORE_ROOT"; mkdir -p "$s.CCCC0001-0000-0000-0000-000000000001" "$s.cccc0002-0000-0000-0000-000000000002" \
      "$s.CCCC0003-0000-0000-0000-000000000003" "$s.CCCC0004-0000-0000-0000-000000000004" \
      "$s.BBBB0002-0000-0000-0000-000000000002" "$s.AAAA0009-0000-0000-0000-000000000009" "$STORE_ROOT/unrelated"
    # Relative path: AF_UNIX paths are limited to 104 bytes on macOS.
    (cd "$s.CCCC0004-0000-0000-0000-000000000004" && "$PY" -c 'import socket; socket.socket(socket.AF_UNIX).bind("sock")')
    touch -t 200001010000 "$s.CCCC0001-0000-0000-0000-000000000001" "$s.cccc0002-0000-0000-0000-000000000002" \
      "$s.CCCC0004-0000-0000-0000-000000000004" "$s.CCCC0004-0000-0000-0000-000000000004/sock" \
      "$s.BBBB0002-0000-0000-0000-000000000002" "$s.AAAA0009-0000-0000-0000-000000000009"
  }
  store_left() { ls "$STORE_ROOT" | sed -E 's/^com\.apple\.CoreSimulator\.SimDevice\.([0-9A-Fa-f]{8})-.*/\1/' | LC_ALL=C sort | tr '\n' ' '; }
  store_fixture; main purge-idle >/dev/null
  check "idle purge removes old, socket-free launchd directories of devices in neither set" \
    "$(store_left)" "AAAA0009 BBBB0002 CCCC0003 CCCC0004 unrelated "
  cp "$tmp/testing.json" "$tmp/json.ok"
  store_fixture; echo "not json" > "$tmp/testing.json"; main purge-idle >/dev/null; cp "$tmp/json.ok" "$tmp/testing.json"
  check "a failed testing-set list removes no launchd directory" "$(store_left)" \
    "AAAA0009 BBBB0002 CCCC0001 CCCC0003 CCCC0004 cccc0002 unrelated "
  cp "$tmp/devices.json" "$tmp/json.ok"
  store_fixture; echo "not json" > "$tmp/devices.json"; main purge-idle >/dev/null; cp "$tmp/json.ok" "$tmp/devices.json"
  check "a failed default-set list removes no launchd directory" "$(store_left)" \
    "AAAA0009 BBBB0002 CCCC0001 CCCC0003 CCCC0004 cccc0002 unrelated "
  store_fixture; echo '{"devices": {}}' > "$tmp/devices.json"; main purge-idle >/dev/null; cp "$tmp/json.ok" "$tmp/devices.json"
  check "an empty default set (wrong HOME) removes no launchd directory" "$(store_left)" \
    "AAAA0009 BBBB0002 CCCC0001 CCCC0003 CCCC0004 cccc0002 unrelated "
  store_fixture; PRUNE_MIN_AGE_MIN=abc; main purge-idle >/dev/null; PRUNE_MIN_AGE_MIN=1440
  check "an invalid minimum age removes no launchd directory" "$(store_left)" \
    "AAAA0009 BBBB0002 CCCC0001 CCCC0003 CCCC0004 cccc0002 unrelated "
  if main purge-instance 'x;y' >/dev/null 2>&1; then check "invalid instance refused" 0 2; else echo "ok: invalid instance refused"; fi
  if grep -q 'shutdown all' "$tmp/calls"; then check "never shuts down all simulators" 1 0; fi
  rm -rf "$tmp"
  [ "$fail" = 0 ] && echo "ci-sims self-test passed"
  return "$fail"
}

main "$@"
