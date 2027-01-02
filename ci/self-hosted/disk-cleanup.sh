#!/bin/bash
# Disk housekeeping for the self-hosted Mac runner.
#
#   disk-cleanup.sh             prune, then clear caches if free space is still low
#   disk-cleanup.sh --report    only print what uses the space (no deletion)
#   disk-cleanup.sh --self-test run against a throwaway directory tree and check the behaviour
#
# Called by job-completed.sh after every job (for the runner instance that ran it, HC_RUNNER_DIR)
# and by a daily LaunchAgent (without HC_RUNNER_DIR: once per instance found, each skipped while
# that instance runs a job). One instance's run never touches another instance's directory, so a
# concurrent job keeps its build cache. It only deletes things that can be rebuilt, and only in
# places owned by CI or by Xcode's caches:
#   - test result bundles in <runner>/DerivedData (archived first when HC_CI_ARCHIVE_DIR is set)
#   - simulators whose runtime is no longer installed (`simctl delete unavailable`)
#   - daily run, only while no runner instance runs a job: CI simulators that are not booted
#     (hc-ci-* devices a job left behind, the retired ci-iphone / ci-ipad devices) and not-booted
#     clones in the XCTest device set (ci-sims.sh purge-idle); free space before and after goes
#     to the log
#   - runner diagnostic logs older than 14 days
#   - Xcode DerivedData folders of this project not touched for HC_CLEANUP_STALE_DAYS days
#   - when free space is still below HC_CLEANUP_MIN_FREE_GB: the whole <runner>/DerivedData
# Other simulators (including ones you use by hand) are never deleted or erased; the report
# lists the largest ones so you can decide.
#
# The job-completed hook's output lands in the job log, which is public for this repository:
# details with paths go only to the log file, standard output gets a one-line summary without
# paths.
set -uo pipefail
# HC_CLEANUP_TEST_BIN: self-test only, a directory of stub commands.
export PATH="${HC_CLEANUP_TEST_BIN:+$HC_CLEANUP_TEST_BIN:}/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

load_settings() {
  # Machine-specific settings (archive location, thresholds) live next to the installed script,
  # outside the repository: cleanup.env with plain VAR=value lines.
  local config
  config="${HC_CLEANUP_CONFIG:-$(cd "$(dirname "$0")" && pwd)/cleanup.env}"
  # shellcheck source=/dev/null
  [ -f "$config" ] && . "$config"

  RUNNER_DIR="${HC_RUNNER_DIR:-$HOME/actions-runner-happyclaw-apple}"
  CI_DERIVED="$RUNNER_DIR/DerivedData"
  XCODE_DERIVED="$HOME/Library/Developer/Xcode/DerivedData"
  MIN_FREE_GB="${HC_CLEANUP_MIN_FREE_GB:-18}"
  STALE_DAYS="${HC_CLEANUP_STALE_DAYS:-3}"
  ARCHIVE_DIR="${HC_CI_ARCHIVE_DIR:-}"
  ARCHIVE_DAYS="${HC_CI_ARCHIVE_DAYS:-14}"
  LOG_FILE="${HC_CLEANUP_LOG:-$HOME/Library/Logs/hc-apple-runner-cleanup.log}"
  LOCK_DIR="$RUNNER_DIR/.cleanup.lock"
  LOCK_MAX_AGE_MIN=180
  ARCHIVE_STATUS="off"
  # Values from cleanup.env must be whole numbers; anything else falls back to the default
  # rather than turning a threshold comparison into an error (or into "always clear").
  is_uint "$MIN_FREE_GB" || MIN_FREE_GB=18
  is_uint "$STALE_DAYS" || STALE_DAYS=3
  is_uint "$ARCHIVE_DAYS" || ARCHIVE_DAYS=14
}

is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

