#!/usr/bin/env bash
# Architecture guards for RFC-0001. Baseline values may only go down.
#   bash ci/check_architecture_guards.sh            check against ci/architecture-baseline.txt
#   bash ci/check_architecture_guards.sh --print    print current values in baseline format
#   bash ci/check_architecture_guards.sh --tighten  rewrite the baseline with current values (refuses to raise any value)
# Compatible with bash 3.2 (no associative arrays).
#
# state_bare_task: unowned `Task {` / `Task.detached {` statements under the HappyClawFeatures
# State directory (a line that starts with the task, optionally `_ = Task`; assigned or returned
# tasks are not counted, nor anything registered through `tasks.`). Account-scoped work belongs in
# `session.tasks.run`, which `end()` cancels; a bare task outlives the session. Grep approximation.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
BASELINE="ci/architecture-baseline.txt"
FILE_CAP=800
SRC_DIRS=(Packages/*/Sources Apps)

swift_sources() {
  find "${SRC_DIRS[@]}" -type f -name '*.swift' -not -path '*/Tests/*' 2>/dev/null | LC_ALL=C sort
}

count_token() {
  # count occurrences (not lines) of a fixed string in production sources
  swift_sources | tr '\n' '\0' | xargs -0 grep -oF -- "$1" 2>/dev/null | wc -l | tr -d ' '
}

current_values() {
  local appstore_lines
  appstore_lines="$(find Packages -type f -name 'AppStore*.swift' -path '*/Sources/*' -print0 | xargs -0 cat 2>/dev/null | wc -l | tr -d ' ')"
  echo "metric appstore_lines ${appstore_lines}"
  echo "metric is_demo_mode $(count_token 'isDemoMode')"
  echo "metric is_current_generation $(count_token 'isCurrentGeneration(')"
  local view_api
  view_api="$(find Packages/HappyClawFeatures/Sources -type f -name '*.swift' \( -path '*/Features/*' -o -path '*/Shell/*' \) -print0 \
    | xargs -0 grep -oF '.apiClient' 2>/dev/null | wc -l | tr -d ' ')"
  echo "metric view_api_client ${view_api}"
  local bare_tasks
  bare_tasks="$(find Packages/HappyClawFeatures/Sources/HappyClawFeatures/State -type f -name '*.swift' -print0 \
    | xargs -0 grep -hE '^[[:space:]]*(_[[:space:]]*=[[:space:]]*)?Task(\.detached)?[[:space:]]*(\([^)]*\))?[[:space:]]*\{' 2>/dev/null \
    | grep -vF 'tasks.' | wc -l | tr -d ' ')"
  echo "metric state_bare_task ${bare_tasks}"

  swift_sources | while IFS= read -r f; do
    n="$(wc -l < "$f" | tr -d ' ')"
    if [ "$n" -gt "$FILE_CAP" ]; then echo "file ${f} ${n}"; fi
  done
}

baseline_value() {
  # $1 = kind (metric|file), $2 = key
  awk -v k="$1" -v n="$2" '$1==k && $2==n {print $3; found=1} END {if(!found) print ""}' "$BASELINE"
}

mode="${1:-check}"
CURRENT="$(current_values)"

if [ "$mode" = "--print" ]; then
  echo "$CURRENT"
  exit 0
fi

[ -f "$BASELINE" ] || { echo "ERROR: missing $BASELINE" >&2; exit 1; }

fail=0
while read -r kind key value; do
  [ -n "$kind" ] || continue
  limit="$(baseline_value "$kind" "$key")"
  if [ -z "$limit" ]; then
    if [ "$kind" = "file" ]; then
      echo "ERROR: $key has $value lines (cap $FILE_CAP). Split it; new files must not exceed the cap." >&2
    else
      echo "ERROR: metric $key missing from $BASELINE" >&2
    fi
    fail=1
  elif [ "$value" -gt "$limit" ]; then
    echo "ERROR: $kind $key = $value, baseline $limit. This number may only go down (see ARCHITECTURE.md §5)." >&2
    fail=1
  fi
done <<< "$CURRENT"

if [ "$mode" = "--tighten" ]; then
  [ "$fail" -eq 0 ] || { echo "Refusing to tighten: current values exceed baseline." >&2; exit 1; }
  {
    echo "# Architecture baseline (RFC-0001). Values may only go down."
    echo "# Regenerate after shrinking: bash ci/check_architecture_guards.sh --tighten"
    echo "$CURRENT"
  } > "$BASELINE"
  echo "Baseline tightened."
  exit 0
fi

# Hard rules (no baseline)
if grep -rlE --include='*.swift' '^[[:space:]]*import[[:space:]]+SwiftUI' Packages/HappyClawKit/Sources Packages/HappyClawCore/Sources 2>/dev/null; then
  echo "ERROR: HappyClawKit / HappyClawCore must not import SwiftUI." >&2
  fail=1
fi

# Stale baseline entries for files that shrank under the cap or were removed: ask to tighten
stale="$(awk '$1=="file" {print $2}' "$BASELINE" | while IFS= read -r f; do
  if ! grep -q "^file ${f} " <<< "$CURRENT"; then echo "$f"; fi
done)"
if [ -n "$stale" ]; then
  echo "NOTE: these files are now under the cap or gone; run --tighten to drop them from the baseline:" >&2
  echo "$stale" >&2
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "Architecture guards passed."
