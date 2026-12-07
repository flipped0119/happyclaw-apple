#!/bin/bash
# Shares resolved Swift package checkouts between the runner instances on the self-hosted Mac.
#
#   spm-cache.sh seed <dir>       before a job: if <dir> holds no resolved packages, fill it from
#                                 the shared copy
#   spm-cache.sh publish <dir>    after a job: make <dir> the shared copy when it differs from it
#   spm-cache.sh --self-test      run against a throwaway directory tree
#
# Every instance builds from its own SourcePackages directory, so two concurrent xcodebuild runs
# never resolve into the same checkouts. The shared copy (HC_SPM_SHARED_DIR, default
# ~/Library/Caches/hc-apple-ci/SourcePackages) only seeds an instance whose directory is empty or
# was cleared: the first resolution, which downloads several hundred MB of binary artifacts, then
# happens once for the machine. Copies are APFS clones (`cp -c`) and use no extra space until a
# file changes. The shared copy is read and replaced only while holding a shlock(1) lock, and it
# is replaced by renaming, never edited in place.
#
# Xcode records absolute artifact paths in workspace-state.json; they are rewritten from the
# source directory to the destination on every copy.
set -uo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

SHARED="${HC_SPM_SHARED_DIR:-$HOME/Library/Caches/hc-apple-ci/SourcePackages}"
LOCK_WAIT="${HC_SPM_LOCK_WAIT:-600}"
STATE=workspace-state.json

log() { printf 'spm-cache: %s\n' "$*" >&2; }

# Holds the lock until the script exits. shlock(1) takes over a lock whose process is gone.
take_lock() {
  local lock="${SHARED%/}.lock" waited=0
  mkdir -p "$(dirname "$SHARED")" || return 1
  until shlock -f "$lock" -p $$; do
    if [ "$waited" -ge "$LOCK_WAIT" ]; then
      log "gave up waiting ${LOCK_WAIT}s for the shared package cache lock"
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  trap 'rm -f "'"$lock"'"' EXIT
}

# copy_tree <src> <dst>: replaces <dst> with an APFS clone of <src> (plain copy on other file
# systems) and rewrites the absolute paths in its workspace-state.json.
copy_tree() {
  local src="${1%/}" dst="${2%/}" tmp old
  tmp="$dst.tmp.$$"
  old="$dst.old.$$"
  rm -rf "$tmp"
  mkdir -p "$(dirname "$dst")" || return 1
  cp -cR "$src" "$tmp" 2>/dev/null || { rm -rf "$tmp"; cp -R "$src" "$tmp"; } || { rm -rf "$tmp"; return 1; }
  if ! python3 -I - "$tmp/$STATE" "$src/" "$dst/" <<'PY'
import sys
path, old, new = sys.argv[1:4]
with open(path, encoding="utf-8") as f:
    text = f.read()
with open(path, "w", encoding="utf-8") as f:
    f.write(text.replace('"' + old, '"' + new))
PY
  then
    rm -rf "$tmp"
    return 1
  fi
  [ -e "$dst" ] && mv "$dst" "$old"
  mv "$tmp" "$dst" || { [ -e "$old" ] && mv "$old" "$dst"; return 1; }
  rm -rf "$old"
}

seed() {
  local dir="${1%/}"
  [ -f "$dir/$STATE" ] && return 0
  take_lock || return 0
  if [ ! -f "$SHARED/$STATE" ]; then
    log "no shared package cache yet; this job resolves packages itself"
    return 0
  fi
  if copy_tree "$SHARED" "$dir"; then
    log "seeded this runner's packages from the shared cache"
  else
    log "could not copy the shared package cache; this job resolves packages itself"
    rm -rf "$dir"
  fi
}

