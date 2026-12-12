#!/bin/bash
# Heartbeat for the self-hosted Mac runner. Run every 30 s by a LaunchAgent on the Mac.
#
# Reads the status of the Mac's runner instances (HC_HEARTBEAT_RUNNERS, `name=dir` pairs) from
# the GitHub API with the Mac user's own `gh` login and checks that each local runner process is
# alive, then writes the repository variable HC_MINI_RUNNER as
# {"online":bool,"busy":bool,"ts":<unix seconds>,"free_gb":<int>,"idle":<int>,"slots":<int>,"sim_ready":bool}
# when the value changed or at least once a minute. online: at least one instance is online (and
# free disk >= HC_HEARTBEAT_MIN_FREE_GB and iOS 27 runtime is installed when
# HC_HEARTBEAT_REQUIRE_IOS_RUNTIME=1); busy: none of the online instances is idle; idle: how many
# are idle; slots: total online instances. An instance that is not registered (an ephemeral
# runner between two jobs, or an instance that does not exist) counts as offline.
# It reports offline while free disk space is below HC_HEARTBEAT_MIN_FREE_GB (default 12): a job
# started on a nearly full disk can fill it, and the runner process dies when the disk is full (a
# shared Mac's swap files can grow by tens of GB). `.github/workflows/pick-runner.yml` reads that
# variable, so the workflows need no
# token: the GitHub login never leaves the Mac.
#
# GitHub API use: one GET per run (120/h) plus at most one variable write per minute.
set -uo pipefail

REPO="${HC_HEARTBEAT_REPO:-flipped0119/happyclaw-apple}"
# The first instance's directory holds the heartbeat's state and lock.
RUNNER_DIR="${HC_HEARTBEAT_RUNNER_DIR:-$HOME/actions-runner-happyclaw-apple}"
RUNNERS="${HC_HEARTBEAT_RUNNERS:-${HC_HEARTBEAT_RUNNER_NAME:-flippedmini-hc-apple}=$RUNNER_DIR flippedmini-hc-apple-2=$HOME/actions-runner-happyclaw-apple-2}"
VARIABLE="${HC_HEARTBEAT_VARIABLE:-HC_MINI_RUNNER}"
STATE_FILE="${HC_HEARTBEAT_STATE:-$RUNNER_DIR/.heartbeat-state}"
LOG_FILE="${HC_HEARTBEAT_LOG:-$HOME/Library/Logs/hc-apple-runner-heartbeat.log}"
REFRESH_SECONDS="${HC_HEARTBEAT_REFRESH:-55}"
MIN_FREE_GB="${HC_HEARTBEAT_MIN_FREE_GB:-12}"
REQUIRE_IOS_RUNTIME="${HC_HEARTBEAT_REQUIRE_IOS_RUNTIME:-1}"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

log() {
  # Keep the log small: rotate once it passes 1 MB.
  if [ -f "$LOG_FILE" ] && [ "$(stat -f %z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$LOG_FILE" "$LOG_FILE.1"
  fi
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"
}

# Only one heartbeat at a time (a slow API call must not overlap the next run).
LOCK_DIR="$RUNNER_DIR/.heartbeat.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  if [ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
    rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rm -rf "$LOCK_DIR"' EXIT

api_body=""
api_ok=false
if api_body="$(gh api "repos/$REPO/actions/runners?per_page=100" 2>&1)" \
  && jq -e '.runners | type == "array"' <<< "$api_body" >/dev/null 2>&1; then
  api_ok=true
fi

any_alive=false
online_count=0
idle_count=0
api_status=""
for pair in $RUNNERS; do
  name="${pair%%=*}"
  dir="${pair#*=}"
  alive=false
  if pgrep -f "$dir/bin/Runner.Listener" >/dev/null 2>&1; then
    alive=true
    any_alive=true
  fi
  [ "$api_ok" = true ] || continue
  status="$(jq -r --arg n "$name" \
    '[.runners[]? | select(.name == $n)] | if length == 0 then "missing" else (.[0] | "\(.status) \(.busy)") end' \
    <<< "$api_body" 2>/dev/null || true)"
  api_status="${api_status:+$api_status, }$name:${status:-error}/local=$alive"
  case "$status" in
    "online true") [ "$alive" = true ] && online_count=$((online_count + 1)) ;;
    "online false")
      if [ "$alive" = true ]; then
        online_count=$((online_count + 1))
        idle_count=$((idle_count + 1))
      fi ;;
  esac
