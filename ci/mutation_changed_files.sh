#!/usr/bin/env bash
# Mutation testing for the Swift files a pull request changes (Muter, SwiftPM packages only).
#
# Scope: Packages/<package>/Sources/**/*.swift added or modified since the merge base with
# <base-ref>, in packages that have unit tests. Files that import a UI framework (SwiftUI, UIKit,
# AppKit, WidgetKit, ActivityKit, WatchKit), generated files and tests are skipped
# (ci/mutation_report.rb select). Each package runs `swift test` once per mutant, in parallel
# workers, on copies of the package: Muter writes Packages/<package>_mutated, one
# <package>_mutated_worker<n> per extra worker and <package>_muter_logs next to it. The script
# removes them afterwards.
#
# Usage:
#   bash ci/mutation_changed_files.sh [base-ref]      # default origin/main
#   bash ci/mutation_changed_files.sh --self-test
#
# Environment:
#   MUTER             path to a Muter 17 binary; downloaded (pinned, checksum-verified) when unset
#   MUTATION_OUT      directory for the JSON reports and summary.md (default: a temp directory)
#   MUTATION_WORKERS  parallel `swift test` runs per package (default 4)
#
# Exit status: 0 when Muter ran (or nothing was in scope), whatever the score. There is no
# threshold yet; the job that calls this is not a required check.

set -euo pipefail

MUTER_VERSION=17
MUTER_SHA256=77d8fd147fadb25d838e8673cfc78747bf6f17c1b73727197b77c20e3ab54210
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

write_conf() {
  local workers="${MUTATION_WORKERS:-4}"
  case "$workers" in ''|0|*[!0-9]*) workers=4 ;; esac
  cat > "$1/muter.conf.yml" <<YAML
executable: swift
arguments:
- test
exclude:
- Package.swift
- Tests/
excludeCalls: []
mutationTestWorkers: ${workers}
YAML
}

# Muter's --files-to-mutate takes one value per flag: `--files-to-mutate a b` is rejected
# ("Unexpected argument 'b'"), so the flag is repeated for every file.
files_to_mutate_args() {
  FILE_ARGS=()
  local f
  for f in "$@"; do FILE_ARGS+=(--files-to-mutate "$f"); done
}

if [ "${1:-}" = "--self-test" ]; then
  ruby "$ROOT/ci/mutation_report.rb" --self-test
  conf="$(mktemp -d)"
  trap 'rm -rf "$conf"' EXIT
  MUTATION_WORKERS=3 write_conf "$conf"
  ruby -ryaml -e 'c = YAML.load_file(ARGV[0])
    ok = c["executable"] == "swift" && c["arguments"] == ["test"] &&
      c["exclude"] == ["Package.swift", "Tests/"] && c["mutationTestWorkers"] == 3
    abort "unexpected muter.conf.yml: #{c.inspect}" unless ok' "$conf/muter.conf.yml"
  files_to_mutate_args "Sources/A/One.swift" "Sources/A/Two Words.swift"
  expected=(--files-to-mutate "Sources/A/One.swift" --files-to-mutate "Sources/A/Two Words.swift")
  if [ "${#FILE_ARGS[@]}" -ne "${#expected[@]}" ] || [ "$(printf '%s\n' "${FILE_ARGS[@]}")" != "$(printf '%s\n' "${expected[@]}")" ]; then
    echo "unexpected Muter file arguments: ${FILE_ARGS[*]}" >&2
    exit 1
  fi
  echo "mutation_changed_files self-test: passed"
  exit 0
fi

BASE="${1:-origin/main}"
OUT="${MUTATION_OUT:-$(mktemp -d)}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

cd "$ROOT"
selection="$(ruby ci/mutation_report.rb select "$BASE")"
if [ -z "$selection" ]; then
  printf '## Mutation tests (changed files)\n\nNo changed Swift source in scope (non-UI files under Packages/*/Sources).\n' | tee "$OUT/summary.md"
  exit 0
fi

if [ -z "${MUTER:-}" ]; then
  dl="$(mktemp -d)"
  curl -fsSL --retry 3 -o "$dl/muter.tar.gz" \
    "https://github.com/muter-mutation-testing/muter/releases/download/${MUTER_VERSION}/muter-${MUTER_VERSION}-macos-universal.tar.gz"
  echo "${MUTER_SHA256}  $dl/muter.tar.gz" | shasum -a 256 -c -
  tar -xzf "$dl/muter.tar.gz" -C "$dl"
  MUTER="$(find "$dl" -type f -name muter -perm -u+x -print -quit)"
  test -n "$MUTER"
fi
"$MUTER" --version

reports=()
for package in $(printf '%s\n' "$selection" | cut -f1 | sort -u); do
  pkg_dir="Packages/$package"
  files=()
  while IFS=$'\t' read -r p f; do
    if [ "$p" = "$package" ]; then files+=("$f"); fi
  done <<< "$selection"
  echo "::group::Muter: $package (${#files[@]} file(s))"
  printf '  %s\n' "${files[@]}"
  rm -rf "${pkg_dir}"_mutated "${pkg_dir}"_mutated_worker* "${pkg_dir}_muter_logs"
  had_conf=0
  if [ -f "$pkg_dir/muter.conf.yml" ]; then had_conf=1; else write_conf "$pkg_dir"; fi
  start=$(date +%s)
  status=0
  files_to_mutate_args "${files[@]}"
  (cd "$pkg_dir" && "$MUTER" run --skip-update-check --format json -o "$OUT/$package.json" \
      "${FILE_ARGS[@]}") || status=$?
  echo "Muter exit $status after $(( $(date +%s) - start ))s"
  if [ "$had_conf" = 0 ]; then rm -f "$pkg_dir/muter.conf.yml"; fi
  rm -rf "${pkg_dir}"_mutated "${pkg_dir}"_mutated_worker* "${pkg_dir}_muter_logs"
  echo "::endgroup::"
  if [ -s "$OUT/$package.json" ]; then
    reports+=("$OUT/$package.json")
  else
    echo "::warning::Muter produced no report for $package (exit $status); see the log above."
  fi
done

if [ "${#reports[@]}" -eq 0 ]; then
  printf '## Mutation tests (changed files)\n\nMuter produced no report; see the job log.\n' | tee "$OUT/summary.md"
  exit 1
fi
printf '%s\n' "$selection" > "$OUT/selection.tsv"
ruby ci/mutation_report.rb summary "$OUT/selection.tsv" "${reports[@]}" | tee "$OUT/summary.md"
