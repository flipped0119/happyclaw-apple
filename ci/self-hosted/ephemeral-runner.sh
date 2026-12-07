#!/bin/bash
# Runs the self-hosted Mac runner as an *ephemeral* runner: each registration takes exactly one
# job, after which GitHub removes it and the runner process exits. This loop then wipes the work
# directory and registers a fresh runner, so no checkout, temp file or credential from one job is
# left for the next one.
#
#   ephemeral-runner.sh              the loop (started by a LaunchAgent, see README.md)
#   ephemeral-runner.sh --self-test  run the loop against stub commands and check its behaviour
#
# It uses the Mac user's own `gh` login to fetch a short-lived registration token; the token is
# passed to the runner through its environment (ACTIONS_RUNNER_INPUT_TOKEN), never on a command
# line.
#
# Kept between jobs on purpose: the build cache in <runner>/DerivedData (pruned by the
# job-completed hook), the persistent CI simulators, and the hook configuration in <runner>/.env.
# The Mac itself is not reset: a job can still change the user's global state. The trusted-actor
# check in job-started.sh stays the boundary for who may run code here.
set -uo pipefail
# HC_RUNNER_TEST_BIN: self-test only, a directory of stub commands.
export PATH="${HC_RUNNER_TEST_BIN:+$HC_RUNNER_TEST_BIN:}/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

load_settings() {
  REPO="${HC_RUNNER_REPO:-flipped0119/happyclaw-apple}"
  RUNNER_DIR="${HC_RUNNER_DIR:-$HOME/actions-runner-happyclaw-apple}"
  RUNNER_NAME="${HC_RUNNER_NAME:-flippedmini-hc-apple}"
  RUNNER_LABELS="${HC_RUNNER_LABELS:-hc-apple-mini}"
  LOG_FILE="${HC_RUNNER_LOG:-$HOME/Library/Logs/hc-apple-runner-ephemeral.log}"
  # Back-off between failed attempts: 30 s, doubling up to 15 min.
  BACKOFF_MIN=30
  BACKOFF_MAX=900
  # How long a stop waits for the runner to cancel its job before killing it. Keep the
  # LaunchAgent's ExitTimeOut above this.
  STOP_GRACE=45
  # Self-test only: stop after this many rounds.
  MAX_ROUNDS="${HC_RUNNER_MAX_ROUNDS:-0}"
  backoff=$BACKOFF_MIN
}

