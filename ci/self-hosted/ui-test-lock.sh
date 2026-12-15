#!/bin/bash
# Machine-wide lock that lets only one iOS UI test job run on the self-hosted Mac at a time, across
# runner instances, matrix jobs, pull requests and releases. Two jobs that each build the app and
# boot simulators push a 16 GB Mac deep into swap; lighter jobs (SwiftPM tests, macOS build) do not
# take the lock and still run on both instances.
#
#   ui-test-lock.sh acquire     wait until the lock is free and take it for this job
#   ui-test-lock.sh release     give the lock back if this job holds it (safe to call twice)
#   ui-test-lock.sh held        exit 0 if a live job holds the lock (read-only; lighter jobs such as
#                               SwiftPM tests use it to run with fewer compile jobs meanwhile)
#   ui-test-lock.sh --self-test run against a throwaway directory with stub holders
#
# The lock is a file created with O_EXCL (noclobber) that records the job's Runner.Worker process,
# which lives exactly as long as the job. Waiters take a lock over when that process is gone, so a
# cancelled job or a crashed runner frees the lock without anyone releasing it; a lock older than
# HC_UI_LOCK_MAX_AGE (3 h, above every job timeout) is taken over as well, in case the PID was
# reused. The job releases it in an always() step and the job-completed hook releases it again.
# GitHub Actions `concurrency` is not used: it keeps one pending run per group and cancels the rest.
set -uo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

LOCK="${HC_UI_LOCK_FILE:-$HOME/Library/Caches/hc-apple-ci/ios-ui-test.lock}"
WAIT="${HC_UI_LOCK_WAIT:-2700}"          # seconds a job waits before failing (45 min)
MAX_AGE="${HC_UI_LOCK_MAX_AGE:-10800}"   # seconds after which any lock counts as stale
POLL="${HC_UI_LOCK_POLL:-5}"           # seconds between tries; fractions work (sleep 0.1)
HOLDER_COMM="${HC_UI_LOCK_HOLDER_COMM:-Runner.Worker}"
GUARD="$LOCK.takeover"

log() { printf 'ui-test-lock: %s\n' "$*" >&2; }

# The Runner.Worker process running this job: the nearest ancestor with that name.
owner_pid() {
  if [ -n "${HC_UI_LOCK_OWNER_PID:-}" ]; then echo "$HC_UI_LOCK_OWNER_PID"; return 0; fi
  local pid=$$ comm
  while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
    comm="$(ps -o comm= -p "$pid" 2>/dev/null)" || return 1
    comm="${comm##*/}"
    [ "${comm%% *}" = "$HOLDER_COMM" ] && { echo "$pid"; return 0; }
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
  done
  return 1
}

lock_pid() { head -n 1 "$LOCK" 2>/dev/null | tr -cd '0-9'; }
lock_note() { sed -n 2p "$LOCK" 2>/dev/null; }

# GNU stat first: on Linux `stat -f` means file system status and does not fail.
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# A holder is alive while its process exists and still is a job worker.
holder_alive() {
  local pid="$1" comm
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 1
  comm="$(ps -o comm= -p "$pid" 2>/dev/null)" || return 1
  comm="${comm##*/}"
  [ "${comm%% *}" = "$HOLDER_COMM" ]
}

# Removes the lock if it still belongs to <stale pid>. The check and the removal run under a
# short-lived mkdir guard, so a waiter can never delete a lock another waiter has just taken.
take_over() {
  local stale="$1" age
  if ! mkdir "$GUARD" 2>/dev/null; then
    age=$(( $(date +%s) - $(mtime "$GUARD" || date +%s) ))
    [ "$age" -gt 60 ] && rmdir "$GUARD" 2>/dev/null
    return 0
  fi
  [ "$(lock_pid)" = "$stale" ] && rm -f "$LOCK"
  rmdir "$GUARD" 2>/dev/null
}

