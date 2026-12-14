#!/bin/bash
# Turns off the iOS simulator background daemons UI tests do not need (Siri, Spotlight, iCloud,
# widgets, photo analysis, ...; the list is ci/sim-slim-labels.txt, derived from simslim). A stock
# iOS simulator starts ~250 processes and settles around 3-4 GB; slim ones need about a quarter.
#
# launchd_sim is a host process: a simulator's `launchctl disable` overrides are not in the device's
# data directory but in /private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist,
# keyed by UDID. launchd_sim reads that file when the device boots, so writing it while the device
# is shut down makes the very first boot slim, with no boot-disable-reboot cycle. It is also why
# `simctl clone` (and Xcode's parallel-testing clones) never inherit the overrides. iOS 18.5 and
# newer runtimes keep the overrides across boots; older ones ignore the file.
#
#   sim_slim.sh apply <udid>     shut-down device: write the overrides for its first boot (seconds);
#                                booted device: `launchctl disable` + stop each daemon now (slower,
#                                for long-lived local simulators)
#   sim_slim.sh verify <udid>    booted device: print how many listed labels launchd reports as
#                                disabled; warns (does not fail) when some are not
#   sim_slim.sh is-slim <udid>   booted device: exit 0 if every listed label is disabled (quiet)
#   sim_slim.sh --self-test
# ci/self-hosted/ci-sims.sh removes a deleted simulator's override directory.
#
# Environment: HC_SIM_SLIM_LABELS (label file), HC_SIM_SLIM_STORE_ROOT (default /private/var/tmp),
# HC_SIM_SLIM_XCRUN (default xcrun), for tests.
set -uo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LABELS_FILE="${HC_SIM_SLIM_LABELS:-$SCRIPT_DIR/sim-slim-labels.txt}"
STORE_ROOT="${HC_SIM_SLIM_STORE_ROOT:-/private/var/tmp}"
XCRUN="${HC_SIM_SLIM_XCRUN:-xcrun}"
PY=/usr/bin/python3
[ -x "$PY" ] || PY=python3

log() { printf 'sim_slim: %s\n' "$*" >&2; }

valid_udid() { [[ "$1" =~ ^[0-9A-Fa-f-]{36}$ ]]; }

labels() { sed -e 's/#.*//' -e 's/[[:space:]]//g' "$LABELS_FILE" | grep -v '^$'; }

# A missing or empty list must fail loudly: it would otherwise "slim" nothing and boot stock.
require_labels() {
  if [ ! -s "$LABELS_FILE" ] || [ -z "$(labels)" ]; then
    log "label list $LABELS_FILE is missing or empty"
    return 1
  fi
}

device_state() {
  "$XCRUN" simctl list devices -j 2>/dev/null | UDID="$1" "$PY" -I -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for ds in data.get("devices", {}).values():
    for d in ds:
        if d.get("udid") == os.environ["UDID"]:
            print(d.get("state", ""))
'
}

# Merges the labels into the store as disabled, keeping every other entry (launchd_sim writes its
# own explicit enables there), and replaces the file atomically.
write_store() {
  local udid="$1" dir="$STORE_ROOT/com.apple.CoreSimulator.SimDevice.$1"
  mkdir -p "$dir" || return 1
  chmod 700 "$dir" 2>/dev/null || true
  labels | STORE="$dir/disabled.plist" "$PY" -I -c '
import os, plistlib, sys, tempfile
path = os.environ["STORE"]
entries = {}
if os.path.exists(path):
    with open(path, "rb") as f:
        try:
            loaded = plistlib.load(f)
        except Exception:
            loaded = {}
    if isinstance(loaded, dict):
        entries = {k: v for k, v in loaded.items() if isinstance(k, str) and isinstance(v, bool)}
labels = [l for l in sys.stdin.read().split() if l]
for label in labels:
    entries[label] = True
fd, tmp = tempfile.mkstemp(prefix="disabled.plist.", dir=os.path.dirname(path))
with os.fdopen(fd, "wb") as f:
    plistlib.dump(dict(sorted(entries.items())), f, fmt=plistlib.FMT_XML, sort_keys=True)
os.chmod(tmp, 0o644)
os.replace(tmp, path)
print(len(labels))
'
}