# Log file only: these lines carry machine paths.
log() {
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
  if [ -f "$LOG_FILE" ] && [ "$(stat -f %z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$LOG_FILE" "$LOG_FILE.1"
  fi
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"
}

free_gb() {
  if [ -n "${HC_CLEANUP_TEST_FREE_GB:-}" ]; then
    # Self-test only: a file holding the free space to report.
    local v; v="$(cat "$HC_CLEANUP_TEST_FREE_GB")"
    is_uint "$v" && echo "$v"
    return 0
  fi
  # Prints nothing when the free space cannot be read: callers must not treat that as "full"
  # and clear the build cache.
  local gb
  gb="$(df -g "$HOME" 2>/dev/null | awk 'NR==2 {print $4}')"
  is_uint "$gb" && echo "$gb"
}

# Runs a command but gives up after N seconds without waiting for it: a process stuck on a hung
# NFS mount can sit in uninterruptible sleep, where even SIGKILL only takes effect once the mount
# answers, and `wait` would block the runner's hook with it.
with_timeout() {
  local secs="$1"; shift
  "$@" &
  local pid=$! ticks=$(( secs * 10 ))
  while [ "$ticks" -gt 0 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid"
      return
    fi
    sleep 0.1
    ticks=$(( ticks - 1 ))
  done
  kill -9 "$pid" 2>/dev/null
  disown "$pid" 2>/dev/null
  return 124
}

job_running() {
  [ -z "${HC_CLEANUP_FROM_HOOK:-}" ] && pgrep -f "$RUNNER_DIR/bin/Runner.Worker" >/dev/null 2>&1
}

# Returns 0 with the lock held. A lock whose owner is gone (killed before its EXIT trap ran) or
# that is older than LOCK_MAX_AGE_MIN is taken over.
take_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ > "$LOCK_DIR/pid"
    return 0
  fi
  local owner
  owner="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null \
    && [ -z "$(find "$LOCK_DIR" -maxdepth 0 -mmin +"$LOCK_MAX_AGE_MIN" 2>/dev/null)" ]; then
    log "another cleanup (pid $owner) is running; skipping"
    return 1
  fi
  log "taking over a stale lock (pid ${owner:-none})"
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" 2>/dev/null || return 1
  echo $$ > "$LOCK_DIR/pid"
}

# The archive goes into a subdirectory of HC_CI_ARCHIVE_DIR that only this script writes, and
# retention only removes date-named directories inside it.
archive_root() {
  case "${ARCHIVE_DIR%/}" in
    ''|/|"${HOME%/}"|/Volumes|/Users) return 1 ;;
  esac
  echo "${ARCHIVE_DIR%/}/hc-apple-ci"
}

archive_results() {
  local bundles
  bundles="$(find "$CI_DERIVED" -maxdepth 4 -path '*/Logs/Test/*.xcresult' -type d 2>/dev/null)"
  [ -n "$bundles" ] || return 0
  local root="" dest=""
  if [ -n "$ARCHIVE_DIR" ]; then
    if ! root="$(archive_root)"; then
      log "refusing to archive into $ARCHIVE_DIR (too broad); set HC_CI_ARCHIVE_DIR to a dedicated directory"
      ARCHIVE_STATUS="refused"
      root=""
    else
      dest="$root/$(date +%Y-%m-%d)/${GITHUB_RUN_ID:-manual}-${GITHUB_JOB:-job}-$$"
      # Processes started by launchd need macOS permission for network volumes (Privacy & Security
      # > Files and Folders, or Full Disk Access for the runner's shell); without it mkdir fails.
      if ! with_timeout 10 mkdir -p "$dest" 2>>"$LOG_FILE"; then
        log "cannot write to $root; test results are deleted without an archive"
        ARCHIVE_STATUS="unavailable"
        dest=""
      else
        ARCHIVE_STATUS="ok"
      fi
    fi
  fi
  while IFS= read -r bundle; do
    if job_running; then
      log "a job started; leaving the remaining result bundles"
      return 0
    fi
    if [ -n "$dest" ]; then
      # One tar file per bundle: NFS is slow at creating many small files.
      local name; name="$(basename "$(dirname "$(dirname "$(dirname "$bundle")")")")-$(basename "$bundle").tar.gz"
      if with_timeout 300 tar -czf "$dest/$name" -C "$(dirname "$bundle")" "$(basename "$bundle")"; then
        log "archived $(basename "$bundle")"
      else
        # A full, hung or revoked share fails every later bundle the same way (a hung one after
        # another 300 s each): stop archiving and only delete the rest.
        log "archive failed for $(basename "$bundle"); deleting the remaining bundles without an archive"
        ARCHIVE_STATUS="partial"
        with_timeout 10 rm -f "$dest/$name"
        dest=""
      fi
    fi
    rm -rf "$bundle"
  done <<< "$bundles"
  if [ -n "$root" ] && { [ "$ARCHIVE_STATUS" = "ok" ] || [ "$ARCHIVE_STATUS" = "partial" ]; }; then
    with_timeout 60 find "$root" -mindepth 1 -maxdepth 1 -type d \
      -name '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' -mtime +"$ARCHIVE_DAYS" \
      -exec rm -rf {} + 2>/dev/null || true
  fi
}