done

if [ "$api_ok" != true ] && [ "$any_alive" = true ]; then
  # API unavailable: report offline only when every local process is gone, otherwise write
  # nothing and let the variable go stale (the picker then falls back to GitHub-hosted).
  log "runner status unavailable from the API; not updating"
  exit 0
fi
online=false
busy=false
if [ "$online_count" -gt 0 ]; then
  online=true
  [ "$idle_count" -gt 0 ] || busy=true
fi

free_kb="$(df -Pk "$RUNNER_DIR" 2>/dev/null | awk 'NR==2 {print $4}')"
case "$free_kb" in ''|*[!0-9]*) free_kb=0 ;; esac
free_gb=$((free_kb / 1024 / 1024))
low_disk=false
if [ "$free_gb" -lt "$MIN_FREE_GB" ]; then
  low_disk=true
  online=false
fi

sim_ready=true
if [ "$REQUIRE_IOS_RUNTIME" = "1" ]; then
  dev_dir="${DEVELOPER_DIR:-}"
  if [ -z "$dev_dir" ]; then
    for candidate in /Applications/Xcode_27.2.app /Applications/Xcode-27.2.app /Applications/Xcode_27.1.app /Applications/Xcode-27.1.app /Applications/Xcode.app; do
      if [ -d "$candidate/Contents/Developer" ]; then
        dev_dir="$candidate/Contents/Developer"
        break
      fi
    done
  fi
  sim_tmp="$(mktemp)"
  sim_cmd=(xcrun simctl list runtimes -j)
  if [ -n "$dev_dir" ]; then
    sim_cmd=(env "DEVELOPER_DIR=$dev_dir" "${sim_cmd[@]}")
  fi
  "${sim_cmd[@]}" >"$sim_tmp" 2>/dev/null &
  sim_pid=$!
  sim_ticks=150
  while [ "$sim_ticks" -gt 0 ] && kill -0 "$sim_pid" 2>/dev/null; do
    sleep 0.1
    sim_ticks=$((sim_ticks - 1))
  done
  if kill -0 "$sim_pid" 2>/dev/null; then
    kill -9 "$sim_pid" 2>/dev/null || true
    wait "$sim_pid" 2>/dev/null || true
    sim_ready=false
    online=false
    log "simctl list runtimes timed out after 15s"
  else
    wait "$sim_pid" 2>/dev/null || true
    if ! jq -e '[.runtimes[]? | select(.isAvailable == true and .platform == "iOS" and ((.version // "") | startswith("27.")))] | length > 0' "$sim_tmp" >/dev/null 2>&1; then
      sim_ready=false
      online=false
    fi
  fi
  rm -f "$sim_tmp"
fi

now="$(date +%s)"
prev_online="" prev_busy="" prev_ts=0 prev_idle="" prev_slots="" prev_sim=""
if [ -f "$STATE_FILE" ]; then
  read -r prev_online prev_busy prev_ts prev_idle prev_slots prev_sim < "$STATE_FILE" || true
fi
case "$prev_ts" in ''|*[!0-9]*) prev_ts=0 ;; esac

if [ "$online" = "$prev_online" ] && [ "$busy" = "$prev_busy" ] \
  && [ "$idle_count" = "$prev_idle" ] && [ "$online_count" = "$prev_slots" ] \
  && [ "$sim_ready" = "$prev_sim" ] \
  && [ $((now - prev_ts)) -lt "$REFRESH_SECONDS" ]; then
  exit 0
fi

value="{\"online\":$online,\"busy\":$busy,\"ts\":$now,\"free_gb\":$free_gb,\"idle\":$idle_count,\"slots\":$online_count,\"sim_ready\":$sim_ready}"
if gh variable set "$VARIABLE" --repo "$REPO" --body "$value" >/dev/null 2>&1; then
  printf '%s %s %s %s %s %s\n' "$online" "$busy" "$now" "$idle_count" "$online_count" "$sim_ready" > "$STATE_FILE"
  if [ "$online" != "$prev_online" ] || [ "$busy" != "$prev_busy" ] || [ "$sim_ready" != "$prev_sim" ]; then
    log "online=$online busy=$busy idle=$idle_count slots=$online_count sim_ready=$sim_ready (${api_status:-api error} free_gb=$free_gb low_disk=$low_disk)"
  fi
else
  log "failed to write $VARIABLE"
fi
exit 0