acquire() {
  local me holder age start waited=0 next_note=0 note
  me="$(owner_pid)" || { echo "::error::ui-test-lock: no Runner.Worker process above this step" >&2; return 1; }
  mkdir -p "$(dirname "$LOCK")" || return 1
  note="${GITHUB_REPOSITORY:-local} run ${GITHUB_RUN_ID:-?} job ${GITHUB_JOB:-?}${HC_RUNNER_INSTANCE:+ (instance $HC_RUNNER_INSTANCE)}"
  start=$(date +%s)
  while :; do
    # Measured on the clock, not by adding up polls: POLL may be a fraction.
    waited=$(( $(date +%s) - start ))
    if ( set -o noclobber; printf '%s\n%s\n' "$me" "$note" > "$LOCK" ) 2>/dev/null; then
      log "acquired after ${waited}s"
      return 0
    fi
    holder="$(lock_pid)"
    if [ "$holder" = "$me" ]; then
      log "already held by this job"
      return 0
    fi
    age=$(( $(date +%s) - $(mtime "$LOCK" || date +%s) ))
    if ! holder_alive "$holder"; then
      log "taking over a lock left by a job that is gone ($(lock_note))"
      take_over "$holder"
      continue
    fi
    if [ "$age" -gt "$MAX_AGE" ]; then
      log "taking over a lock older than ${MAX_AGE}s ($(lock_note))"
      take_over "$holder"
      continue
    fi
    if [ "$waited" -ge "$WAIT" ]; then
      echo "::error::Gave up after ${WAIT}s waiting for the iOS UI test lock held by $(lock_note)" >&2
      return 1
    fi
    if [ "$waited" -ge "$next_note" ]; then
      log "waiting for another iOS UI test job to finish: $(lock_note) (${waited}s so far)"
      next_note=$((next_note + 60))
    fi
    sleep "$POLL"
  done
}

# Read-only: does a live job hold the lock right now? Never takes over or removes anything.
held() {
  local holder age
  [ -f "$LOCK" ] || return 1
  holder="$(lock_pid)"
  holder_alive "$holder" || return 1
  age=$(( $(date +%s) - $(mtime "$LOCK" || date +%s) ))
  [ "$age" -le "$MAX_AGE" ]
}

release() {
  local me
  me="$(owner_pid)" || return 0
  if [ -f "$LOCK" ] && [ "$(lock_pid)" = "$me" ]; then
    rm -f "$LOCK"
    log "released"
  fi
  return 0
}