report() {
  echo "Free: $(free_gb) GB (cleanup threshold ${MIN_FREE_GB} GB)"
  du -sh "$CI_DERIVED" "$XCODE_DERIVED" "$HOME/Library/Developer/CoreSimulator/Devices" 2>/dev/null
  echo "Largest simulators (name, runtime, size):"
  xcrun simctl list devices -j 2>/dev/null | /usr/bin/python3 -c '
import json, os, subprocess, sys
base = os.path.expanduser("~/Library/Developer/CoreSimulator/Devices")
rows = []
for runtime, devs in json.load(sys.stdin).get("devices", {}).items():
    for d in devs:
        path = os.path.join(base, d["udid"])
        if not os.path.isdir(path):
            continue
        out = subprocess.run(["du", "-sk", path], capture_output=True, text=True).stdout
        kb = int((out.split() or ["0"])[0])
        rows.append((kb, d["name"], runtime.rsplit(".", 1)[-1], d["udid"]))
for kb, name, rt, udid in sorted(rows, reverse=True)[:10]:
    print(f"  {kb/1048576:5.1f} GB  {name}  {rt}  {udid}")
'
}

cleanup() {
  # Everything below writes errors to the log file only: the hook's output is public, and a
  # failing tar or rm names NAS and home paths on standard error. That includes bash's own
  # "Killed" notices for commands with_timeout gives up on.
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
  exec 2>>"$LOG_FILE"
  # The daily run must not delete caches under a job that is still running. The job-completed
  # hook sets HC_CLEANUP_FROM_HOOK=1: it runs inside the finishing job, after its steps.
  if job_running; then
    log "a job is running; skipping"
    return 0
  fi
  take_lock || return 0
  trap 'rm -rf "$LOCK_DIR"' EXIT

  local before after cleared="no"
  before="$(free_gb)"
  archive_results
  if [ -z "${HC_CLEANUP_SKIP_SIMCTL:-}" ]; then
    xcrun simctl delete unavailable >/dev/null 2>&1 || true
  fi
  find "$RUNNER_DIR/_diag" -type f -mtime +14 -delete 2>/dev/null || true
  find "$XCODE_DERIVED" -mindepth 1 -maxdepth 1 -type d -name 'HappyClaw-*' -mtime +"$STALE_DAYS" \
    -exec rm -rf {} + 2>/dev/null || true

  local free_now; free_now="$(free_gb)"
  if [ -z "$free_now" ]; then
    log "cannot read free space; skipping the threshold cleanup"
  elif [ "$free_now" -lt "$MIN_FREE_GB" ]; then
    if job_running; then
      log "free space below ${MIN_FREE_GB} GB, but a job started; keeping $CI_DERIVED"
    else
      log "free space below ${MIN_FREE_GB} GB, clearing $CI_DERIVED"
      rm -rf "$CI_DERIVED"
      cleared="yes"
    fi
  fi
  after="$(free_gb)"
  before="${before:-?}"; after="${after:-?}"
  log "cleanup done: ${before} GB -> ${after} GB free"
  if is_uint "$after" && [ "$after" -lt "$MIN_FREE_GB" ] && [ -z "${HC_CLEANUP_SKIP_SIMCTL:-}" ]; then
    log "still below ${MIN_FREE_GB} GB; largest users:"
    report >> "$LOG_FILE" 2>&1
  fi
  # The only line on standard output: no paths.
  echo "disk cleanup: ${before} GB -> ${after} GB free; build cache cleared: ${cleared}; archive: ${ARCHIVE_STATUS}"
}

