#!/usr/bin/env bash
# Removes ~/Library/Preferences plists left by HappyClaw unit tests: files named
# "<prefix><UUID>.plist" where <prefix> is a literal that precedes "\(UUID()" in this
# repo's test sources. Domains of anything else are never touched.
# TestDefaults removes its suites at process exit; this is for runs that crashed or were killed.
#   bash ci/clean_test_defaults.sh           # list what would be removed
#   bash ci/clean_test_defaults.sh --delete  # remove it, then restart cfprefsd
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREFS="${HOME}/Library/Preferences"
DELETE=false
[ "${1:-}" = "--delete" ] && DELETE=true

PREFIXES="$(grep -rhoE --include='*.swift' '"[A-Za-z0-9._-]+\\\(UUID\(\)' \
  "$ROOT_DIR"/Packages/*/Tests "$ROOT_DIR"/Apps/*/Tests 2>/dev/null \
  | sed -E 's/^"//; s/\\\(UUID\(\)$//' | sort -u)"
UUID_RE='[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\.plist$'

matches=()
while IFS= read -r prefix; do
  [ -n "$prefix" ] || continue
  escaped="$(printf '%s' "$prefix" | sed -E 's/[.]/\\./g')"
  while IFS= read -r file; do
    matches+=("$file")
  done < <(ls "$PREFS" 2>/dev/null | grep -E "^${escaped}${UUID_RE}" || true)
done <<< "$PREFIXES"

count=${#matches[@]}
echo "Leftover test preference files: ${count}"
[ "$count" -gt 0 ] || exit 0
if [ "$DELETE" != true ]; then
  printf '  %s\n' "${matches[@]}" | head -20
  [ "$count" -le 20 ] || echo "  ..."
  echo "Re-run with --delete to remove them."
  exit 0
fi
for file in "${matches[@]}"; do rm -f "${PREFS}/${file}"; done
killall cfprefsd 2>/dev/null || true
echo "Removed ${count} files and restarted cfprefsd."