publish() {
  local dir="${1%/}"
  [ -f "$dir/$STATE" ] && [ -d "$dir/checkouts" ] || return 0
  # Already the same resolution (paths differ only by the directory name).
  if [ -f "$SHARED/$STATE" ] && python3 -I - "$dir/$STATE" "$SHARED/$STATE" "$dir/" "$SHARED/" <<'PY'
import sys
a, b, da, db = sys.argv[1:5]
ta = open(a, encoding="utf-8").read().replace('"' + da, '"' + db)
sys.exit(0 if ta == open(b, encoding="utf-8").read() else 1)
PY
  then
    return 0
  fi
  take_lock || return 0
  if copy_tree "$dir" "$SHARED"; then
    log "updated the shared package cache"
  else
    log "could not update the shared package cache"
  fi
}

self_test() {
  local tmp failures=0
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }
  make_resolved() {
    mkdir -p "$1/checkouts/pkg" "$1/artifacts/a"
    echo "$2" > "$1/checkouts/pkg/version"
    printf '{"artifacts":[{"path":"%s/artifacts/a/x.xcframework"}],"v":"%s"}\n' "$1" "$2" > "$1/$STATE"
  }
  run() { HC_SPM_SHARED_DIR="$tmp/shared" HC_SPM_LOCK_WAIT=2 bash "$SCRIPT_PATH" "$@" 2>/dev/null; }

  run seed "$tmp/one"
  check "seeding without a shared cache leaves the directory alone" '[ ! -e "$tmp/one" ]'

  make_resolved "$tmp/one" v1
  run publish "$tmp/one"
  check "publish creates the shared cache" '[ -f "$tmp/shared/checkouts/pkg/version" ]'
  check "published paths point at the shared cache" \
    'grep -q "\"$tmp/shared/artifacts/a/x.xcframework\"" "$tmp/shared/$STATE" && ! grep -q "$tmp/one/" "$tmp/shared/$STATE"'

  run seed "$tmp/two"
  check "seeding copies the shared cache" '[ "$(cat "$tmp/two/checkouts/pkg/version")" = v1 ]'
  check "seeded paths point at the instance directory" \
    'grep -q "\"$tmp/two/artifacts/a/x.xcframework\"" "$tmp/two/$STATE" && ! grep -q "$tmp/shared/" "$tmp/two/$STATE"'

  echo changed > "$tmp/two/checkouts/pkg/version"
  run seed "$tmp/two"
  check "seeding never overwrites a resolved instance" '[ "$(cat "$tmp/two/checkouts/pkg/version")" = changed ]'

  local before; before="$(ls -i "$tmp/shared/$STATE" | awk '{print $1}')"
  run publish "$tmp/one"
  check "publishing the same resolution does nothing" '[ "$(ls -i "$tmp/shared/$STATE" | awk "{print \$1}")" = "$before" ]'

  rm -rf "$tmp/one"; make_resolved "$tmp/one" v2
  run publish "$tmp/one"
  check "a new resolution replaces the shared cache" 'grep -q "\"v\":\"v2\"" "$tmp/shared/$STATE"'
  check "replacing leaves no temporary directories" '[ -z "$(ls -d "$tmp"/shared.* 2>/dev/null | grep -v "\.lock$")" ]'

  # A live process holds the lock: seeding gives up after HC_SPM_LOCK_WAIT and leaves the job to resolve.
  sleep 30 & local holder=$!
  shlock -f "$tmp/shared.lock" -p "$holder"
  rm -rf "$tmp/three"
  run seed "$tmp/three"
  check "seeding waits for the lock, then gives up" '[ ! -e "$tmp/three" ] && [ -e "$tmp/shared.lock" ]'
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  run seed "$tmp/three"
  check "a lock whose process is gone is taken over" '[ -f "$tmp/three/$STATE" ]'
  check "the lock is released afterwards" '[ ! -e "$tmp/shared.lock" ]'

  if [ "$failures" -ne 0 ]; then
    echo "spm-cache.sh self-test: $failures failure(s)"
    return 1
  fi
  echo "spm-cache.sh self-test passed"
}

SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
case "${1:-}" in
  --self-test) self_test; exit $? ;;
  seed|publish)
    [ -n "${2:-}" ] || { echo "Usage: $0 seed|publish <dir>" >&2; exit 2; }
    "$1" "$2"
    exit 0 ;;
  *) echo "Usage: $0 seed|publish <dir> | --self-test" >&2; exit 2 ;;
esac
