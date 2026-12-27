#!/usr/bin/env bash
# Binary symbol compatibility gate for Apple releases and CI.
#
# Xcode 27.2 (iOS/macOS 27.2 SDK) added concrete Foundation `Date.>=` and `Date.<=`
# operators with `@backDeployed(before: macOS 27.2, iOS 27.2, ...)`. When building
# with a deployment target below 27.2, Swift emits weak imports for:
#   - `_$s10Foundation4DateV2geoiySbAC_ACtFZ`
#   - `_$s10Foundation4DateV2leoiySbAC_ACtFZ`
# guarded only by `___isPlatformVersionAtLeast(..., 27, 2, 0)` with NO null check
# before branching through the arm64 GOT stub (`br x16`). On earlier 27.2 betas
# (such as iPadOS 27.2 24B5089g) that report OS version 27.2 without exporting
# those two symbols, the stub branches to 0x0 and crashes immediately
# (`CODESIGNING 2 Invalid Page`).
#
# Usage:
#   bash ci/check_binary_symbols.sh --binary <mach-o> [...]
#   bash ci/check_binary_symbols.sh --app <path.app> [...]
#   bash ci/check_binary_symbols.sh --archive <path.xcarchive> [...]
#   bash ci/check_binary_symbols.sh --xctest-dir <swiftpm-bin-dir> [...]
#   bash ci/check_binary_symbols.sh --swiftpm-objects <build-dir> [...]
#   bash ci/check_binary_symbols.sh --self-test
set -euo pipefail

FORBIDDEN_REGEX='(_?\$s10Foundation4DateV2(ge|le)oiySbAC_ACtFZ)([[:space:]]|$)'

run_dyld_info() {
  local binary="$1"
  if [ -n "${HC_DYLD_INFO_CMD:-}" ]; then
    "$HC_DYLD_INFO_CMD" -imports "$binary"
  else
    xcrun dyld_info -imports "$binary"
  fi
}

run_nm() {
  if [ -n "${HC_NM_CMD:-}" ]; then
    "$HC_NM_CMD" -um "$@"
  else
    nm -um "$@"
  fi
}

# Distinguishes grep exit 1 (no match = clean) from exit 0 (match) and exit >= 2 (error).
# Returns 0 if clean, 1 if forbidden match found (matches written to $2), 2 on grep error.
scan_file_for_forbidden() {
  local input_file="$1"
  local matches_file="$2"
  local rc=0
  grep -E "$FORBIDDEN_REGEX" "$input_file" > "$matches_file" || rc=$?
  if [ "$rc" -eq 0 ]; then
    return 1
  elif [ "$rc" -eq 1 ]; then
    return 0
  else
    echo "ERROR: grep failed (exit $rc) while scanning $input_file" >&2
    return 2
  fi
}

plist_executable() {
  local plist="$1"
  python3 -I -c '
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    data = plistlib.load(f)
val = data.get("CFBundleExecutable", "")
if isinstance(val, str):
    print(val)
' "$plist"
}

