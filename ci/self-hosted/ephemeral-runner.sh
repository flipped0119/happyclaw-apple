#!/bin/bash
# Runs the self-hosted Mac runner as an *ephemeral* runner: each registration takes exactly one
# job, after which GitHub removes it and the runner process exits. This loop then wipes the work
# directory and registers a fresh runner, so no checkout, temp file or credential from one job is
# left for the next one.
#
# Started by a LaunchAgent in place of the runner's own `runsvc.sh` (see README.md). It uses the
# Mac user's own `gh` login to fetch a short-lived registration token; the token is passed to the
# runner through its environment (ACTIONS_RUNNER_INPUT_TOKEN), never on a command line.
#
# Kept between jobs on purpose: the build cache in <runner>/DerivedData (pruned by
# disk-cleanup.sh), the persistent CI simulators, and the hook configuration in <runner>/.env.
# The Mac itself is not reset: a job can still change the user's global state. The trusted-actor
# check in job-started.sh stays the boundary for who may run code here.
set -uo pipefail

REPO="${HC_RUNNER_REPO:-flipped0119/happyclaw-apple}"
RUNNER_DIR="${HC_RUNNER_DIR:-$HOME/actions-runner-happyclaw-apple}"
RUNNER_NAME="${HC_RUNNER_NAME:-flippedmini-hc-apple}"
RUNNER_LABELS="${HC_RUNNER_LABELS:-hc-apple-mini}"
LOG_FILE="${HC_RUNNER_LOG:-$HOME/Library/Logs/hc-apple-runner-ephemeral.log}"
# Back-off between failed attempts: 30 s, doubling up to 15 min. A runner that exits within a
# minute counts as failed too, so a broken runner cannot loop on registration tokens.
BACKOFF_MIN=30
BACKOFF_MAX=900
backoff=$BACKOFF_MIN
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

log() {
  if [ -f "$LOG_FILE" ] && [ "$(stat -f %z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$LOG_FILE" "$LOG_FILE.1"
  fi
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"
}

cd "$RUNNER_DIR" || { log "runner directory $RUNNER_DIR is missing"; exit 1; }

child=""
stop() {
  log "stopping"
  # The runner finishes or cancels its current job on SIGINT; wait for it so launchd does not
  # leave a half-run job behind.
  [ -n "$child" ] && kill -INT "$child" 2>/dev/null && wait "$child" 2>/dev/null
  exit 0
}
trap stop TERM INT

pause() {
  log "$1; retrying in ${backoff}s"
  sleep "$backoff" & wait $!
  backoff=$(( backoff * 2 ))
  [ "$backoff" -le "$BACKOFF_MAX" ] || backoff=$BACKOFF_MAX
}

while true; do
  # A fresh start: the previous job's checkout and temp files go, and so does any registration
  # left over from a run that was killed before GitHub removed it.
  rm -rf "$RUNNER_DIR/_work"
  rm -f .runner .credentials .credentials_rsaparams

  if ! token="$(gh api -X POST "repos/$REPO/actions/runners/registration-token" -q .token 2>>"$LOG_FILE")" \
    || [ -z "$token" ]; then
    pause "could not get a registration token"
    continue
  fi

  if ! ACTIONS_RUNNER_INPUT_TOKEN="$token" ./config.sh --unattended --ephemeral --replace \
      --url "https://github.com/$REPO" --name "$RUNNER_NAME" --labels "$RUNNER_LABELS" \
      --work _work >>"$LOG_FILE" 2>&1; then
    unset token
    pause "registration failed"
    continue
  fi
  unset token
  log "registered; waiting for one job"

  started=$SECONDS
  ./run.sh >>"$LOG_FILE" 2>&1 &
  child=$!
  wait "$child"
  rc=$?
  child=""
  if [ "$rc" -ne 0 ] || [ $(( SECONDS - started )) -lt 60 ]; then
    pause "runner exited ($rc) after $(( SECONDS - started ))s"
  else
    log "runner exited ($rc) after its job"
    backoff=$BACKOFF_MIN
  fi
done