apply() {
  local udid="$1" state n=0 label
  valid_udid "$udid" || { log "invalid UDID: $udid"; return 2; }
  require_labels || return 1
  state="$(device_state "$udid")"
  case "$state" in
    Shutdown)
      n="$(write_store "$udid")" || { log "could not write the launchd overrides of $udid"; return 1; }
      echo "Simulator slim: $n daemons disabled before boot."
      ;;
    Booted)
      for label in $(labels); do
        if "$XCRUN" simctl spawn "$udid" launchctl disable "system/$label" >/dev/null 2>&1; then
          n=$((n + 1))
        fi
        "$XCRUN" simctl spawn "$udid" launchctl kill SIGTERM "system/$label" >/dev/null 2>&1 || true
      done
      echo "Simulator slim: $n daemons disabled on the running simulator."
      [ "$n" -gt 0 ]
      ;;
    "") log "no simulator $udid"; return 1 ;;
    *) log "simulator $udid is $state; apply needs Shutdown or Booted"; return 1 ;;
  esac
}

# counts <udid>: prints "<disabled> <total>" for a booted device; fails if launchd cannot be read.
counts() {
  local out total have
  out="$("$XCRUN" simctl spawn "$1" launchctl print-disabled system 2>/dev/null)" || return 1
  total="$(labels | wc -l | tr -d ' ')"
  have="$(printf '%s\n' "$out" | labels_disabled_in | wc -l | tr -d ' ')"
  echo "$have $total"
}

is_slim() {
  local have total
  valid_udid "$1" || return 2
  require_labels || return 1
  read -r have total < <(counts "$1") || return 1
  [ -n "$have" ] && [ "$have" -ge "$total" ]
}

verify() {
  local udid="$1" have total
  valid_udid "$udid" || { log "invalid UDID: $udid"; return 2; }
  require_labels || { echo "::warning::Simulator slim: label list missing"; return 0; }
  if ! read -r have total < <(counts "$udid") || [ -z "$have" ]; then
    echo "::warning::Simulator slim: could not read launchd overrides of a CI simulator"
    return 0
  fi
  if [ "$have" -lt "$total" ]; then
    echo "::warning::Simulator slim: only $have of $total daemons are disabled (runtime older than iOS 18.5, or the overrides were not read at boot)"
  else
    echo "Simulator slim verified: $have of $total daemons disabled."
  fi
}

# stdin: `launchctl print-disabled` output; prints the listed labels it reports as disabled
# ("label" => disabled  on current launchd, "label" => true  on older ones).
labels_disabled_in() {
  LABELS="$(labels)" "$PY" -I -c '
import os, re, sys
want = set(os.environ["LABELS"].split())
for line in sys.stdin:
    m = re.match(r"\s*\"([^\"]+)\"\s*=>\s*(\S+)", line)
    if m and m.group(2) in ("disabled", "true") and m.group(1) in want:
        print(m.group(1))
'
}

self_test() {
  local tmp failures=0 out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }
  local A=11111111-2222-3333-4444-555555555555 B=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE
  printf '# comment\ncom.apple.one\n\ncom.apple.two  # trailing\n' > "$tmp/labels.txt"
  cat > "$tmp/xcrun" <<EOF
#!/bin/bash
echo "\$*" >> "$tmp/calls"
case "\$*" in
  "simctl list devices -j") printf '{"devices":{"r":[{"udid":"$A","state":"Shutdown"},{"udid":"$B","state":"Booted"}]}}' ;;
  *"print-disabled system") printf 'disabled services = {\n\t"com.apple.one" => disabled\n\t"com.apple.other" => disabled\n\t"com.apple.two" => enabled\n}\n' ;;