self_test() {
  local tmp failures=0
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }

  setup_tree() {
    rm -rf "$tmp/home" "$tmp/archive" "$tmp/free"
    mkdir -p "$tmp/home/runner/DerivedData/ios-sim/Logs/Test/ci-run-1.xcresult" "$tmp/archive/hc-apple-ci"
    echo data > "$tmp/home/runner/DerivedData/ios-sim/Logs/Test/ci-run-1.xcresult/Info.plist"
    mkdir -p "$tmp/home/runner/DerivedData/ios-sim/Build"
    mkdir -p "$tmp/home/runner/DerivedData/CompilationCache.noindex"
    echo cas-entry > "$tmp/home/runner/DerivedData/CompilationCache.noindex/cas.db"
    # Old date directory from this script, and an unrelated old directory in the same share.
    mkdir -p "$tmp/archive/hc-apple-ci/2000-01-01" "$tmp/archive/hc-apple-ci/keep-me" "$tmp/archive/other"
    touch -t 200001010000 "$tmp/archive/hc-apple-ci/2000-01-01" "$tmp/archive/hc-apple-ci/keep-me" "$tmp/archive/other"
    echo 50 > "$tmp/free"
  }
  run() {
    env -i PATH="$PATH" HOME="$tmp/home" HC_RUNNER_DIR="$tmp/home/runner" \
      HC_CI_ARCHIVE_DIR="$1" HC_CLEANUP_LOG="$tmp/home/cleanup.log" \
      HC_CLEANUP_CONFIG="${HC_CLEANUP_CONFIG_OVERRIDE:-/nonexistent}" \
      HC_CLEANUP_TEST_BIN="${HC_CLEANUP_TEST_BIN:-}" \
      HC_CLEANUP_TEST_FREE_GB="$tmp/free" HC_CLEANUP_SKIP_SIMCTL=1 HC_CLEANUP_FROM_HOOK=1 \
      GITHUB_RUN_ID=42 GITHUB_JOB=ios bash "$SCRIPT_PATH"
  }

  setup_tree
  local out
  out="$(run "$tmp/archive")"
  check "archives each result bundle as one tar file" \
    '[ -n "$(find "$tmp/archive/hc-apple-ci" -name "ios-sim-ci-run-1.xcresult.tar.gz")" ]'
  check "deletes the bundle after archiving" '[ ! -e "$tmp/home/runner/DerivedData/ios-sim/Logs/Test/ci-run-1.xcresult" ]'
  check "retention removes old date directories" '[ ! -e "$tmp/archive/hc-apple-ci/2000-01-01" ]'
  check "retention keeps other directories" '[ -d "$tmp/archive/hc-apple-ci/keep-me" ] && [ -d "$tmp/archive/other" ]'
  check "keeps the build cache above the threshold" '[ -d "$tmp/home/runner/DerivedData/ios-sim/Build" ]'
  check "preserves CompilationCache.noindex above the threshold" '[ -f "$tmp/home/runner/DerivedData/CompilationCache.noindex/cas.db" ]'
  check "standard output has no paths" '! printf "%s" "$out" | grep -q "/"'
  check "standard output reports the archive" 'printf "%s" "$out" | grep -q "archive: ok"'
  check "lock is released" '[ ! -e "$tmp/home/runner/.cleanup.lock" ]'

  setup_tree
  echo 5 > "$tmp/free"
  out="$(run "")"
  check "clears the build cache below the threshold" '[ ! -e "$tmp/home/runner/DerivedData" ]'
  check "reclaims CompilationCache.noindex only when DerivedData is cleared below threshold" '[ ! -e "$tmp/home/runner/DerivedData/CompilationCache.noindex" ]'
  check "without an archive directory the archive is off" 'printf "%s" "$out" | grep -q "archive: off"'

  setup_tree
  out="$(run "$tmp/home")"
  check "refuses to archive into the home directory" 'printf "%s" "$out" | grep -q "archive: refused"'
  check "still deletes the bundle when refusing" '[ ! -e "$tmp/home/runner/DerivedData/ios-sim/Logs/Test/ci-run-1.xcresult" ]'

  setup_tree
  mkdir -p "$tmp/home/runner/.cleanup.lock"
  echo 999999 > "$tmp/home/runner/.cleanup.lock/pid"
  out="$(run "")"
  check "takes over a lock whose owner is gone" 'printf "%s" "$out" | grep -q "disk cleanup:"'

  setup_tree
  mkdir -p "$tmp/home/runner/.cleanup.lock"
  echo $$ > "$tmp/home/runner/.cleanup.lock/pid"
  out="$(run "")"
  check "skips while a live process holds the lock" '[ -z "$out" ] && grep -q "is running; skipping" "$tmp/home/cleanup.log"'
  rm -rf "$tmp/home/runner/.cleanup.lock"

  setup_tree
  mkdir -p "$tmp/home/runner/DerivedData/ios-sim/Logs/Test/ci-run-2.xcresult"
  # The archive target exists as a plain file: mkdir under it fails.
  rm -rf "$tmp/archive"; echo not-a-dir > "$tmp/archive"
  local err
  out="$(run "$tmp/archive" 2>"$tmp/stderr")"; err="$(cat "$tmp/stderr")"
  check "an unwritable archive target reports unavailable" 'printf "%s" "$out" | grep -q "archive: unavailable"'
  check "nothing with a path reaches stdout or stderr on archive failure" \
    '! printf "%s%s" "$out" "$err" | grep -q "/"'
  check "bundles are still deleted when the archive is unavailable" \
    '[ -z "$(find "$tmp/home/runner/DerivedData" -name "*.xcresult")" ]'
  rm -f "$tmp/archive"

  setup_tree
  mkdir -p "$tmp/home/runner/DerivedData/ios-sim/Logs/Test/ci-run-2.xcresult"
  # A tar that always fails: the first bundle fails, the second is not attempted.
  mkdir -p "$tmp/fakebin"
  printf '#!/bin/bash\necho call >> "%s"\nexit 1\n' "$tmp/tar-calls" > "$tmp/fakebin/tar"
  chmod +x "$tmp/fakebin/tar"; rm -f "$tmp/tar-calls"
  out="$(HC_CLEANUP_TEST_BIN="$tmp/fakebin" run "$tmp/archive" 2>"$tmp/stderr")"; err="$(cat "$tmp/stderr")"
  check "stops archiving after the first failure" '[ "$(wc -l < "$tmp/tar-calls")" -eq 1 ]'
  check "a failed archive reports partial" 'printf "%s" "$out" | grep -q "archive: partial"'
  check "all bundles are deleted after a failed archive" \
    '[ -z "$(find "$tmp/home/runner/DerivedData" -name "*.xcresult")" ]'
  check "a failed archive leaves no paths on stderr" '! printf "%s" "$err" | grep -q "/"'

  setup_tree
  echo "unknown" > "$tmp/free"
  out="$(run "")"
  check "unreadable free space never clears the build cache" '[ -d "$tmp/home/runner/DerivedData/ios-sim/Build" ]'
  check "unreadable free space is reported, not guessed" 'printf "%s" "$out" | grep -q "? GB -> ? GB"'

  setup_tree
  echo 5 > "$tmp/free"
  printf 'HC_CLEANUP_MIN_FREE_GB=lots\n' > "$tmp/bad.env"
  out="$(HC_CLEANUP_CONFIG_OVERRIDE="$tmp/bad.env" run "")"
  check "a non-numeric threshold falls back to the default" \
    'printf "%s" "$out" | grep -q "build cache cleared: yes"'

  # Daily run: each runner instance is cleaned in turn; the hook only cleans its own instance.
  rm -rf "$tmp/multi"
  mkdir -p "$tmp/multi/actions-runner-happyclaw-apple/bin" "$tmp/multi/actions-runner-happyclaw-apple/DerivedData/ios-sim" \
    "$tmp/multi/actions-runner-happyclaw-apple-2/bin" "$tmp/multi/actions-runner-happyclaw-apple-2/DerivedData/ios-sim"
  echo 5 > "$tmp/free"
  env -i PATH="$PATH" HOME="$tmp/multi" HC_SIMS_STORE_ROOT="$tmp/sim-store" HC_CLEANUP_LOG="$tmp/multi.log" HC_CLEANUP_CONFIG=/nonexistent \
    HC_CLEANUP_TEST_FREE_GB="$tmp/free" HC_CLEANUP_SKIP_SIMCTL=1 bash "$SCRIPT_PATH" >/dev/null
  check "the daily run cleans every runner instance" \
    '[ ! -e "$tmp/multi/actions-runner-happyclaw-apple/DerivedData" ] && [ ! -e "$tmp/multi/actions-runner-happyclaw-apple-2/DerivedData" ]'
  mkdir -p "$tmp/multi/actions-runner-happyclaw-apple/DerivedData/ios-sim" "$tmp/multi/actions-runner-happyclaw-apple-2/DerivedData/ios-sim"
  env -i PATH="$PATH" HOME="$tmp/multi" HC_SIMS_STORE_ROOT="$tmp/sim-store" HC_RUNNER_DIR="$tmp/multi/actions-runner-happyclaw-apple-2" HC_CLEANUP_LOG="$tmp/multi.log" \
    HC_CLEANUP_CONFIG=/nonexistent HC_CLEANUP_TEST_FREE_GB="$tmp/free" HC_CLEANUP_SKIP_SIMCTL=1 HC_CLEANUP_FROM_HOOK=1 \
    bash "$SCRIPT_PATH" >/dev/null
  check "the hook leaves the other instance's build cache alone" \
    '[ -d "$tmp/multi/actions-runner-happyclaw-apple/DerivedData/ios-sim" ] && [ ! -e "$tmp/multi/actions-runner-happyclaw-apple-2/DerivedData" ]'

  # The daily run deletes idle CI simulators through ci-sims.sh; the hook does not.
  mkdir -p "$tmp/simbin"
  {
    echo '#!/bin/bash'
    echo "echo \"\$*\" >> '$tmp/sim-calls'"
    echo 'if [ "$*" = "simctl list devices -j" ]; then'
    echo "  echo '{\"devices\":{\"r\":[{\"name\":\"hc-ci-1-9-1-iphone\",\"udid\":\"CCCC0001-0000-0000-0000-000000000001\",\"state\":\"Shutdown\"},{\"name\":\"Mine\",\"udid\":\"CCCC0002-0000-0000-0000-000000000002\",\"state\":\"Shutdown\"}]}}'"
    echo 'fi'
    echo 'exit 0'
  } > "$tmp/simbin/xcrun"
  chmod +x "$tmp/simbin/xcrun"; rm -f "$tmp/sim-calls"
  env -i PATH="$PATH" HOME="$tmp/multi" HC_SIMS_STORE_ROOT="$tmp/sim-store" HC_CLEANUP_LOG="$tmp/multi.log" HC_CLEANUP_CONFIG=/nonexistent \
    HC_CLEANUP_TEST_FREE_GB="$tmp/free" HC_CLEANUP_TEST_BIN="$tmp/simbin" bash "$SCRIPT_PATH" >/dev/null
  check "the daily run deletes idle CI simulators only" \
    'grep -q "^simctl delete CCCC0001" "$tmp/sim-calls" && ! grep -q "CCCC0002" "$tmp/sim-calls"'
  check "the daily run logs free space around the simulator purge" \
    'grep -q "ci simulators: deleted 1 idle, 0 test clones, 0 orphaned launchd directories; free space 5 GB -> 5 GB" "$tmp/multi.log"'
  rm -f "$tmp/sim-calls"
  env -i PATH="$PATH" HOME="$tmp/multi" HC_SIMS_STORE_ROOT="$tmp/sim-store" HC_RUNNER_DIR="$tmp/multi/actions-runner-happyclaw-apple" \
    HC_CLEANUP_LOG="$tmp/multi.log" HC_CLEANUP_CONFIG=/nonexistent HC_CLEANUP_TEST_FREE_GB="$tmp/free" \
    HC_CLEANUP_TEST_BIN="$tmp/simbin" HC_CLEANUP_FROM_HOOK=1 bash "$SCRIPT_PATH" >/dev/null
  check "the hook never purges idle simulators" '! grep -q "^simctl delete CCCC" "$tmp/sim-calls" 2>/dev/null'

  local start=$SECONDS
  with_timeout 1 sleep 30
  local rc=$?
  check "with_timeout gives up without waiting" '[ "$rc" -eq 124 ] && [ $((SECONDS - start)) -le 3 ]'

  if [ "$failures" -ne 0 ]; then
    echo "disk-cleanup.sh self-test: $failures failure(s)"
    return 1
  fi
  echo "disk-cleanup.sh self-test passed"
}