bundle_executable_path() {
  local bundle="$1"
  local plist="" exec_name="" candidate=""
  if [ -f "$bundle/Contents/Info.plist" ]; then
    plist="$bundle/Contents/Info.plist"
    exec_name="$(plist_executable "$plist")"
    if [ -n "$exec_name" ]; then
      candidate="$bundle/Contents/MacOS/$exec_name"
      if [ -f "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    fi
  elif [ -f "$bundle/Resources/Info.plist" ]; then
    plist="$bundle/Resources/Info.plist"
    exec_name="$(plist_executable "$plist")"
    if [ -n "$exec_name" ]; then
      candidate="$bundle/$exec_name"
      if [ -f "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    fi
  elif [ -f "$bundle/Info.plist" ]; then
    plist="$bundle/Info.plist"
    exec_name="$(plist_executable "$plist")"
    if [ -n "$exec_name" ]; then
      candidate="$bundle/$exec_name"
      if [ -f "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    fi
  fi
  return 1
}

check_binary() {
  local binary="$1"
  if [ ! -f "$binary" ]; then
    echo "ERROR: Binary not found: $binary" >&2
    return 1
  fi
  local out_file="" match_file=""
  out_file="$(mktemp)"
  match_file="$(mktemp)"
  if ! run_dyld_info "$binary" > "$out_file" 2>&1; then
    echo "ERROR: dyld_info -imports failed for $binary:" >&2
    cat "$out_file" >&2
    rm -f "$out_file" "$match_file"
    return 1
  fi
  local header_rc=0
  grep -q -- '-imports:' "$out_file" || header_rc=$?
  if [ "$header_rc" -ne 0 ]; then
    echo "ERROR: Unexpected dyld_info output (missing -imports header, grep exit $header_rc) for $binary" >&2
    rm -f "$out_file" "$match_file"
    return 1
  fi
  local scan_rc=0
  scan_file_for_forbidden "$out_file" "$match_file" || scan_rc=$?
  if [ "$scan_rc" -eq 1 ]; then
    echo "ERROR: Forbidden Xcode 27.2 Foundation Date.>=/<= symbol import in $binary:" >&2
    cat "$match_file" >&2
    echo "Compare Date.timeIntervalSinceReferenceDate instead of Date >= / <=." >&2
    rm -f "$out_file" "$match_file"
    return 1
  elif [ "$scan_rc" -ne 0 ]; then
    rm -f "$out_file" "$match_file"
    return 1
  fi
  rm -f "$out_file" "$match_file"
  return 0
}

check_app_bundle() {
  local app="$1"
  if [ ! -d "$app" ]; then
    echo "ERROR: App bundle not found: $app" >&2
    return 1
  fi
  local main_exec=""
  if ! main_exec="$(bundle_executable_path "$app")"; then
    echo "ERROR: Could not resolve main executable in app bundle: $app" >&2
    return 1
  fi

  local sub_list="" dylib_list=""
  sub_list="$(mktemp)"
  dylib_list="$(mktemp)"

  if ! find -H "$app" \( -name '*.appex' -o -name '*.framework' \) -type d -print0 > "$sub_list"; then
    echo "ERROR: Failed to traverse embedded bundles under $app" >&2
    rm -f "$sub_list" "$dylib_list"
    return 1
  fi
  # Scan all embedded dylibs as well (including Xcode 27.2 ENABLE_DEBUG_DYLIB *.debug.dylib
  # payloads where CFBundleExecutable is only a thin launcher stub).
  if ! find -H "$app" -name '*.dylib' -type f -print0 > "$dylib_list"; then
    echo "ERROR: Failed to traverse dylibs under $app" >&2
    rm -f "$sub_list" "$dylib_list"
    return 1
  fi

  local checked=0 failed=0
  if ! check_binary "$main_exec"; then
    failed=1
  fi
  checked=$((checked + 1))

  local sub="" sub_exec=""
  while IFS= read -r -d '' sub; do
    if sub_exec="$(bundle_executable_path "$sub")"; then
      if ! check_binary "$sub_exec"; then
        failed=1
      fi
      checked=$((checked + 1))
    else
      echo "ERROR: Could not resolve executable in embedded bundle: $sub" >&2
      failed=1
    fi
  done < "$sub_list"

  local dylib=""
  while IFS= read -r -d '' dylib; do
    if ! check_binary "$dylib"; then
      failed=1
    fi
    checked=$((checked + 1))
  done < "$dylib_list"

  rm -f "$sub_list" "$dylib_list"

  if [ "$failed" -ne 0 ]; then
    return 1
  fi
  echo "check_binary_symbols: OK ($checked Mach-O binary/binaries in $app)"
  return 0
}

check_archive() {
  local archive="$1"
  local apps_dir="$archive/Products/Applications"
  if [ ! -d "$apps_dir" ]; then
    echo "ERROR: Archive Applications directory not found: $apps_dir" >&2
    return 1
  fi
  local app_list=""
  app_list="$(mktemp)"
  if ! find -H "$apps_dir" -maxdepth 1 -name '*.app' -type d -print0 > "$app_list"; then
    echo "ERROR: Failed to traverse $apps_dir" >&2
    rm -f "$app_list"
    return 1
  fi
  local found=0 failed=0 app=""
  while IFS= read -r -d '' app; do
    found=$((found + 1))
    if ! check_app_bundle "$app"; then
      failed=1
    fi
  done < "$app_list"
  rm -f "$app_list"

  if [ "$found" -eq 0 ]; then
    echo "ERROR: No .app bundle found under $apps_dir" >&2
    return 1
  fi
  return "$failed"
}

check_xctest_dir() {
  local dir="$1"
  if [ ! -d "$dir" ]; then
    echo "ERROR: SwiftPM bin directory not found: $dir" >&2
    return 1
  fi
  local bundle_list=""
  bundle_list="$(mktemp)"
  if ! find -H "$dir" -maxdepth 1 -name '*.xctest' -type d -print0 > "$bundle_list"; then
    echo "ERROR: Failed to traverse $dir" >&2
    rm -f "$bundle_list"
    return 1
  fi
  local found=0 failed=0 bundle="" exec_path=""
  while IFS= read -r -d '' bundle; do
    found=$((found + 1))
    if exec_path="$(bundle_executable_path "$bundle")"; then
      if ! check_binary "$exec_path"; then
        failed=1
      fi
    else
      echo "ERROR: Could not resolve executable in xctest bundle: $bundle" >&2
      failed=1
    fi
  done < "$bundle_list"
  rm -f "$bundle_list"

  if [ "$found" -eq 0 ]; then
    echo "ERROR: No .xctest bundle found under $dir" >&2
    return 1
  fi
  if [ "$failed" -ne 0 ]; then
    return 1
  fi
  echo "check_binary_symbols: OK ($found xctest bundle(s) in $dir)"
  return 0
}

check_swiftpm_objects() {
  local root="$1"
  if [ ! -d "$root" ]; then
    echo "ERROR: SwiftPM build directory not found: $root" >&2
    return 1
  fi
  local obj_list=""
  obj_list="$(mktemp)"
  # Supports both legacy SwiftPM (`*.swift.o`) and Xcode 27.2 SwiftBuild
  # (`*.build/Objects-normal/<arch>/*.o`), excluding test/test-support targets.
  if ! find -H "$root" -type f \( -name '*.swift.o' -o -path '*/Objects-normal/*/*.o' \) \
    ! -path '*Tests.build/*' \
    ! -path '*Tests-*.build/*' \
    ! -path '*TestSupport.build/*' \
    ! -path '*TestSupport-*.build/*' \
    ! -path '*Testing.build/*' \
    ! -path '*Testing-*.build/*' \
    -print0 > "$obj_list"; then
    echo "ERROR: Failed to traverse SwiftPM objects under $root" >&2
    rm -f "$obj_list"
    return 1
  fi

  local count=0
  count="$(tr -cd '\0' < "$obj_list" | wc -c | tr -d ' ')"
  if [ "$count" -eq 0 ]; then
    rm -f "$obj_list"
    echo "ERROR: No production SwiftPM object files found under $root" >&2
    return 1
  fi

  local failed=0 obj="" nm_file="" match_file=""
  # Inspect objects in batches so large packages complete quickly.
  local batch=()
  flush_batch() {
    if [ "${#batch[@]}" -eq 0 ]; then return 0; fi
    nm_file="$(mktemp)"
    match_file="$(mktemp)"
    if ! run_nm "${batch[@]}" > "$nm_file" 2>&1; then
      echo "ERROR: nm -um failed while scanning $root:" >&2
      cat "$nm_file" >&2
      rm -f "$nm_file" "$match_file"
      failed=1
      batch=()
      return 0
    fi
    local scan_rc=0
    scan_file_for_forbidden "$nm_file" "$match_file" || scan_rc=$?
    rm -f "$nm_file" "$match_file"
    if [ "$scan_rc" -eq 1 ]; then
      echo "ERROR: Forbidden Xcode 27.2 Foundation Date.>=/<= reference in SwiftPM objects under $root:" >&2
      # Identify the exact offending object file(s) for actionable diagnostics.
      local f="" f_file="" f_match="" f_rc=0
      for f in "${batch[@]}"; do
        f_file="$(mktemp)"
        f_match="$(mktemp)"
        if run_nm "$f" > "$f_file" 2>/dev/null; then
          f_rc=0
          scan_file_for_forbidden "$f_file" "$f_match" || f_rc=$?
          if [ "$f_rc" -eq 1 ]; then
            echo "  $f:" >&2
            sed 's/^/    /' "$f_match" >&2
          fi
        fi
        rm -f "$f_file" "$f_match"
      done
      echo "Compare Date.timeIntervalSinceReferenceDate instead of Date >= / <=." >&2
      failed=1
    elif [ "$scan_rc" -ne 0 ]; then
      failed=1
    fi
    batch=()
  }

  while IFS= read -r -d '' obj; do
    batch+=("$obj")
    if [ "${#batch[@]}" -ge 64 ]; then
      flush_batch
    fi
  done < "$obj_list"
  flush_batch
  rm -f "$obj_list"

  if [ "$failed" -ne 0 ]; then
    return 1
  fi
  echo "check_binary_symbols: OK ($count SwiftPM production object(s) under $root)"
  return 0
}

run_self_test() {
  local self_path
  self_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
  # Run inside a subshell with an EXIT trap so temp fixtures are always cleaned up on early exit.
  (
    set -euo pipefail
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT

    fake_dyld="$tmp/fake_dyld_info.sh"
    cat > "$fake_dyld" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-imports" ]; then shift; fi
cat "$1"
EOF
    chmod +x "$fake_dyld"

    fake_nm="$tmp/fake_nm.sh"
    cat > "$fake_nm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-um" ]; then shift; fi
for f in "$@"; do
  echo "${f}:"
  cat "$f"
done
EOF
    chmod +x "$fake_nm"

    assert_pass() {
      local name="$1"; shift
      if ! HC_DYLD_INFO_CMD="$fake_dyld" HC_NM_CMD="$fake_nm" bash "$self_path" "$@" >/dev/null 2>&1; then
        echo "SELF-TEST FAILED (expected pass): $name" >&2
        return 1
      fi
    }
    assert_fail() {
      local name="$1"; shift
      if HC_DYLD_INFO_CMD="$fake_dyld" HC_NM_CMD="$fake_nm" bash "$self_path" "$@" >/dev/null 2>&1; then
        echo "SELF-TEST FAILED (expected fail): $name" >&2
        return 1
      fi
    }

    # 1. Single binary checks
    printf 'HappyClaw [arm64]:\n    -imports:\n        0x0001  _$s10Foundation4DateV1goiySbAC_ACtFZ (from Foundation)\n' > "$tmp/clean.bin"
    printf 'HappyClaw [arm64]:\n    -imports:\n        0x0001  _$s10Foundation4DateV2geoiySbAC_ACtFZ [weak-import] (from Foundation)\n' > "$tmp/weak_ge.bin"
    printf 'HappyClaw [arm64]:\n    -imports:\n        0x0001  _$s10Foundation4DateV2leoiySbAC_ACtFZ [weak-import] (from Foundation)\n' > "$tmp/weak_le.bin"
    printf 'HappyClaw [arm64]:\n    -imports:\n        0x0001  _$s10Foundation4DateV2geoiySbAC_ACtFZ (from Foundation)\n' > "$tmp/strong_ge.bin"
    printf 'not a dyld_info output\n' > "$tmp/malformed.bin"

    assert_pass "clean binary" --binary "$tmp/clean.bin"
    assert_fail "weak Date.>=" --binary "$tmp/weak_ge.bin"
    assert_fail "weak Date.<=" --binary "$tmp/weak_le.bin"
    assert_fail "strong Date.>=" --binary "$tmp/strong_ge.bin"
    assert_fail "malformed dyld_info output" --binary "$tmp/malformed.bin"
    assert_fail "missing binary" --binary "$tmp/nonexistent.bin"

    # 2. iOS .xcarchive with clean app + embedded extension (clean vs dirty)
    ios_archive="$tmp/iOS.xcarchive"
    mkdir -p "$ios_archive/Products/Applications/HappyClaw.app/PlugIns/HappyClawWidgets.appex"
    cat > "$ios_archive/Products/Applications/HappyClaw.app/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>HappyClaw</string></dict></plist>
EOF
    cat > "$ios_archive/Products/Applications/HappyClaw.app/PlugIns/HappyClawWidgets.appex/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>HappyClawWidgets</string></dict></plist>
EOF
    cp "$tmp/clean.bin" "$ios_archive/Products/Applications/HappyClaw.app/HappyClaw"
    cp "$tmp/clean.bin" "$ios_archive/Products/Applications/HappyClaw.app/PlugIns/HappyClawWidgets.appex/HappyClawWidgets"
    assert_pass "clean iOS xcarchive" --archive "$ios_archive"

    cp "$tmp/weak_le.bin" "$ios_archive/Products/Applications/HappyClaw.app/PlugIns/HappyClawWidgets.appex/HappyClawWidgets"
    assert_fail "iOS xcarchive with dirty extension" --archive "$ios_archive"

    # 2b. Debug app with clean launcher stub + dirty HappyClaw.debug.dylib (ENABLE_DEBUG_DYLIB=YES)
    debug_app="$tmp/HappyClawDebug.app"
    mkdir -p "$debug_app"
    cp "$ios_archive/Products/Applications/HappyClaw.app/Info.plist" "$debug_app/Info.plist"
    cp "$tmp/clean.bin" "$debug_app/HappyClaw"
    cp "$tmp/clean.bin" "$debug_app/HappyClaw.debug.dylib"
    assert_pass "clean Debug app with debug.dylib" --app "$debug_app"
    cp "$tmp/weak_ge.bin" "$debug_app/HappyClaw.debug.dylib"
    assert_fail "Debug app with clean launcher and dirty debug.dylib" --app "$debug_app"

    # 3. macOS .app layout (Contents/Info.plist + Contents/MacOS/<exec> + debug.dylib)
    mac_app="$tmp/HappyClawMac.app"
    mkdir -p "$mac_app/Contents/MacOS"
    cat > "$mac_app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>HappyClaw</string></dict></plist>
EOF
    cp "$tmp/clean.bin" "$mac_app/Contents/MacOS/HappyClaw"
    assert_pass "clean macOS app" --app "$mac_app"
    cp "$tmp/weak_ge.bin" "$mac_app/Contents/MacOS/HappyClaw.debug.dylib"
    assert_fail "dirty macOS debug.dylib" --app "$mac_app"
    rm -f "$mac_app/Contents/MacOS/HappyClaw.debug.dylib"
    cp "$tmp/weak_ge.bin" "$mac_app/Contents/MacOS/HappyClaw"
    assert_fail "dirty macOS app" --app "$mac_app"

    # 4. SwiftPM production object scan (legacy *.swift.o + Xcode 27.2 Objects-normal/*.o)
    spm_dir="$tmp/spm-build"
    mkdir -p \
      "$spm_dir/debug/HappyClawKit.build" \
      "$spm_dir/debug/HappyClawKitTests.build" \
      "$spm_dir/out/Intermediates.noindex/HappyClawKit.build/Debug/HappyClawKit-t.build/Objects-normal/arm64" \
      "$spm_dir/out/Intermediates.noindex/HappyClawKit.build/Debug/HappyClawKitTests-p.build/Objects-normal/arm64" \
      "$tmp/empty-spm"
    printf '                 (undefined) external _$s10Foundation4DateV026timeIntervalSinceReferenceB0Sdvg\n' > "$spm_dir/debug/HappyClawKit.build/Client.swift.o"
    printf '                 (undefined) external _$s10Foundation4DateV026timeIntervalSinceReferenceB0Sdvg\n' > "$spm_dir/out/Intermediates.noindex/HappyClawKit.build/Debug/HappyClawKit-t.build/Objects-normal/arm64/Client.o"
    printf '                 (undefined) weak external _$s10Foundation4DateV2geoiySbAC_ACtFZ\n' > "$spm_dir/debug/HappyClawKitTests.build/ClientTests.swift.o"
    printf '                 (undefined) weak external _$s10Foundation4DateV2geoiySbAC_ACtFZ\n' > "$spm_dir/out/Intermediates.noindex/HappyClawKit.build/Debug/HappyClawKitTests-p.build/Objects-normal/arm64/ClientTests.o"
    assert_pass "clean SwiftPM production objects (test targets ignored)" --swiftpm-objects "$spm_dir"
    assert_fail "empty SwiftPM build directory rejected" --swiftpm-objects "$tmp/empty-spm"

    printf '                 (undefined) weak external _$s10Foundation4DateV2leoiySbAC_ACtFZ\n' > "$spm_dir/out/Intermediates.noindex/HappyClawKit.build/Debug/HappyClawKit-t.build/Objects-normal/arm64/Client.o"
    assert_fail "dirty Xcode 27.2 SwiftPM production object caught" --swiftpm-objects "$spm_dir"

    # 4b. Linked xctest bundle scan (including symlinked .build/debug directory)
    xctest_dir="$tmp/spm-bin/out/Products/Debug"
    mkdir -p "$xctest_dir/DemoPackageTests.xctest/Contents/MacOS"
    ln -s "$xctest_dir" "$tmp/spm-bin/debug"
    cat > "$xctest_dir/DemoPackageTests.xctest/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>DemoPackageTests</string></dict></plist>
EOF
    cp "$tmp/clean.bin" "$xctest_dir/DemoPackageTests.xctest/Contents/MacOS/DemoPackageTests"
    assert_pass "clean xctest dir" --xctest-dir "$xctest_dir"
    assert_pass "clean symlinked xctest dir" --xctest-dir "$tmp/spm-bin/debug"
    cp "$tmp/weak_ge.bin" "$xctest_dir/DemoPackageTests.xctest/Contents/MacOS/DemoPackageTests"
    assert_fail "dirty symlinked xctest dir" --xctest-dir "$tmp/spm-bin/debug"
    assert_fail "empty xctest dir rejected" --xctest-dir "$tmp/empty-spm"

    # 5. Real toolchain end-to-end probe on macOS when Xcode swiftc + dyld_info are available
    if [ "$(uname -s)" = "Darwin" ] && command -v xcrun >/dev/null 2>&1 && xcrun -f swiftc >/dev/null 2>&1 && xcrun -f dyld_info >/dev/null 2>&1; then
      probe_dir="$tmp/real-probe"
      sdk_path="$(xcrun --show-sdk-path 2>/dev/null || true)"
      mkdir -p "$probe_dir/debug/Probe.build"
      cat > "$probe_dir/bad.swift" <<'EOF'
import Foundation
@inline(never) public func badGE(_ a: Date, _ b: Date) -> Bool { a >= b }
EOF
      cat > "$probe_dir/good.swift" <<'EOF'
import Foundation
@inline(never) public func goodGE(_ a: Date, _ b: Date) -> Bool {
    a.timeIntervalSinceReferenceDate >= b.timeIntervalSinceReferenceDate
}
EOF
      if [ -n "$sdk_path" ] && grep -q '4DateV2geoiySbAC_ACtFZ' "$sdk_path/System/Library/Frameworks/Foundation.framework/Foundation.tbd" 2>/dev/null; then
        xcrun swiftc -O -target arm64-apple-macos15.0 -emit-object "$probe_dir/bad.swift" -o "$probe_dir/debug/Probe.build/bad.swift.o"
        if bash "$self_path" --swiftpm-objects "$probe_dir" >/dev/null 2>&1; then
          echo "SELF-TEST FAILED (expected fail): real swiftc Date.>= probe" >&2
          return 1
        fi
        rm -f "$probe_dir/debug/Probe.build/bad.swift.o"
      fi
      xcrun swiftc -O -target arm64-apple-macos15.0 -emit-object "$probe_dir/good.swift" -o "$probe_dir/debug/Probe.build/good.swift.o"
      if ! bash "$self_path" --swiftpm-objects "$probe_dir" >/dev/null 2>&1; then
        echo "SELF-TEST FAILED (expected pass): real swiftc scalar Date probe" >&2
        return 1
      fi
    fi

    echo "check_binary_symbols self-test: passed"
  )
}

if [ "$#" -eq 0 ]; then
  echo "Usage: $0 [--binary <file> | --app <app> | --archive <xcarchive> | --xctest-dir <dir> | --swiftpm-objects <dir> | --self-test]" >&2
  exit 2
fi

if [ "$1" = "--self-test" ]; then
  run_self_test
  exit 0
fi

status=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --binary)
      shift
      [ "$#" -gt 0 ] || { echo "ERROR: --binary requires a path" >&2; exit 2; }
      check_binary "$1" || status=1
      ;;
    --app)
      shift
      [ "$#" -gt 0 ] || { echo "ERROR: --app requires a path" >&2; exit 2; }
      check_app_bundle "$1" || status=1
      ;;
    --archive)
      shift
      [ "$#" -gt 0 ] || { echo "ERROR: --archive requires a path" >&2; exit 2; }
      check_archive "$1" || status=1
      ;;
    --xctest-dir)
      shift
      [ "$#" -gt 0 ] || { echo "ERROR: --xctest-dir requires a directory" >&2; exit 2; }
      check_xctest_dir "$1" || status=1
      ;;
    --swiftpm-objects)
      shift
      [ "$#" -gt 0 ] || { echo "ERROR: --swiftpm-objects requires a directory" >&2; exit 2; }
      check_swiftpm_objects "$1" || status=1
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      exit 2
      ;;
  esac
  shift
done

exit "$status"
