#!/usr/bin/env bash
# Lint .github/workflows with actionlint (pinned, checksum-verified): expression syntax and types,
# contexts used where they are not available, unknown inputs/needs/outputs, and (when shellcheck
# is installed) warnings in run: scripts. GitHub rejects a workflow with a broken expression as a
# whole, so one stray ')' once stopped CI and releases on main. A broken ios-ci.yml cannot run the
# check that would report it, so ci/run_all_tests.sh runs this locally before a push as well.
# Scripts inside composite actions (.github/actions/*) are not shellchecked by actionlint.
#
# Usage: ci/actionlint.sh            lint the repository's workflows
#
# The binary is cached per version: $RUNNER_TEMP on CI, ~/Library/Caches/hc-apple-ci (macOS) or
# ${XDG_CACHE_HOME:-~/.cache}/hc-apple-ci elsewhere. A failed download is a warning locally
# (offline) and an error on CI (CI=true); a checksum mismatch or a lint finding always fails.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=1.7.12
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) PLATFORM=darwin_arm64; SHA256=aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f ;;
  Linux-x86_64) PLATFORM=linux_amd64; SHA256=8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8 ;;
  Linux-aarch64 | Linux-arm64) PLATFORM=linux_arm64; SHA256=325e971b6ba9bfa504672e29be93c24981eeb1c07576d730e9f7c8805afff0c6 ;;
  *) echo "::warning::actionlint: unsupported platform $(uname -s)-$(uname -m); workflows not linted."; exit 0 ;;
esac

if [ -n "${RUNNER_TEMP:-}" ]; then
  CACHE_DIR="$RUNNER_TEMP/actionlint-$VERSION"
elif [ "$(uname -s)" = "Darwin" ]; then
  CACHE_DIR="$HOME/Library/Caches/hc-apple-ci/actionlint-$VERSION"
else
  CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/hc-apple-ci/actionlint-$VERSION"
fi
BIN="$CACHE_DIR/actionlint"

if [ ! -x "$BIN" ]; then
  mkdir -p "$CACHE_DIR"
  tmp="$(mktemp -d "$CACHE_DIR/.download.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  archive="$tmp/actionlint.tar.gz"
  if ! curl -fsSL --retry 3 -o "$archive" \
    "https://github.com/rhysd/actionlint/releases/download/v${VERSION}/actionlint_${VERSION}_${PLATFORM}.tar.gz"; then
    # Locally (offline) a warning; on CI this check is a merge gate, so it must not pass unchecked.
    if [ "${CI:-}" = "true" ]; then
      echo "::error::Could not download actionlint ${VERSION}; re-run the job." >&2
      exit 1
    fi
    echo "::warning::Could not download actionlint ${VERSION}; workflows were not linted. Re-run to lint."
    exit 0
  fi
  # A checksum mismatch is not a network hiccup: fail.
  if command -v sha256sum >/dev/null 2>&1; then
    echo "${SHA256}  ${archive}" | sha256sum -c - >/dev/null
  else
    echo "${SHA256}  ${archive}" | shasum -a 256 -c - >/dev/null
  fi
  tar -xzf "$archive" -C "$tmp" actionlint
  chmod 755 "$tmp/actionlint"
  mv "$tmp/actionlint" "$BIN"
fi

# Guard against a binary that accepts anything: a known-broken workflow must be rejected.
probe="$(mktemp -d)"
trap 'rm -rf "$probe" ${tmp:+"$tmp"}' EXIT
cat > "$probe/bad.yml" <<'YAML'
on: push
jobs:
  a:
    if: ${{ github.event_name == 'push')) }}
    runs-on: ubuntu-latest
    steps:
      - run: "true"
YAML
if "$BIN" -shellcheck= -pyflakes= -no-color "$probe/bad.yml" >/dev/null 2>&1; then
  echo "::error::actionlint accepted a workflow with a broken expression; the linter is not working." >&2
  exit 1
fi

cd "$ROOT_DIR"
# shellcheck findings below warning (info, style) do not fail; pyflakes is not used here.
SHELLCHECK_OPTS="${SHELLCHECK_OPTS:--S warning}" "$BIN" -pyflakes=
echo "actionlint ${VERSION}: workflows OK$(command -v shellcheck >/dev/null 2>&1 || echo ' (shellcheck not installed; run: scripts not checked)')."