esac
EOF
  chmod +x "$tmp/xcrun"
  run() { HC_SIM_SLIM_LABELS="$tmp/labels.txt" HC_SIM_SLIM_STORE_ROOT="$tmp/store" HC_SIM_SLIM_XCRUN="$tmp/xcrun" bash "$SCRIPT_PATH" "$@"; }
  local store="$tmp/store/com.apple.CoreSimulator.SimDevice.$A/disabled.plist"

  mkdir -p "$(dirname "$store")"
  plutil -create xml1 "$store" 2>/dev/null || printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict/></plist>\n' > "$store"
  plutil -insert com.apple.kept -bool false "$store" 2>/dev/null || "$PY" -I -c 'import plistlib,sys; plistlib.dump({"com.apple.kept": False}, open(sys.argv[1],"wb"))' "$store"
  out="$(run apply "$A" 2>&1)"
  check "a shut-down device gets its overrides written, not spawned" \
    '[ "$out" = "Simulator slim: 2 daemons disabled before boot." ] && ! grep -q spawn "$tmp/calls"'
  check "the store disables every listed label and keeps the runtime's own entries" \
    '"$PY" -I -c "import plistlib,sys; d=plistlib.load(open(sys.argv[1],\"rb\")); sys.exit(0 if d=={\"com.apple.kept\":False,\"com.apple.one\":True,\"com.apple.two\":True} else 1)" "$store"'
  run apply "$A" >/dev/null 2>&1
  check "applying twice is idempotent" \
    '"$PY" -I -c "import plistlib,sys; d=plistlib.load(open(sys.argv[1],\"rb\")); sys.exit(0 if len(d)==3 else 1)" "$store"'
  rm -f "$tmp/calls"
  out="$(run apply "$B" 2>&1)"
  check "a booted device is slimmed live: disable and stop each label" \
    '[ "$out" = "Simulator slim: 2 daemons disabled on the running simulator." ] && [ "$(grep -c "launchctl disable" "$tmp/calls")" = 2 ] && [ "$(grep -c "launchctl kill" "$tmp/calls")" = 2 ]'
  run apply 99999999-0000-0000-0000-000000000000 >/dev/null 2>&1
  check "an unknown device fails" '[ $? -ne 0 ]'
  run apply "../../etc" >/dev/null 2>&1
  check "a malformed UDID is rejected" '[ $? -eq 2 ]'
  out="$(run verify "$B" 2>&1)"
  check "verify warns when a listed label is not disabled" '[[ "$out" == *"only 1 of 2"* ]]'
  run is-slim "$B"
  check "is-slim fails while a listed label is still enabled" '[ $? -ne 0 ]'
  printf '# only a comment\n' > "$tmp/labels.txt"
  out="$(run apply "$A" 2>&1)"; rc=$?
  check "an empty label list fails instead of slimming nothing" '[ "$rc" -ne 0 ] && [[ "$out" == *"missing or empty"* ]]'
  HC_SIM_SLIM_LABELS="$tmp/absent.txt" HC_SIM_SLIM_STORE_ROOT="$tmp/store" HC_SIM_SLIM_XCRUN="$tmp/xcrun" bash "$SCRIPT_PATH" apply "$A" >/dev/null 2>&1
  check "a missing label list fails" '[ $? -ne 0 ]'
  check "the shipped label list is present and not trivially short" \
    '[ "$(sed -e "s/#.*//" -e "s/[[:space:]]//g" "$SCRIPT_DIR/sim-slim-labels.txt" 2>/dev/null | grep -c .)" -ge 100 ]'
  check "the shipped label list keeps the services UI tests and the log audit need" \
    '[ -s "$SCRIPT_DIR/sim-slim-labels.txt" ] && ! grep -qxE "com\.apple\.(assistantd|gamed|sharingd|logd|diagnosticd|testmanagerd)" <(sed -e "s/#.*//" -e "s/[[:space:]]//g" "$SCRIPT_DIR/sim-slim-labels.txt")'

  if [ "$failures" -ne 0 ]; then echo "sim_slim.sh self-test: $failures failure(s)"; return 1; fi
  echo "sim_slim.sh self-test passed"
}

SCRIPT_PATH="$SCRIPT_DIR/$(basename "$0")"
case "${1:-}" in
  --self-test) self_test; exit $? ;;
  apply) [ $# -eq 2 ] || { echo "Usage: $0 apply <udid>" >&2; exit 2; }; apply "$2"; exit $? ;;
  verify) [ $# -eq 2 ] || { echo "Usage: $0 verify <udid>" >&2; exit 2; }; verify "$2"; exit $? ;;
  is-slim) [ $# -eq 2 ] || { echo "Usage: $0 is-slim <udid>" >&2; exit 2; }; is_slim "$2"; exit $? ;;
  *) echo "Usage: $0 apply|verify|is-slim <udid> | --self-test" >&2; exit 2 ;;
esac