self_test() {
  local tmp failures=0 a b rc start
  tmp="$(mktemp -d)"
  trap '{ kill $(jobs -p); wait; } 2>/dev/null; rm -rf "$tmp"' RETURN
  check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }
  # Stub job workers are `sleep` processes; the lock lives in the throwaway directory.
  run() {
    local owner="$1"; shift
    HC_UI_LOCK_FILE="$tmp/lock" HC_UI_LOCK_HOLDER_COMM=sleep HC_UI_LOCK_POLL=0.1 \
      HC_UI_LOCK_OWNER_PID="$owner" bash "$SCRIPT_PATH" "$@" 2>/dev/null
  }
  sleep 300 & a=$!
  sleep 300 & b=$!

  run "$a" held; rc=$?
  check "held reports a free lock as not held" '[ "$rc" -ne 0 ] && [ ! -e "$tmp/lock" ]'
  run "$a" acquire
  check "a free lock is taken at once" '[ "$(head -n 1 "$tmp/lock")" = "$a" ]'
  run "$b" held; rc=$?
  check "held reports a lock of a live job as held" '[ "$rc" -eq 0 ] && [ "$(head -n 1 "$tmp/lock")" = "$a" ]'
  run "$a" acquire
  check "taking it again from the same job succeeds" '[ $? -eq 0 ] && [ "$(head -n 1 "$tmp/lock")" = "$a" ]'

  start=$(date +%s)
  HC_UI_LOCK_WAIT=1 run "$b" acquire; rc=$?
  check "a second job waits, then gives up without touching the lock" \
    '[ "$rc" -ne 0 ] && [ $(( $(date +%s) - start )) -ge 1 ] && [ "$(head -n 1 "$tmp/lock")" = "$a" ]'

  run "$b" release
  check "release by a job that does not hold the lock keeps it" '[ "$(head -n 1 "$tmp/lock")" = "$a" ]'

  ( HC_UI_LOCK_WAIT=20 run "$b" acquire; echo $? > "$tmp/b.rc" ) &
  local waiter=$!
  sleep 0.5
  check "the waiter is still waiting while the holder runs" '[ ! -e "$tmp/b.rc" ]'
  run "$a" release
  wait "$waiter"
  check "the waiter gets the lock once it is released" \
    '[ "$(cat "$tmp/b.rc")" = 0 ] && [ "$(head -n 1 "$tmp/lock")" = "$b" ]'

  kill "$b" 2>/dev/null; wait "$b" 2>/dev/null
  run "$a" held; rc=$?
  check "held ignores a lock whose job is gone and leaves it in place" '[ "$rc" -ne 0 ] && [ "$(head -n 1 "$tmp/lock")" = "$b" ]'
  HC_UI_LOCK_WAIT=5 run "$a" acquire; rc=$?
  check "a lock whose job is gone (cancelled job, crashed runner) is taken over" \
    '[ "$rc" -eq 0 ] && [ "$(head -n 1 "$tmp/lock")" = "$a" ]'

  run "$a" release
  printf '%s\n%s\n' "$$" "pid reused by another process" > "$tmp/lock"
  HC_UI_LOCK_WAIT=5 run "$a" acquire; rc=$?
  check "a lock naming a live process that is not a job worker is taken over" \
    '[ "$rc" -eq 0 ] && [ "$(head -n 1 "$tmp/lock")" = "$a" ]'

  run "$a" release
  sleep 300 & b=$!
  printf '%s\nold\n' "$b" > "$tmp/lock"
  touch -t 202001010000 "$tmp/lock"
  HC_UI_LOCK_WAIT=5 run "$a" acquire; rc=$?
  check "a lock older than the maximum age is taken over" '[ "$rc" -eq 0 ] && [ "$(head -n 1 "$tmp/lock")" = "$a" ]'

  run "$a" release
  check "release removes the lock" '[ ! -e "$tmp/lock" ]'
  run "$a" release
  check "releasing twice is harmless" '[ $? -eq 0 ] && [ ! -e "$tmp/lock" ]'

  # Several waiters racing for a stale lock: exactly one ends up holding it at any time.
  printf '999999\ngone\n' > "$tmp/lock"
  local p racers=()
  for _ in 1 2 3; do
    sleep 300 & p=$!
    ( HC_UI_LOCK_WAIT=30 run "$p" acquire && echo "$p" >> "$tmp/order" \
        && sleep 0.3 && [ "$(head -n 1 "$tmp/lock")" = "$p" ] && echo ok >> "$tmp/held" \
        && run "$p" release ) &
    racers+=($!)
  done
  wait "${racers[@]}"
  check "racing waiters each get the lock in turn" \
    '[ "$(wc -l < "$tmp/order")" -eq 3 ] && [ "$(wc -l < "$tmp/held")" -eq 3 ] && [ ! -e "$tmp/lock" ]'

  # Without an explicit owner the lock names the nearest Runner.Worker ancestor (a bash started
  # through a symlink of that name; ps reports the name it was started under).
  ln -s "$(command -v bash)" "$tmp/Runner.Worker"
  "$tmp/Runner.Worker" -c 'echo $$ > "$1/worker"; HC_UI_LOCK_FILE="$1/lock" bash "$2" acquire 2>/dev/null; cp "$1/lock" "$1/seen"; HC_UI_LOCK_FILE="$1/lock" bash "$2" release 2>/dev/null; true' \
    _ "$tmp" "$SCRIPT_PATH"
  check "the lock names the job's Runner.Worker process and the job releases it" \
    '[ -s "$tmp/worker" ] && [ "$(head -n 1 "$tmp/seen")" = "$(cat "$tmp/worker")" ] && [ ! -e "$tmp/lock" ]'
  # (A worker name that matches nothing: the self-test itself runs inside a real CI job.)
  HC_UI_LOCK_FILE="$tmp/lock" HC_UI_LOCK_HOLDER_COMM=no-such-worker bash "$SCRIPT_PATH" acquire 2>/dev/null; rc=$?
  check "acquiring outside a runner job fails instead of taking the lock" '[ "$rc" -ne 0 ] && [ ! -e "$tmp/lock" ]'

  if [ "$failures" -ne 0 ]; then
    echo "ui-test-lock.sh self-test: $failures failure(s)"
    return 1
  fi
  echo "ui-test-lock.sh self-test passed"
}

SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
case "${1:-}" in
  --self-test) self_test; exit $? ;;
  acquire) acquire; exit $? ;;
  release) release; exit $? ;;
  held) held; exit $? ;;
  *) echo "Usage: $0 acquire|release|held | --self-test" >&2; exit 2 ;;
esac
