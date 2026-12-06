#!/usr/bin/env bash
# Strips unreferenced static-XCFramework wrapper frameworks (such as `SherpaOnnxC.framework`
# and `onnxruntime.framework`) out of `<App>.app/Frameworks/` after `xcodebuild archive` and
# before `xcodebuild -exportArchive` re-signs the IPA.
#
# Why this is required:
#   `HappyClaw` statically links `SherpaOnnxC` and `onnxruntime` into its main Mach-O binary
#   (`otool -L` has zero dynamic references to either framework), yet Xcode still copies their
#   33 KB stub wrappers (and `onnxruntime.framework/Info.plist` missing `CFBundleSupportedPlatforms`)
#   into `Frameworks/`. App Store Connect silently rejects uploads containing these invalid
#   embedded frameworks, leaving builds invisible (`processingState=not found`) until timeout.

set -euo pipefail

KNOWN_STATIC_WRAPPERS=("SherpaOnnxC" "onnxruntime")

is_known_static_wrapper() {
  local name="$1"
  for candidate in "${KNOWN_STATIC_WRAPPERS[@]}"; do
    if [ "$name" = "$candidate" ]; then
      return 0
    fi
  done
  return 1
}

is_static_archive_file() {
  local bin="$1"
  [ -f "$bin" ] || return 1
  if head -c 8 "$bin" 2>/dev/null | LC_ALL=C grep -q '^!<arch>'; then
    return 0
  fi
  if command -v file >/dev/null 2>&1 && file "$bin" 2>/dev/null | grep -q 'current ar archive'; then
    return 0
  fi
  return 1
}

run_self_test() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN

  mkdir -p "$tmp/Test.app/Frameworks/SherpaOnnxC.framework" \
           "$tmp/Test.app/Frameworks/onnxruntime.framework" \
           "$tmp/Test.app/Frameworks/StaticFake.framework" \
           "$tmp/Test.app/Frameworks/DynamicReal.framework"
  printf 'stub' > "$tmp/Test.app/Frameworks/SherpaOnnxC.framework/SherpaOnnxC"
  printf 'stub' > "$tmp/Test.app/Frameworks/onnxruntime.framework/onnxruntime"
  printf '!<arch>\n' > "$tmp/Test.app/Frameworks/StaticFake.framework/StaticFake"
  printf 'dynamic-stub' > "$tmp/Test.app/Frameworks/DynamicReal.framework/DynamicReal"

  bash "$0" "$tmp/Test.app" >/dev/null

  [ ! -d "$tmp/Test.app/Frameworks/SherpaOnnxC.framework" ] || { echo "FAIL: SherpaOnnxC not stripped" >&2; exit 1; }
  [ ! -d "$tmp/Test.app/Frameworks/onnxruntime.framework" ] || { echo "FAIL: onnxruntime not stripped" >&2; exit 1; }
  [ ! -d "$tmp/Test.app/Frameworks/StaticFake.framework" ] || { echo "FAIL: StaticFake not stripped" >&2; exit 1; }
  [ -d "$tmp/Test.app/Frameworks/DynamicReal.framework" ] || { echo "FAIL: DynamicReal was wrongly stripped" >&2; exit 1; }
  echo "ci/strip_static_embedded_frameworks.sh self-test passed (4/4)"
}

if [ "${1:-}" = "--self-test" ]; then
  run_self_test
  exit 0
fi

APP_BUNDLE="${1:-}"
if [ -z "$APP_BUNDLE" ] || [ ! -d "$APP_BUNDLE" ]; then
  echo "Usage: $0 <path/to/App.app>" >&2
  exit 2
fi

FRAMEWORKS_DIR="$APP_BUNDLE/Frameworks"
if [ ! -d "$FRAMEWORKS_DIR" ]; then
  echo "No Frameworks directory in $APP_BUNDLE; nothing to strip."
  exit 0
fi

APP_NAME="$(basename "$APP_BUNDLE" .app)"
MAIN_BIN="$APP_BUNDLE/$APP_NAME"
LINKED_LIBS=""
if [ -f "$MAIN_BIN" ] && command -v otool >/dev/null 2>&1; then
  LINKED_LIBS="$(otool -L "$MAIN_BIN" 2>/dev/null || true)"
fi

REMOVED=0
for fw in "$FRAMEWORKS_DIR"/*.framework; do
  [ -d "$fw" ] || continue
  fw_name="$(basename "$fw" .framework)"
  fw_bin="$fw/$fw_name"

  # Safety invariant: NEVER remove a framework dynamically referenced by the main executable.
  if printf '%s\n' "$LINKED_LIBS" | grep -q "${fw_name}\.framework/"; then
    echo "Keeping dynamically linked framework: ${fw_name}.framework"
    continue
  fi

  if is_known_static_wrapper "$fw_name" || is_static_archive_file "$fw_bin"; then
    echo "Stripping unreferenced static wrapper framework: ${fw_name}.framework"
    rm -rf "$fw"
    REMOVED=$((REMOVED + 1))
  else
    echo "Keeping framework: ${fw_name}.framework"
  fi
done

if [ -d "$FRAMEWORKS_DIR" ] && [ -z "$(ls -A "$FRAMEWORKS_DIR")" ]; then
  rmdir "$FRAMEWORKS_DIR"
  echo "Removed now-empty Frameworks directory."
fi

echo "Done: stripped $REMOVED unreferenced static wrapper framework(s) from $APP_BUNDLE."