# Simulators are shared by all runner instances: a job of any instance may be between creating
# and booting its device, so this only runs while no instance runs a job.
purge_idle_simulators() {
  [ -z "${HC_CLEANUP_SKIP_SIMCTL:-}" ] || return 0
  local sims; sims="$(dirname "$SCRIPT_PATH")/ci-sims.sh"
  [ -f "$sims" ] || return 0
  RUNNER_DIR="$HOME/actions-runner-happyclaw-apple"
  load_settings
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
  exec 2>>"$LOG_FILE"
  if pgrep -f "${HOME%/}/actions-runner-happyclaw-apple[^/]*/bin/Runner.Worker" >/dev/null 2>&1; then
    log "a job is running; skipping the simulator purge"
    return 0
  fi
  local before after result
  before="$(free_gb)"
  result="$(/bin/bash "$sims" purge-idle)"
  after="$(free_gb)"
  # Simulator clones share blocks (APFS clones), so `du` double-counts them: free space is the
  # number that matters.
  log "$result; free space ${before:-?} GB -> ${after:-?} GB"
}

SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
case "${1:-}" in
  --self-test)
    self_test
    exit $?
    ;;
  --report)
    load_settings
    report
    exit 0
    ;;
esac
if [ -z "${HC_RUNNER_DIR:-}" ] && [ -z "${HC_CLEANUP_FROM_HOOK:-}" ]; then
  # Daily run: every runner instance, each in its own process (own lock, own job check).
  for dir in "$HOME/actions-runner-happyclaw-apple" "$HOME"/actions-runner-happyclaw-apple-[0-9]*; do
    [ -d "$dir/bin" ] || continue
    HC_RUNNER_DIR="$dir" /bin/bash "$SCRIPT_PATH"
  done
  purge_idle_simulators
  exit 0
fi
load_settings
cleanup
exit 0