log() {
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
  if [ -f "$LOG_FILE" ] && [ "$(stat -f %z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$LOG_FILE" "$LOG_FILE.1"
  fi
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"
}

child=""
stop() {
  log "stopping"
  if [ -n "$child" ]; then
    # run.sh was started in its own process group (set -m), so SIGINT reaches run-helper.sh and
    # Runner.Listener, which cancels the current job and deregisters. Without the group, the
    # signal would hit only run.sh, and a backgrounded child of a non-interactive bash starts
    # with SIGINT ignored anyway.
    kill -INT -- "-$child" 2>/dev/null
    local waited=0
    while kill -0 "$child" 2>/dev/null && [ "$waited" -lt "$STOP_GRACE" ]; do
      sleep 1
      waited=$(( waited + 1 ))
    done
    if kill -0 "$child" 2>/dev/null; then
      log "runner did not stop within ${STOP_GRACE}s; terminating it"
      kill -TERM -- "-$child" 2>/dev/null
      sleep 5
      kill -KILL -- "-$child" 2>/dev/null
    fi
  fi
  exit 0
}

pause() {
  log "$1; retrying in ${backoff}s"
  ${HC_RUNNER_SLEEP:-sleep} "$backoff" & wait $!
  backoff=$(( backoff * 2 ))
  [ "$backoff" -le "$BACKOFF_MAX" ] || backoff=$BACKOFF_MAX
}

main_loop() {
  cd "$RUNNER_DIR" || { log "runner directory $RUNNER_DIR is missing"; return 1; }
  trap stop TERM INT
  local rounds=0 token rc started
  while [ "$MAX_ROUNDS" -eq 0 ] || [ "$rounds" -lt "$MAX_ROUNDS" ]; do
    rounds=$(( rounds + 1 ))
    # A fresh start: the previous job's checkout and temp files go, and so does any
    # registration left over from a run that was killed before GitHub removed it.
    rm -rf "$RUNNER_DIR/_work"
    rm -f .runner .credentials .credentials_rsaparams

    if ! token="$(gh api -X POST "repos/$REPO/actions/runners/registration-token" -q .token 2>>"$LOG_FILE")" \
      || [ -z "$token" ]; then
      pause "could not get a registration token"
      continue
    fi

    # --disableupdate: a self-updating ephemeral runner restarts mid-loop in ways that are hard to
    # follow; upgrade by replacing the runner files (README.md).
    if ! ACTIONS_RUNNER_INPUT_TOKEN="$token" ./config.sh --unattended --ephemeral --replace \
        --disableupdate --url "https://github.com/$REPO" --name "$RUNNER_NAME" \
        --labels "$RUNNER_LABELS" --work _work >>"$LOG_FILE" 2>&1; then
      unset token
      pause "registration failed"
      continue
    fi
    unset token
    log "registered; waiting for one job"

    started=$SECONDS
    set -m
    ./run.sh >>"$LOG_FILE" 2>&1 &
    child=$!
    set +m
    wait "$child"
    rc=$?
    child=""
    # run.sh exits 0 in both cases, so the exit code says nothing. An ephemeral runner removes
    # its own registration (.runner) once its job is done; if .runner is still there, it never
    # got a job (crash, revoked registration), which is what the back-off is for. A job that ends
    # quickly (rejected by job-started.sh, cancelled at once) is a finished job, not a failure.
    if [ -e .runner ]; then
      pause "runner exited ($rc) after $(( SECONDS - started ))s without taking a job"
    else
      log "runner exited ($rc) after its job ($(( SECONDS - started ))s)"
      backoff=$BACKOFF_MIN
    fi
  done
}

self_test() {
  local tmp failures=0
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }

  mkdir -p "$tmp/bin" "$tmp/runner"
  # gh: prints a token unless $tmp/gh-fail exists.
  cat > "$tmp/bin/gh" <<EOF
#!/bin/bash
[ -e "$tmp/gh-fail" ] && exit 1
echo secret-token-123
EOF
  # config.sh: records its arguments and environment token, writes .runner like the real one.
  cat > "$tmp/runner/config.sh" <<EOF
#!/bin/bash
echo "\$*" >> "$tmp/config-args"
echo "\${ACTIONS_RUNNER_INPUT_TOKEN:-}" >> "$tmp/config-token"
echo '{}' > .runner; echo '{}' > .credentials
EOF
  # run.sh: takes a job (removes .runner) unless $tmp/no-job exists; records leftovers it sees.
  cat > "$tmp/runner/run.sh" <<EOF
#!/bin/bash
[ -e _work/leftover ] && echo leftover >> "$tmp/seen"
mkdir -p _work && touch _work/leftover
[ -e "$tmp/no-job" ] || rm -f .runner .credentials
exit 0
EOF
  # sleep: records the requested back-off instead of waiting.
  cat > "$tmp/bin/fakesleep" <<EOF
#!/bin/bash
echo "\$1" >> "$tmp/sleeps"
EOF
  chmod +x "$tmp/bin/gh" "$tmp/runner/config.sh" "$tmp/runner/run.sh" "$tmp/bin/fakesleep"

  run() {
    rm -f "$tmp/sleeps" "$tmp/config-args" "$tmp/config-token" "$tmp/seen"
    env -i HOME="$tmp" HC_RUNNER_TEST_BIN="$tmp/bin" HC_RUNNER_DIR="$tmp/runner" \
      HC_RUNNER_LOG="$tmp/log" HC_RUNNER_SLEEP="$tmp/bin/fakesleep" HC_RUNNER_MAX_ROUNDS="$1" \
      bash "$SCRIPT_PATH" >/dev/null 2>&1
  }
  sleeps() { [ -e "$tmp/sleeps" ] && tr '\n' ' ' < "$tmp/sleeps" | sed 's/ $//'; }

  touch "$tmp/gh-fail"
  run 7
  check "token failures back off 30 s doubling up to 15 min" '[ "$(sleeps)" = "30 60 120 240 480 900 900" ]'
  rm -f "$tmp/gh-fail"

  run 3
  check "finished jobs, however short, do not back off" '[ -z "$(sleeps)" ]'
  check "the token reaches config.sh only through its environment" \
    '! grep -q secret-token "$tmp/config-args" && [ "$(grep -c secret-token-123 "$tmp/config-token")" -eq 3 ]'
  check "the runner registers as ephemeral without self-update" \
    'grep -q -- "--ephemeral" "$tmp/config-args" && grep -q -- "--disableupdate" "$tmp/config-args"'
  check "each job starts without the previous job's work directory" '[ ! -e "$tmp/seen" ]'

  touch "$tmp/no-job"
  run 3
  check "a runner that exits without taking a job backs off" '[ "$(sleeps)" = "30 60 120" ]'
  rm -f "$tmp/no-job"

  echo '{}' > "$tmp/runner/.credentials_rsaparams"
  touch "$tmp/gh-fail"
  run 1
  check "leftover registration files are removed before registering" \
    '[ ! -e "$tmp/runner/.runner" ] && [ ! -e "$tmp/runner/.credentials" ] && [ ! -e "$tmp/runner/.credentials_rsaparams" ]'
  rm -f "$tmp/gh-fail"

  # Stopping: SIGTERM to the loop reaches the runner's whole process group. Like run.sh, which
  # runs run-helper.sh and Runner.Listener in the foreground, the stub waits on a foreground child.
  cat > "$tmp/runner/run.sh" <<EOF
#!/bin/bash
trap 'echo got-int >> "$tmp/signals"; exit 0' INT
bash -c 'trap "echo grandchild-int >> \"$tmp/signals\"; exit 0" INT; while :; do sleep 0.1; done'
EOF
  rm -f "$tmp/signals"
  # Started under job control, as launchd starts it: a plain background job of this
  # non-interactive shell would begin with SIGINT ignored, and so would everything below it.
  set -m
  env -i HOME="$tmp" HC_RUNNER_TEST_BIN="$tmp/bin" HC_RUNNER_DIR="$tmp/runner" \
    HC_RUNNER_LOG="$tmp/log" HC_RUNNER_SLEEP="$tmp/bin/fakesleep" HC_RUNNER_MAX_ROUNDS=1 \
    bash "$SCRIPT_PATH" >/dev/null 2>&1 &
  local loop=$! i=0
  set +m
  while ! grep -q "waiting for one job" "$tmp/log" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  sleep 0.5
  kill -TERM "$loop"
  i=0
  while kill -0 "$loop" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  check "a stop exits promptly" '! kill -0 "$loop" 2>/dev/null'
  check "a stop delivers SIGINT to the runner" 'grep -q got-int "$tmp/signals" 2>/dev/null'
  check "a stop delivers SIGINT to the runner's children" 'grep -q grandchild-int "$tmp/signals" 2>/dev/null'
  kill -KILL "$loop" 2>/dev/null

  if [ "$failures" -ne 0 ]; then
    echo "ephemeral-runner.sh self-test: $failures failure(s)"
    return 1
  fi
  echo "ephemeral-runner.sh self-test passed"
}

SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit $?
fi
load_settings
main_loop
