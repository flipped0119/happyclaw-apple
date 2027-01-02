#!/usr/bin/env bash
# Architecture guards for RFC-0001. Baseline values may only go down.
#   bash ci/check_architecture_guards.sh             check against ci/architecture-baseline.txt
#   bash ci/check_architecture_guards.sh --print     print current values in baseline format
#   bash ci/check_architecture_guards.sh --tighten   rewrite the baseline with current values (refuses to raise any value)
#   bash ci/check_architecture_guards.sh --self-test verify guard pass/fail paths on an isolated temp repo
# Compatible with bash 3.2 (no associative arrays).
set -euo pipefail

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
ROOT_DIR="${HC_ARCH_GUARD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
IF_OS_REGEX='^[[:space:]]*#(else)?if[[:space:]]+(.*[^A-Za-z0-9_])?os\('

_SELF_TEST_TMP=""
_SELF_TEST_SNAPS=""
_STATE_OWNERS_TMP=""
cleanup_temps() {
  # Self-test cases still running (after a failure or Ctrl-C) would write into deleted directories.
  local pids
  pids="$(jobs -p)"
  if [ -n "$pids" ]; then kill $pids 2>/dev/null || true; wait 2>/dev/null || true; fi
  if [ -n "${_SELF_TEST_TMP:-}" ]; then rm -rf -- "$_SELF_TEST_TMP"; fi
  if [ -n "${_SELF_TEST_SNAPS:-}" ]; then rm -rf -- "$_SELF_TEST_SNAPS"; fi
  if [ -n "${_STATE_OWNERS_TMP:-}" ]; then rm -f -- "$_STATE_OWNERS_TMP"; fi
}
trap cleanup_temps EXIT

run_self_test() {
  local tmp
  tmp="$(mktemp -d)"
  _SELF_TEST_TMP="$tmp"

  mkdir -p \
    "$tmp/Packages/HappyClawKit/Sources/HappyClawKit" \
    "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests" \
    "$tmp/Packages/HappyClawCore/Sources/HappyClawCore" \
    "$tmp/Packages/HappyClawDiagnostics/Sources/HappyClawDiagnostics" \
    "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens" \
    "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem" \
    "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport" \
    "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI" \
    "$tmp/Packages/HappyClawSession/Sources/HappyClawSession" \
    "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" \
    "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Platform" \
    "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Auth" \
    "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Agents" \
    "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Automations" \
    "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell" \
    "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State" \
    "$tmp/Apps/iOS/Sources" \
    "$tmp/Apps/iOS/Shared" \
    "$tmp/Apps/ShareExtension/Sources" \
    "$tmp/Apps/Widgets/Sources" \
    "$tmp/Apps/Shared" \
    "$tmp/ci"

  printf 'import Foundation\npublic struct KitStub {}\n' > "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/Kit.swift"
  cat > "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift" <<'EOF'
import Testing
struct FakeGate { func sleep(_ seconds: UInt64) async {} }
@Test func ok() async { let gate = FakeGate(); await gate.sleep(1) }
EOF
  printf 'import Foundation\nimport HappyClawKit\npublic struct CoreStub {}\n' > "$tmp/Packages/HappyClawCore/Sources/HappyClawCore/Core.swift"
  printf 'import Foundation\nimport HappyClawKit\npublic struct DiagStub {}\n' > "$tmp/Packages/HappyClawDiagnostics/Sources/HappyClawDiagnostics/Diag.swift"
  printf 'import Foundation\npublic struct TokenStub {}\n' > "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens/Tokens.swift"
  printf 'import SwiftUI\npublic struct DSStub {}\n' > "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/DS.swift"
  printf 'import Foundation\nimport SwiftUI\nimport HappyClawKit\nimport HappyClawCore\nimport HappyClawSession\nimport HappyClawDesignTokens\nimport HappyClawDesignSystem\npublic struct SupportStub {}\n' > "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/Support.swift"
  printf 'import Foundation\nimport SwiftUI\nimport HappyClawKit\nimport HappyClawCore\nimport HappyClawSession\nimport HappyClawDesignTokens\nimport HappyClawDesignSystem\nimport HappyClawFeatureSupport\npublic struct ChatUIStub {}\n' > "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/ChatUI.swift"
  printf 'import Foundation\nimport CryptoKit\nimport GRDB\nimport HappyClawCore\nimport HappyClawKit\n@MainActor public protocol FeatureRouter: Sendable {}\n' > "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/FeatureRouter.swift"

  cat > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Chat.swift" <<'EOF'
import SwiftUI
struct ModelPickerSheet: View { var body: some View { List { Text("m") }.searchable(text: .constant("")).toolbar { HCSheetClose {} } } }
struct ChatStub: View { var body: some View { Text("c").onScrollGeometryChange(for: Int.self, of: { _ in 0 }, action: { _, _ in }); HCApprovalCard(); HCTaskRows(); EmptyView().fileImporter() } }
EOF
  cat > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Platform/Platform.swift" <<'EOF'
import SwiftUI
struct PlatformHubView: View { var body: some View { List { Text("p") } } }
struct AppearanceSettingsView: View { var body: some View { Form { Text("a") } } }
struct MemoryFeatureView: View { var body: some View { List { Text("m") } } }
struct MonitorFeatureView: View { var body: some View { List { Text("o") } } }
EOF
  printf 'import SwiftUI\nstruct ServerLoginView: View { var body: some View { Form { Text("l") } } }\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Auth/Login.swift"
  printf 'import SwiftUI\nstruct AgentsFeatureView: View { var body: some View { List { Text("a") } } }\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Agents/Agents.swift"
  printf 'import SwiftUI\nstruct AutomationsFeatureView: View { var body: some View { List { Text("u") } } }\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Automations/Automations.swift"
  printf 'import SwiftUI\nstruct ShellStub: View { var body: some View { List { Text("s").hcDirectoryRowActions(for: .session) }.searchable(text: .constant("")).overlay { HCToastCapsule() } } }\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/Shell.swift"
  cat > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift" <<'EOF'
import Foundation
final class AppStore {
    // MARK: - Core State
    var count = 0
}
EOF
  printf 'import SwiftUI\nimport HappyClawKit\nstruct ShareStub {}\n' > "$tmp/Apps/ShareExtension/Sources/Share.swift"
  printf 'import SwiftUI\nimport WidgetKit\nimport ActivityKit\nimport AppIntents\nimport HappyClawKit\nimport HappyClawCore\nstruct WidgetStub {}\n' > "$tmp/Apps/Widgets/Sources/Widget.swift"
  printf 'import Foundation\nimport ActivityKit\nimport AppIntents\nimport HappyClawKit\nimport HappyClawCore\nstruct IOSSharedStub {}\n' > "$tmp/Apps/iOS/Shared/SharedStub.swift"
  printf 'import SwiftUI\nstruct SceneStub {}\n' > "$tmp/Apps/Shared/Scene.swift"
  cat > "$tmp/Apps/iOS/Sources/AppStub.swift" <<'EOF'
import SwiftUI
#if os(iOS)
let platformTag = "ios"
#endif
EOF

  printf 'file\tAppStore.swift\t#83\tStub\nmark\tAppStore.swift\t// MARK: - Core State\t#83\n' > "$tmp/ci/state-owners.txt"
  cat > "$tmp/ci/architecture-baseline.txt" <<'EOF'
metric appstore_lines 10
metric appstore_external_ext_lines 4
metric shared_app_data_lines 3
metric unguarded_json_serialization 0
metric env_appstore_views 0
metric row_inline_openurl_env 0
metric uikit_navigation_split_views 0
metric plain_button_liquid_glass 0
metric root_shell_blur_modifiers 0
metric feature_raw_shadows 0
metric feature_hardcoded_palette_colors 0
metric is_demo_mode 0
metric is_current_generation 0
metric view_api_client 0
metric task_detached_calls 0
metric test_sleep_calls 0
if_os Apps/iOS/Sources 1
EOF

  # Each assertion checks a snapshot of the fixture as it is at that point, in the background, so
  # the cases (about half a second each) run side by side; results are checked once all have run.
  local assertions=0 running=0 snaps jobs
  snaps="$(mktemp -d)"
  _SELF_TEST_SNAPS="$snaps"
  jobs="${HC_ARCH_GUARD_SELF_TEST_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
  case "$jobs" in ''|*[!0-9]*|0) jobs=4 ;; esac
  [ "$jobs" -le 8 ] || jobs=8
  run_case() {
    local kind="$1" name="$2" expect="${3:-}" d
    assertions=$((assertions + 1))
    d="$snaps/$assertions"
    mkdir "$d"
    cp -R "$tmp/." "$d/root"
    printf '%s' "$kind" > "$d/kind"
    printf '%s' "$name" > "$d/name"
    printf '%s' "$expect" > "$d/expect"
    ( rc=0; HC_ARCH_GUARD_ROOT="$d/root" bash "$SCRIPT_PATH" > "$d/out" 2>&1 || rc=$?
      echo "$rc" > "$d/rc"; rm -rf "$d/root" ) &
    running=$((running + 1))
    if [ "$running" -ge "$jobs" ]; then wait; running=0; fi
  }
  assert_pass() { run_case pass "$1"; }
  assert_fail() { run_case fail "$1" "$2"; }
  check_cases() {
    local i d rc name failed=0
    wait
    for ((i = 1; i <= assertions; i++)); do
      d="$snaps/$i"
      rc="$(cat "$d/rc" 2>/dev/null || echo missing)"
      name="$(cat "$d/name")"
      if [ "$rc" = missing ]; then
        echo "SELF-TEST FAIL ($name): the guard run did not finish" >&2
        failed=1
      elif [ "$(cat "$d/kind")" = pass ]; then
        if [ "$rc" != 0 ]; then
          echo "SELF-TEST FAIL ($name): expected guard to pass" >&2
          cat "$d/out" >&2
          failed=1
        fi
      elif [ "$rc" = 0 ]; then
        echo "SELF-TEST FAIL ($name): expected guard to fail" >&2
        failed=1
      elif ! grep -qF -- "$(cat "$d/expect")" "$d/out"; then
        echo "SELF-TEST FAIL ($name): expected error containing '$(cat "$d/expect")', got: $(cat "$d/out")" >&2
        failed=1
      fi
    done
    [ "$failed" -eq 0 ] || exit 1
  }

  local extra="$tmp/Apps/Shared/Extra.swift" registry="$tmp/ci/appstore-ext-owners.txt"
  local data="$tmp/Apps/Shared/HCSharedAppData.swift" baseline="$tmp/ci/architecture-baseline.txt"
  cat > "$extra" <<'EOF'
extension AppStore: Sink {
  struct Nested { let brace = "}" }
  /* } /* } */ } */ func f() { } // }
}
extension HCSharedAppData {}
EOF
  cat > "$data" <<'EOF'
final class HCSharedAppData {
}
enum HCCacheBounds { case unrelated }
struct Neighbor {}
// extension AppStore {}
let text = "extension HCSharedAppData {}"
EOF
  printf 'Apps/Shared/Extra.swift\t#83\n' > "$registry"
  assert_pass "valid baseline fixture"
  : > "$registry"
  assert_fail "unlisted extension" "unlisted ['Apps/Shared/Extra.swift']"
  printf 'Apps/Shared/Extra.swift\t#83\nApps/Shared/Scene.swift\t#83\n' > "$registry"
  assert_fail "stale extension" "stale ['Apps/Shared/Scene.swift']"
  printf 'Apps/Shared/Extra.swift\t#83\n' > "$registry"
  printf 'extension HCSharedAppData {}\n' > "$tmp/Apps/Shared/Unlisted.swift"
  assert_fail "unlisted shared data extension" "unlisted ['Apps/Shared/Unlisted.swift']"
  rm "$tmp/Apps/Shared/Unlisted.swift"
  printf 'extension AppStore {}\n' > "$tmp/Apps/Shared/AppStore+Sneaky.swift"
  assert_fail "AppStore-prefixed extension under Apps must be registered and counted" "unlisted ['Apps/Shared/AppStore+Sneaky.swift']"
  printf 'Apps/Shared/Extra.swift\t#83\nApps/Shared/AppStore+Sneaky.swift\t#83\n' > "$registry"
  assert_fail "AppStore-prefixed extension under Apps counts toward appstore_external_ext_lines" "metric appstore_external_ext_lines = 5, baseline 4"
  rm "$tmp/Apps/Shared/AppStore+Sneaky.swift"
  printf 'Apps/Shared/Extra.swift\t#83\n' > "$registry"
  printf 'extension HappyClawFeatures.AppStore.Nested {}\n' > "$tmp/Apps/Shared/Nested.swift"
  assert_pass "module-qualified nested AppStore type extension is ignored"
  printf 'extension HappyClawFeatures.AppStore {}\n' > "$tmp/Apps/Shared/Nested.swift"
  assert_fail "module-qualified AppStore extension must be registered and counted" "unlisted ['Apps/Shared/Nested.swift']"
  rm "$tmp/Apps/Shared/Nested.swift"
  cp "$baseline" "$tmp/before_crlf"
  awk '{printf "%s\r\n", $0}' "$tmp/before_crlf" > "$baseline"
  assert_fail "CRLF baseline is rejected" "contains CR/CRLF line endings"
  mv "$tmp/before_crlf" "$baseline"
  cp "$extra" "$tmp/original"
  printf 'extension AppStore {}\n' >> "$extra"
  assert_fail "external AppStore growth" "metric appstore_external_ext_lines = 5, baseline 4"
  cp "$baseline" "$tmp/before"
  if HC_ARCH_GUARD_ROOT="$tmp" bash "$SCRIPT_PATH" --tighten > "$tmp/log" 2>&1 ||
      ! grep -qF 'Refusing to tighten' "$tmp/log" || ! cmp -s "$baseline" "$tmp/before"; then
    echo "SELF-TEST FAIL: --tighten must refuse growth without writing" >&2
    exit 1
  fi
  cp "$tmp/original" "$extra"
  printf 'extension HCSharedAppData {}\n' >> "$extra"
  assert_fail "shared data growth" "metric shared_app_data_lines = 4, baseline 3"
  mv "$tmp/original" "$extra"
  HC_ARCH_GUARD_ROOT="$tmp" bash "$SCRIPT_PATH" --tighten > "$tmp/log"
  grep -qx 'metric appstore_lines 5' "$baseline"
  grep -qx 'metric appstore_external_ext_lines 4' "$baseline"
  grep -qx 'metric shared_app_data_lines 3' "$baseline"
  mv "$tmp/before" "$baseline"

  local core="$tmp/Packages/HappyClawCore/Sources/HappyClawCore/UI.swift"
  local session="$tmp/Packages/HappyClawSession/Sources/HappyClawSession/UI.swift"
  printf 'let quote = #/"/#\n#if canImport(UIKit)\n#endif\n' > "$core"
  assert_fail "UI directive after extended regex" "UI.swift:2: forbidden UI canImport directive"
  printf 'let broken = "unclosed\nextension AppStore {}\n' > "$core"
  assert_fail "unclosed string before extension" "UI.swift: unclosed string literal"
  cat > "$core" <<'EOF'
let nested = "\(match(##/"/##, #"text"#))"
let pattern = #/
#if canImport(UIKit)
/#
// #if canImport(UIKit)
/*
#elseif canImport(AppKit)
*/
let s = "#if canImport(UIKit)"
let block = """
#if canImport(AppKit)
"""
#if DEBUG // canImport(UIKit)
#endif
EOF
  assert_pass "ignore UI conditions inside comments and strings"
  printf '#if !canImport(UIKit)\n#endif\n' >> "$core"
  assert_fail "Core negated UIKit" "forbidden UI canImport directive"
  printf '#if canImport(UIKit, _version: 17.0)\n#endif\n' > "$core"
  assert_fail "Core version-qualified UIKit" "forbidden UI canImport directive"
  rm "$core"
  printf '#if os(iOS) && canImport(UIKit)\n#endif\n' > "$session"
  assert_fail "Session compound UIKit" "forbidden UI canImport directive"
  printf '#if DEBUG\n#elseif canImport(AppKit, _version: 14.0) || DEBUG\n#endif\n' > "$session"
  assert_fail "Session version-qualified compound AppKit" "forbidden UI canImport directive"
  rm "$session"

  local json="$tmp/Packages/HappyClawKit/Sources/HappyClawKit/JSON.swift"
  cat > "$json" <<'EOF'
// JSONSerialization.data(withJSONObject: obj)
let example = "JSONSerialization.data(withJSONObject: obj)"
/* JSONSerialization.data(withJSONObject: obj) */
EOF
  assert_pass "ignore JSON calls in comments and strings"
  cat >> "$json" <<'EOF'
guard let obj, JSONSerialization.isValidJSONObject(obj),
      let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
if JSONSerialization.isValidJSONObject(obj) {
    return try JSONSerialization.data(withJSONObject: obj)
}
guard JSONSerialization.isValidJSONObject(obj) else { return }
return try JSONSerialization.data(withJSONObject: obj)
EOF
  assert_pass "same condition, if body and preceding guard validate JSON"
  cat > "$json" <<'EOF'
if JSONSerialization.isValidJSONObject(obj) == false {
    return try JSONSerialization.data(withJSONObject: obj)
}
EOF
  assert_fail "inverted JSON validation" "metric unguarded_json_serialization = 1, baseline 0"
  cat > "$json" <<'EOF'
guard JSONSerialization.isValidJSONObject(obj) else { return }
obj = other
return try JSONSerialization.data(withJSONObject: obj)
EOF
  assert_fail "reassigned JSON operand after guard" "metric unguarded_json_serialization = 1, baseline 0"
  cat > "$json" <<'EOF'
if JSONSerialization.isValidJSONObject(obj) {
    let obj = other
    return try JSONSerialization.data(withJSONObject: obj)
}
EOF
  assert_fail "shadowed JSON operand in if body" "metric unguarded_json_serialization = 1, baseline 0"
  cat > "$json" <<'EOF'
guard JSONSerialization.isValidJSONObject(obj) else { return }
one()
two()
three()
four()
five()
// if JSONSerialization.isValidJSONObject(obj) {
let fake = "guard JSONSerialization.isValidJSONObject(obj) else { return }"
if JSONSerialization.isValidJSONObject(other) {
    return try JSONSerialization.data(withJSONObject: obj)
}
EOF
  assert_fail "distant, commented, quoted or unrelated JSON validation" "metric unguarded_json_serialization = 1, baseline 0"
  rm "$json"


  # 1. Foundation target allowlists (Kit, Core, Diagnostics, DesignTokens, DesignSystem) & attribute bypasses
  printf 'import SwiftUI\n' > "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/BadUI.swift"
  assert_fail "HappyClawKit SwiftUI import" "Import boundary violation in HappyClawKit"
  rm -f "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/BadUI.swift"

  printf 'import SherpaOnnx\n' > "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/BadASR.swift"
  assert_fail "HappyClawKit SherpaOnnx import" "Import boundary violation in HappyClawKit"
  rm -f "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/BadASR.swift"

  printf 'import MetricKit\n' > "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/BadDiag.swift"
  assert_fail "HappyClawKit MetricKit import" "Import boundary violation in HappyClawKit"
  rm -f "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/BadDiag.swift"

  printf 'import Foundation\nlet hook = NSSetUncaughtExceptionHandler\n' > "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/BadExc.swift"
  assert_fail "HappyClawKit uncaught exception handler" "Uncaught exception handler belongs in HappyClawDiagnostics"
  rm -f "$tmp/Packages/HappyClawKit/Sources/HappyClawKit/BadExc.swift"

  printf 'import SwiftUI\n' > "$tmp/Packages/HappyClawCore/Sources/HappyClawCore/BadUI.swift"
  assert_fail "HappyClawCore SwiftUI import" "Import boundary violation in HappyClawCore"
  rm -f "$tmp/Packages/HappyClawCore/Sources/HappyClawCore/BadUI.swift"

  printf 'import SwiftUI\n' > "$tmp/Packages/HappyClawDiagnostics/Sources/HappyClawDiagnostics/BadUI.swift"
  assert_fail "HappyClawDiagnostics SwiftUI import" "Import boundary violation in HappyClawDiagnostics"
  rm -f "$tmp/Packages/HappyClawDiagnostics/Sources/HappyClawDiagnostics/BadUI.swift"

  printf 'import HappyClawKit\n' > "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens/BadBiz.swift"
  assert_fail "HappyClawDesignTokens business import" "Import boundary violation in HappyClawDesignTokens"
  rm -f "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens/BadBiz.swift"

  printf '@_exported import SwiftUI\n' > "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens/BadExport.swift"
  assert_fail "HappyClawDesignTokens @_exported SwiftUI import" "Import boundary violation in HappyClawDesignTokens"
  rm -f "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens/BadExport.swift"

  printf 'import HappyClawSession\n' > "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/BadSession.swift"
  assert_fail "HappyClawDesignSystem HappyClawSession import" "Import boundary violation in HappyClawDesignSystem"
  rm -f "$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/BadSession.swift"

  # 1b. HappyClawFeatureSupport forbids GRDB, HappyClawDemo, HappyClawVoice, HappyClawFeatures, and LocalStore writers
  printf 'import GRDB\n' > "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadGRDB.swift"
  assert_fail "HappyClawFeatureSupport GRDB import" "Import boundary violation in HappyClawFeatureSupport"
  rm -f "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadGRDB.swift"

  printf 'import HappyClawDemo\n' > "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadDemo.swift"
  assert_fail "HappyClawFeatureSupport HappyClawDemo import" "Import boundary violation in HappyClawFeatureSupport"
  rm -f "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadDemo.swift"

  printf 'import HappyClawVoice\n' > "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadVoice.swift"
  assert_fail "HappyClawFeatureSupport HappyClawVoice import" "Import boundary violation in HappyClawFeatureSupport"
  rm -f "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadVoice.swift"

  printf 'import HappyClawFeatures\n' > "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadFeatures.swift"
  assert_fail "HappyClawFeatureSupport HappyClawFeatures import" "Import boundary violation in HappyClawFeatureSupport"
  rm -f "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadFeatures.swift"

  printf 'import Foundation\nfunc bad(_ db: any DatabaseWriter) {}\n' > "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadDB.swift"
  assert_fail "HappyClawFeatureSupport DatabaseWriter access" "must not access LocalStore write facade"
  rm -f "$tmp/Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/BadDB.swift"

  # 1c. HappyClawChatUI forbids GRDB, HappyClawDemo, HappyClawVoice, HappyClawFeatures, LocalStore writers, and Task.sleep in Scroll
  printf 'import GRDB\n' > "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadGRDB.swift"
  assert_fail "HappyClawChatUI GRDB import" "Import boundary violation in HappyClawChatUI"
  rm -f "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadGRDB.swift"

  printf 'import HappyClawDemo\n' > "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadDemo.swift"
  assert_fail "HappyClawChatUI HappyClawDemo import" "Import boundary violation in HappyClawChatUI"
  rm -f "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadDemo.swift"

  printf 'import HappyClawVoice\n' > "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadVoice.swift"
  assert_fail "HappyClawChatUI HappyClawVoice import" "Import boundary violation in HappyClawChatUI"
  rm -f "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadVoice.swift"

  printf 'import HappyClawFeatures\n' > "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadFeatures.swift"
  assert_fail "HappyClawChatUI HappyClawFeatures import" "Import boundary violation in HappyClawChatUI"
  rm -f "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadFeatures.swift"

  printf 'import Foundation\nfunc bad(_ db: any DatabaseWriter) {}\n' > "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadDB.swift"
  assert_fail "HappyClawChatUI DatabaseWriter access" "must not access LocalStore write facade"
  rm -f "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/BadDB.swift"

  mkdir -p "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/Scroll"
  printf 'func wait() async { try? await Task.sleep(for: .milliseconds(100)) }\n' > "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/Scroll/Wait.swift"
  assert_fail "Task.sleep in HappyClawChatUI Scroll" "chat scroll code must wait on the injected clock"
  rm -rf "$tmp/Packages/HappyClawChatUI/Sources/HappyClawChatUI/Scroll"

  # 2. HappyClawSession forbids UI frameworks, HappyClawDemo, Swift 6 access/attribute bypasses, and #if/#elseif os(
  printf '@preconcurrency import SwiftUI\n' > "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadUI.swift"
  assert_fail "HappyClawSession @preconcurrency SwiftUI import" "Import boundary violation in HappyClawSession"
  rm -f "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadUI.swift"

  printf 'internal import HappyClawDemo\n' > "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadDemo.swift"
  assert_fail "HappyClawSession Swift 6 internal HappyClawDemo import" "Import boundary violation in HappyClawSession"
  rm -f "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadDemo.swift"

  printf 'import Foundation\n#if os(iOS)\nlet x = 1\n#endif\n' > "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadOS.swift"
  assert_fail "HappyClawSession #if os(" "HappyClawSession must not contain #if os("
  rm -f "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadOS.swift"

  printf 'import Foundation\n#if DEBUG\nlet a = 1\n#elseif os(macOS)\nlet b = 2\n#endif\n' > "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadElseIfOS.swift"
  assert_fail "HappyClawSession #elseif os(" "HappyClawSession must not contain #if os("
  rm -f "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadElseIfOS.swift"

  printf 'import Foundation\nlet u = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.test")\n' > "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadAppGroup.swift"
  assert_fail "HappyClawSession App Group container" "must not access App Group container"
  rm -f "$tmp/Packages/HappyClawSession/Sources/HappyClawSession/BadAppGroup.swift"

  # 3. Extensions and Apps/iOS/Shared enforce strict allowlists and write-facade isolation
  printf 'import HappyClawSession\n' > "$tmp/Apps/ShareExtension/Sources/BadShare.swift"
  assert_fail "ShareExtension HappyClawSession import" "Import boundary violation in ShareExtension"
  rm -f "$tmp/Apps/ShareExtension/Sources/BadShare.swift"

  printf 'import GRDB\n' > "$tmp/Apps/Widgets/Sources/BadWidget.swift"
  assert_fail "Widgets GRDB import" "Import boundary violation in Widgets"
  rm -f "$tmp/Apps/Widgets/Sources/BadWidget.swift"

  printf 'import HappyClawDesignTokens\n' > "$tmp/Apps/Widgets/Sources/BadWidgetTokens.swift"
  assert_fail "Widgets HappyClawDesignTokens import" "Import boundary violation in Widgets"
  rm -f "$tmp/Apps/Widgets/Sources/BadWidgetTokens.swift"

  printf 'import SwiftUI\n' > "$tmp/Apps/iOS/Shared/BadUI.swift"
  assert_fail "Apps/iOS/Shared SwiftUI import" "Import boundary violation in Apps/iOS/Shared"
  rm -f "$tmp/Apps/iOS/Shared/BadUI.swift"

  printf 'import Foundation\nfunc bad(_ db: any DatabaseWriter) {}\n' > "$tmp/Apps/iOS/Shared/BadDB.swift"
  assert_fail "Apps/iOS/Shared DatabaseWriter access" "must not access LocalStore write facade"
  rm -f "$tmp/Apps/iOS/Shared/BadDB.swift"

  # 4. Feature targets cannot access LocalStore write facade or import GRDB / sibling features / Voice (except ChatFeature)
  printf 'import SwiftUI\nfunc bad(_ db: any DatabaseWriter) {}\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/BadDB.swift"
  assert_fail "Feature DatabaseWriter access" "must not access LocalStore write facade"
  rm -f "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/BadDB.swift"

  mkdir -p "$tmp/Packages/SessionsFeature/Sources/SessionsFeature"
  printf 'import ChatFeature\n' > "$tmp/Packages/SessionsFeature/Sources/SessionsFeature/BadCross.swift"
  assert_fail "Sibling Feature package cross-import" "Cross-feature import forbidden"
  rm -rf "$tmp/Packages/SessionsFeature"

  mkdir -p "$tmp/Packages/HappyClawFeatures/Sources/SessionsFeature"
  printf 'import ChatFeature\n' > "$tmp/Packages/HappyClawFeatures/Sources/SessionsFeature/BadTargetCross.swift"
  assert_fail "Sibling Feature target cross-import" "Cross-feature import forbidden"
  printf 'import HappyClawVoice\n' > "$tmp/Packages/HappyClawFeatures/Sources/SessionsFeature/BadTargetCross.swift"
  assert_fail "Non-Chat Feature target HappyClawVoice import" "Import boundary violation in SessionsFeature"
  rm -rf "$tmp/Packages/HappyClawFeatures/Sources/SessionsFeature"

  # 5. Features/State owner table rejects unowned files/MARKs and malformed/duplicate/unknown/stale rows
  mkdir -p "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/Nested"
  printf 'import Foundation\nstruct Unowned {}\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/Nested/Unowned.swift"
  assert_fail "Unowned nested State file" "Unowned file in Features/State: Nested/Unowned.swift"
  rm -rf "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/Nested"

  printf '    // MARK: - Unowned Section\n' >> "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift"
  assert_fail "Unowned State MARK" "Unowned MARK in Features/State/AppStore.swift"
  sed '/Unowned Section/d' "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift" > "$tmp/appstore.tmp"
  mv "$tmp/appstore.tmp" "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift"

  local valid_owners
  valid_owners="$(cat "$tmp/ci/state-owners.txt")"

  printf 'file\tAppStore.swift\t83\tMissingHash\nmark\tAppStore.swift\t// MARK: - Core State\t#83\n' > "$tmp/ci/state-owners.txt"
  assert_fail "Invalid file owner issue ref" "Invalid file owner row"

  printf 'file\tAppStore.swift\t#83\tStub\nmark\tAppStore.swift\t// MARK: - Core State\tbad\n' > "$tmp/ci/state-owners.txt"
  assert_fail "Invalid mark owner issue ref" "Invalid mark owner row"

  printf '%s\nfile\tAppStore.swift\t#83\tDup\n' "$valid_owners" > "$tmp/ci/state-owners.txt"
  assert_fail "Duplicate file owner entry" "Duplicate file owner entry"

  printf '%s\nmark\tAppStore.swift\t// MARK: - Core State\t#83\n' "$valid_owners" > "$tmp/ci/state-owners.txt"
  assert_fail "Duplicate mark owner entry" "Duplicate mark owner entry"

  printf '%s\nother\tAppStore.swift\t#83\n' "$valid_owners" > "$tmp/ci/state-owners.txt"
  assert_fail "Unknown owner record kind" "Unknown record kind"

  printf '%s\nfile\tGhost.swift\t#83\tStale\n' "$valid_owners" > "$tmp/ci/state-owners.txt"
  assert_fail "Stale file owner entry" "Stale file entry in ci/state-owners.txt: Ghost.swift"

  printf '%s\nmark\tAppStore.swift\t// MARK: - Ghost\t#83\n' "$valid_owners" > "$tmp/ci/state-owners.txt"
  assert_fail "Stale mark owner entry" "Stale MARK entry in ci/state-owners.txt: AppStore.swift :: // MARK: - Ghost"

  printf '%s\n' "$valid_owners" > "$tmp/ci/state-owners.txt"

  # 6. #if os( / #elseif os( per-directory baseline rejects growth, new directories, and zero-if-os App directories
  printf '#if DEBUG\nlet x = 1\n#elseif os(macOS)\nlet y = 2\n#endif\n' >> "$tmp/Apps/iOS/Sources/AppStub.swift"
  assert_fail "#elseif os( exceeds directory baseline" "if_os Apps/iOS/Sources = 2, baseline 1"
  cat > "$tmp/Apps/iOS/Sources/AppStub.swift" <<'EOF'
import SwiftUI
#if os(iOS)
let platformTag = "ios"
#endif
EOF

  printf '#if os(iOS)\nlet w = 1\n#endif\n' >> "$tmp/Apps/Widgets/Sources/Widget.swift"
  assert_fail "Apps/Widgets #if os(" "Apps/Widgets must not contain #if os("
  printf 'import SwiftUI\nimport WidgetKit\nimport ActivityKit\nimport AppIntents\nimport HappyClawKit\nimport HappyClawCore\nstruct WidgetStub {}\n' > "$tmp/Apps/Widgets/Sources/Widget.swift"

  printf '#if os(iOS)\nlet s = 1\n#endif\n' >> "$tmp/Apps/Shared/Scene.swift"
  assert_fail "Apps/Shared #if os(" "Apps/Shared must not contain #if os("
  printf 'import SwiftUI\nstruct SceneStub {}\n' > "$tmp/Apps/Shared/Scene.swift"

  printf '#if os(iOS)\nlet shared = 1\n#endif\n' >> "$tmp/Apps/iOS/Shared/SharedStub.swift"
  assert_fail "Apps/iOS/Shared #if os(" "Apps/iOS/Shared must not contain #if os("
  printf 'import Foundation\nimport ActivityKit\nimport AppIntents\nimport HappyClawKit\nimport HappyClawCore\nstruct IOSSharedStub {}\n' > "$tmp/Apps/iOS/Shared/SharedStub.swift"

  printf '#if os(iOS)\nlet z = 1\n#endif\n' >> "$tmp/Packages/HappyClawCore/Sources/HappyClawCore/Core.swift"
  assert_fail "#if os( in unbaselined directory" "Packages/HappyClawCore/Sources/HappyClawCore has 1 '#if os('"
  printf 'import Foundation\nimport HappyClawKit\npublic struct CoreStub {}\n' > "$tmp/Packages/HappyClawCore/Sources/HappyClawCore/Core.swift"

  # 7. Process-level entry start(store:) and static weak var store are forbidden; Stage 1 (#82/#140) guards
  printf 'func boot() { start(store: nil) }\n' >> "$tmp/Apps/Shared/Scene.swift"
  assert_fail "Forbidden start(store:)" "start(store:) is forbidden"
  printf 'import SwiftUI\nstruct SceneStub {}\n' > "$tmp/Apps/Shared/Scene.swift"

  printf 'static weak var store: AppStore?\n' >> "$tmp/Apps/Shared/Scene.swift"
  assert_fail "Forbidden static weak var store" "static weak var store is forbidden"
  printf 'import SwiftUI\nstruct SceneStub {}\n' > "$tmp/Apps/Shared/Scene.swift"

  printf 'func old() { retireIdentity() }\n' >> "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift"
  assert_fail "Forbidden retireIdentity" "retireIdentity is gone"
  sed '/retireIdentity/d' "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift" > "$tmp/appstore.tmp"
  mv "$tmp/appstore.tmp" "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift"

  printf 'func oldClone() { makeWindowStore() }\n' >> "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift"
  assert_fail "Forbidden makeWindowStore" "makeWindowStore is gone"
  sed '/makeWindowStore/d' "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift" > "$tmp/appstore.tmp"
  mv "$tmp/appstore.tmp" "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift"

  # 7b. Chat scrolling is owned by ChatScrollController (#84): no remount generation, no wall-clock sleeps.
  printf 'struct V { var scrollSurfaceGeneration = 0 }\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Remount.swift"
  assert_fail "Forbidden scrollSurfaceGeneration" "scrollSurfaceGeneration is gone"
  rm -f "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Remount.swift"
  mkdir -p "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Scroll"
  printf 'func wait() async { try? await Task.sleep(for: .milliseconds(100)) }\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Scroll/Wait.swift"
  assert_fail "Task.sleep in chat scroll code" "chat scroll code must wait on the injected clock"
  rm -f "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Scroll/Wait.swift"
  printf 'func wait() async { try? await Task.sleep(nanoseconds: 1) }\n' > "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/ChatFeatureView+Wait.swift"
  assert_fail "Task.sleep in ChatFeatureView" "chat scroll code must wait on the injected clock"
  rm -f "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/ChatFeatureView+Wait.swift"

  printf 'func bg() { _ = Task.detached { } }\n' >> "$tmp/Apps/Shared/Scene.swift"
  assert_fail "Task.detached exceeds baseline" "metric task_detached_calls = 1, baseline 0"
  printf 'import SwiftUI\n// Mentioning Task.detached in a comment is allowed\nstruct SceneStub {}\n' > "$tmp/Apps/Shared/Scene.swift"
  assert_pass "Task.detached inside comment is ignored"
  printf 'import SwiftUI\nstruct SceneStub {}\n' > "$tmp/Apps/Shared/Scene.swift"

  printf 'let k = "hc.sync.legacyResume"\n' >> "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift"
  assert_fail "Forbidden hc.sync.legacyResume" "hc.sync.legacyResume / LegacyResumeHandlers are gone"
  sed '/hc.sync.legacyResume/d' "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift" > "$tmp/appstore.tmp"
  mv "$tmp/appstore.tmp" "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift"

  printf '@Environment(\\.scenePhase) private var phase\n' >> "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/Shell.swift"
  assert_fail "@Environment(\\.scenePhase) outside HappyClawSceneView" "only Apps/Shared/HappyClawSceneView.swift may observe @Environment(\\.scenePhase)"
  sed '/scenePhase/d' "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/Shell.swift" > "$tmp/shell.tmp"
  mv "$tmp/shell.tmp" "$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/Shell.swift"

  # 8. R0-7.1: Task.sleep / Thread.sleep / sleep( calls in */Tests/ may only decrease
  local clean_stub_test
  clean_stub_test="$(cat "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift")"
  printf '@Test func slow() async { try? await Task.sleep(for: .milliseconds(1)) }\n' >> "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"
  assert_fail "Task.sleep in unit tests exceeds baseline" "metric test_sleep_calls = 1, baseline 0"
  printf '%s\n' "$clean_stub_test" > "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"

  printf '@Test func slowPosix() { sleep(1) }\n' >> "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"
  assert_fail "POSIX sleep( in unit tests exceeds baseline" "metric test_sleep_calls = 1, baseline 0"
  printf '%s\n' "$clean_stub_test" > "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"

  printf '@Test func slowThread() { Thread.sleep(forTimeInterval: 0.1) }\n' >> "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"
  assert_fail "Thread.sleep in unit tests exceeds baseline" "metric test_sleep_calls = 1, baseline 0"
  printf '%s\n' "$clean_stub_test" > "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"

  printf '// Mentioning Task.sleep(for: .seconds(1)) in a comment is allowed\n' >> "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"
  assert_pass "Task.sleep inside comment is ignored"
  printf '%s\n' "$clean_stub_test" > "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"

  # 9. R0-7.2: withKnownIssue in tests requires an explicit #<issue> reference
  printf '@Test func unreferenced() { withKnownIssue("missing issue ref") {} }\n' >> "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"
  assert_fail "withKnownIssue without issue reference" "withKnownIssue without an issue reference"
  printf '%s\n' "$clean_stub_test" > "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"

  printf '@Test func inlineRef() { withKnownIssue("tracked in #999") {} }\n' >> "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"
  assert_pass "withKnownIssue with inline issue reference"
  printf '%s\n' "$clean_stub_test" > "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"

  printf '// Tracked in #999\n@Test func commentRef() { withKnownIssue("known bug") {} }\n' >> "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"
  assert_pass "withKnownIssue with preceding comment issue reference"
  printf '%s\n' "$clean_stub_test" > "$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests/StubTests.swift"

  # One awk reads many files: comment and lookahead state must not carry from one file to the next.
  local t="$tmp/Packages/HappyClawKit/Tests/HappyClawKitTests"
  printf '/* unclosed comment at the end of a file\n' > "$t/ZZA.swift"
  printf '@Test func real() async { try? await Task.sleep(for: .seconds(1)) }\n' > "$t/ZZB.swift"
  assert_fail "unclosed /* does not hide the next test file" "metric test_sleep_calls = 1, baseline 0"
  printf '@Test func last() {\n  withKnownIssue(\n' > "$t/ZZA.swift"
  printf '// #123\n  "on the next file"\n) {}\n}\n' > "$t/ZZB.swift"
  assert_fail "withKnownIssue lookahead stops at the end of its file" "withKnownIssue without an issue reference"
  rm -f "$t/ZZA.swift" "$t/ZZB.swift"
  printf '/* unclosed comment at the end of a file\n' > "$tmp/Apps/Shared/ZZA.swift"
  printf 'func bg() { _ = Task.detached { } }\n' > "$tmp/Apps/Shared/ZZB.swift"
  assert_fail "unclosed source comment fails closed" "Apps/Shared/ZZA.swift: unclosed block comment"
  printf 'let marker = "/*"\n' > "$tmp/Apps/Shared/ZZA.swift"
  assert_fail "comment marker in a string does not hide the next source file" "metric task_detached_calls = 1, baseline 0"
  rm -f "$tmp/Apps/Shared/ZZA.swift" "$tmp/Apps/Shared/ZZB.swift"

  # 10. FLP-493: @Environment(AppStore.self) and row-level inline .environment(\.openURL) guards
  local row_file="$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/SampleMessageRow.swift"
  local list_file="$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/SampleListPresenter.swift"
  cat > "$row_file" <<'EOF'
import SwiftUI
struct SampleMessageRow: View {
    @Environment(AppStore.self) private var store
    var body: some View { Text("row") }
}
EOF
  assert_fail "@Environment(AppStore.self) exceeds baseline" "metric env_appstore_views = 1, baseline 0"
  cat > "$row_file" <<'EOF'
import SwiftUI
struct SampleMessageRow: View {
    @Environment( HappyClawFeatures.AppStore.self ) private var store
    var body: some View { Text("row") }
}
EOF
  assert_fail "module-qualified @Environment(AppStore.self) exceeds baseline" "metric env_appstore_views = 1, baseline 0"
  cat > "$row_file" <<'EOF'
import SwiftUI
// @Environment(AppStore.self) in comment is ignored
struct SampleMessageRow: View {
    let hint = "@Environment(AppStore.self) and .environment(\\.openURL)"
    var body: some View { Text(hint) }
}
EOF
  assert_pass "@Environment(AppStore.self) and openURL inside comments/strings are ignored"
  cat > "$row_file" <<'EOF'
import SwiftUI
struct SampleMessageRow: View {
    var body: some View {
        Text("row")
            .environment(\.openURL, OpenURLAction { _ in .handled })
    }
}
EOF
  assert_fail "row file inline .environment(\\.openURL) exceeds baseline" "metric row_inline_openurl_env = 1, baseline 0"
  rm -f "$row_file"

  cat > "$list_file" <<'EOF'
import SwiftUI
struct SampleRowActionPresenter: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { _ in .handled })
    }
}
EOF
  assert_pass "list-level presenter .environment(\\.openURL) is allowed"
  cat > "$list_file" <<'EOF'
import SwiftUI
struct InlineMessageRow: View {
    var body: some View {
        Text("row")
            .environment(\.openURL, OpenURLAction { _ in .handled })
    }
}
EOF
  assert_fail "row struct inside non-Row file inline .environment(\\.openURL) exceeds baseline" "metric row_inline_openurl_env = 1, baseline 0"
  rm -f "$list_file"

  # 11. FLP-515: Design System static monotonic guards (5 metrics)
  local ds_probe="$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/DesignProbe.swift"
  local mac_probe="$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/MacSplitProbe.swift"
  local shell_probe="$tmp/Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/ShellDesignProbe.swift"
  local ds_pkg_probe="$tmp/Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/DSProbe.swift"

  # 11a. uikit_navigation_split_views
  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct BadSplit: View { var body: some View { NavigationSplitView { Text("a") } detail: { Text("b") } } }
EOF
  assert_fail "UIKit NavigationSplitView exceeds baseline" "metric uikit_navigation_split_views = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
func makeSplit() -> Any { UISplitViewController(style: .doubleColumn) }
EOF
  assert_fail "UIKit UISplitViewController instantiation exceeds baseline" "metric uikit_navigation_split_views = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import UIKit
func makeInferredSplits(flag: Bool) -> UISplitViewController {
    let first: UISplitViewController = .init(style: .doubleColumn)
    let unrelatedClosure: () -> Int = { return .init() }
    _ = (first, unrelatedClosure)
    if flag {
        return .init(style: .doubleColumn)
    }
    return .init(style: .tripleColumn)
}
func safeSplitMemberAndDefaultParam(
    split: UISplitViewController,
    mode: UISplitViewController.DisplayMode = .init(rawValue: 0)!,
    extra: Int = .init()
) {
    let localMode: UISplitViewController.DisplayMode = .init(rawValue: 0)!
    _ = (split, mode, extra, localMode)
}
EOF
  assert_fail "type-inferred UISplitViewController .init( matches only real SplitView inits" "metric uikit_navigation_split_views = 3, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
final class CustomSplit: UISplitViewController {}
EOF
  assert_fail "UIKit UISplitViewController subclass exceeds baseline" "metric uikit_navigation_split_views = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct ElseUIKitSplit: View {
    var body: some View {
        #if canImport(AppKit)
        Text("mac")
        #else
        NavigationSplitView { Text("a") } detail: { Text("b") }
        #endif
    }
}
EOF
  assert_fail "NavigationSplitView in #else of canImport(AppKit) exceeds baseline" "metric uikit_navigation_split_views = 1, baseline 0"

  cat > "$mac_probe" <<'EOF'
import SwiftUI
struct MacSplitProbe: View { var body: some View { NavigationSplitView { Text("a") } detail: { Text("b") } } }
EOF
  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct SafeMacBranches: View {
    weak var existing: UISplitViewController?
    // NavigationSplitView { Text("comment") }
    let doc = "UISplitViewController(style: .doubleColumn)"
    var body: some View {
        #if canImport(AppKit)
        NavigationSplitView { Text("a") } detail: { Text("b") }
        #endif
        #if !canImport(UIKit)
        NavigationSplitView { Text("c") } detail: { Text("d") }
        #endif
        #if canImport(UIKit)
        Text("ios")
        #else
        NavigationSplitView { Text("e") } detail: { Text("f") }
        #endif
    }
}
EOF
  assert_pass "Mac*.swift, AppKit/!UIKit branches, type annotations and comments are excluded from uikit_navigation_split_views"
  rm -f "$mac_probe" "$ds_probe"

  local ios_app_probe="$tmp/Apps/iOS/Sources/SplitAppProbe.swift"
  cat > "$ios_app_probe" <<'EOF'
import UIKit
func badAppSplit() -> Any { UISplitViewController(style: .doubleColumn) }
EOF
  assert_fail "Apps/iOS UISplitViewController exceeds baseline" "metric uikit_navigation_split_views = 1, baseline 0"
  rm -f "$ios_app_probe"

  # 11b. plain_button_liquid_glass
  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlass1: View {
    var body: some View {
        Button("Tap") {}
            .buttonStyle(.plain)
            .padding(4)
            .hcLiquidGlass(in: Capsule(), interactive: true)
    }
}
EOF
  assert_fail "plain buttonStyle followed by hcLiquidGlass exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassQualifiedPlainStyle: View {
    var body: some View {
        Button("A") {}
            .buttonStyle(SwiftUI.PlainButtonStyle())
            .hcLiquidGlass(in: Capsule(), interactive: true)
        Button("B") {}
            .buttonStyle(PlainButtonStyle.init())
            .hcLiquidGlass(in: Capsule(), interactive: true)
        Button("C") {}
            .buttonStyle(SwiftUI.PlainButtonStyle.plain)
            .hcLiquidGlass(in: Capsule(), interactive: true)
    }
}
EOF
  assert_fail "qualified and explicit PlainButtonStyle forms with hcLiquidGlass exceed baseline" "metric plain_button_liquid_glass = 3, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassIndentedPP: View {
    var body: some View {
        Button("Tap") {}
            .buttonStyle(.plain)
            #if DEBUG
            .hcLiquidGlass(in: Capsule(), interactive: true)
            #endif
    }
}
EOF
  assert_fail "indented #if between plain buttonStyle and hcLiquidGlass exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlass2: View {
    var body: some View {
        Button("Tap") {}
            .hcLiquidGlass(in: Capsule(), interactive: true)
            .accessibilityLabel("Tap")
            .buttonStyle(.plain)
    }
}
EOF
  assert_fail "hcLiquidGlass followed by plain buttonStyle exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassLabel: View {
    var body: some View {
        Button { } label: {
            Image(systemName: "plus")
                .hcLiquidGlass(in: Circle(), interactive: true)
        }
        .buttonStyle(.plain)
    }
}
EOF
  assert_fail "Button label hcLiquidGlass with plain buttonStyle exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassParenButtonLabel: View {
    var body: some View {
        Button(action: {}, label: {
            Text("Go").hcLiquidGlass(in: Capsule(), interactive: true)
        })
        .buttonStyle(.plain)
    }
}
EOF
  assert_fail "parenthesized Button label hcLiquidGlass with plain buttonStyle exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassParenMenuLabel: View {
    var body: some View {
        Menu(content: { Text("Item") }, label: {
            Image(systemName: "ellipsis").hcLiquidGlass(in: Circle(), interactive: true)
        })
        .buttonStyle(.plain)
    }
}
EOF
  assert_fail "parenthesized Menu label hcLiquidGlass with plain buttonStyle exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassQualifiedButtonLabel: View {
    var body: some View {
        SwiftUI.Button(action: {}, label: {
            Text("Go").hcLiquidGlass(in: Capsule(), interactive: true)
        })
        .buttonStyle(.plain)
    }
}
EOF
  assert_fail "SwiftUI-qualified Button label hcLiquidGlass with plain buttonStyle exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassTrailingMenuLabel: View {
    var body: some View {
        Menu(content: { Text("Item") }) {
            Text("More").hcLiquidGlass(in: Capsule(), interactive: true)
        }
        .buttonStyle(.plain)
        SwiftUI.Menu(content: { Text("Item2") }) {
            Text("More2").hcLiquidGlass(in: Capsule(), interactive: true)
        }
        .buttonStyle(.plain)
    }
}
EOF
  assert_fail "Menu single trailing label closure with plain buttonStyle exceeds baseline" "metric plain_button_liquid_glass = 2, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassExplicitInit: View {
    var body: some View {
        Button.init(action: {}, label: {
            Text("Go").hcLiquidGlass(in: Capsule(), interactive: true)
        })
        .buttonStyle(.plain)
        SwiftUI.Menu.init(content: { Text("Item") }) {
            Text("More").hcLiquidGlass(in: Capsule(), interactive: true)
        }
        .buttonStyle(.plain)
    }
}
EOF
  assert_fail "explicit Button.init / Menu.init label hcLiquidGlass with plain buttonStyle exceeds baseline" "metric plain_button_liquid_glass = 2, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FakeGlassSamePlatformLabel: View {
    var body: some View {
        Button { } label: {
            #if canImport(UIKit)
            Image(systemName: "plus").hcLiquidGlass(in: Circle(), interactive: true)
            #endif
        }
        #if canImport(UIKit)
        .buttonStyle(.plain)
        #endif
    }
}
EOF
  assert_fail "same-platform label hcLiquidGlass with plain buttonStyle exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct RecursiveGlassStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.glass)
    }
}
EOF
  assert_fail "recursive ButtonStyle(.glass) exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct RecursiveProminentStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.glassProminent)
    }
}
EOF
  assert_fail "recursive PrimitiveButtonStyle(.glassProminent) exceeds baseline" "metric plain_button_liquid_glass = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct LegitGlassContainer: View {
    var body: some View {
        HStack {
            Button("Clear") {}
                .buttonStyle(.plain)
        }
        .hcLiquidGlass(in: Capsule(), interactive: true)
    }
}
struct MutuallyExclusiveBranches: View {
    var body: some View {
        Button("Branch") {}
            #if DEBUG
            .buttonStyle(.plain)
            #else
            .hcLiquidGlass(in: Capsule(), interactive: true)
            #endif
        Button { } label: {
            #if canImport(AppKit)
            Text("Mac").hcLiquidGlass(in: Capsule(), interactive: true)
            #else
            Text("iOS")
            #endif
        }
        #if canImport(UIKit)
        .buttonStyle(.plain)
        #endif
    }
}
struct LegitGlassModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.buttonStyle(.glass)
    }
}
EOF
  assert_pass "outer hcLiquidGlass container, mutually exclusive #if/#else branches, and ViewModifier .buttonStyle(.glass) are allowed"
  rm -f "$ds_probe"

  # 11c. root_shell_blur_modifiers
  cat > "$shell_probe" <<'EOF'
import SwiftUI
struct BlurredShell: View {
    var body: some View { Text("root").blur(radius: 6) }
}
EOF
  assert_fail "Shell .blur(radius:) exceeds baseline" "metric root_shell_blur_modifiers = 1, baseline 0"

  cat > "$shell_probe" <<'EOF'
import SwiftUI
struct CleanShell: View {
    // Never attach .blur(radius: 6) on shell
    var body: some View { Text("root") }
}
EOF
  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct FeatureBlurAllowed: View {
    var body: some View { Text("preview").blur(radius: 6) }
}
EOF
  assert_pass "commented shell blur and non-Shell blur are allowed"
  rm -f "$shell_probe" "$ds_probe"

  # 11d. feature_raw_shadows
  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct ShadowCard: View {
    var body: some View { Text("card").shadow(color: .black, radius: 4, y: 2) }
}
EOF
  assert_fail "HappyClawFeatures raw .shadow( exceeds baseline" "metric feature_raw_shadows = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct CleanCard: View {
    // .shadow(radius: 4) in comment is ignored
    var body: some View { Text("card") }
}
EOF
  cat > "$ds_pkg_probe" <<'EOF'
import SwiftUI
public struct DSGlassFallback: View {
    public var body: some View { Text("ds").shadow(radius: 4) }
}
EOF
  assert_pass "commented feature shadow and DesignSystem shadow are allowed"
  rm -f "$ds_probe" "$ds_pkg_probe"

  # 11e. feature_hardcoded_palette_colors
  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct HardcodedColorView: View {
    var body: some View { Text("err").foregroundStyle(.red) }
}
EOF
  assert_fail "HappyClawFeatures .foregroundStyle(.red) exceeds baseline" "metric feature_hardcoded_palette_colors = 1, baseline 0"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct HardcodedColorLiteral: View {
    var body: some View { Color.green.opacity(0.12) }
}
EOF
  assert_fail "HappyClawFeatures Color.green exceeds baseline" "metric feature_hardcoded_palette_colors = 1, baseline 0"
  rm -f "$ds_probe"

  cat > "$shell_probe" <<'EOF'
import SwiftUI
struct HardcodedShellTint: View {
    var body: some View { Button("Delete") {}.tint(.orange) }
}
EOF
  assert_fail "HappyClawFeatures Shell .tint(.orange) exceeds baseline" "metric feature_hardcoded_palette_colors = 1, baseline 0"
  rm -f "$shell_probe"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct MultiArgAndRowBgColor: View {
    let flag = true
    var body: some View {
        Text("multi")
            .foregroundStyle(
                .red,
                .orange
            )
            .tint(
                .green
            )
            .foregroundStyle(flag ? .yellow : .secondary)
            .listRowBackground(.blue)
    }
}
EOF
  assert_fail "multiline, ternary, and multi-arg foregroundStyle/tint/listRowBackground hardcoded colors exceed baseline" "metric feature_hardcoded_palette_colors = 5, baseline 0"
  rm -f "$ds_probe"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct NestedModifierColorDedup: View {
    var body: some View {
        Text("badge")
            .background(Circle().fill(.red))
            .foregroundStyle(LinearGradient(colors: [.orange, .green], startPoint: .top, endPoint: .bottom))
    }
}
EOF
  assert_fail "nested color modifiers deduplicate and array-first hardcoded colors are counted" "metric feature_hardcoded_palette_colors = 3, baseline 0"
  rm -f "$ds_probe"

  cat > "$ds_probe" <<'EOF'
import SwiftUI
struct SemanticColorView: View {
    // Color.red and .foregroundStyle(.orange) in comments are ignored
    var body: some View {
        Text("ok")
            .foregroundStyle(.secondary)
            .background(Color.clear)
    }
}
EOF
  assert_pass "semantic/neutral colors and comments are allowed in HappyClawFeatures"
  rm -f "$ds_probe"

  assert_pass "clean fixture after negative checks"
  check_cases
  echo "check_architecture_guards self-test: passed (${assertions} assertions)"
}

mode="${1:-check}"
if [ "$mode" = "--self-test" ]; then
  run_self_test
  exit 0
fi

cd "$ROOT_DIR"
BASELINE="ci/architecture-baseline.txt"
STATE_OWNERS="ci/state-owners.txt"
STATE_DIR="Packages/HappyClawFeatures/Sources/HappyClawFeatures/State"
FILE_CAP=800
SRC_DIRS=(Packages/*/Sources Apps)

# File lists are found once per run; each check reads them from these variables. Build directories
# are pruned, not filtered: ci/run_all_tests.sh builds the packages while this runs, and a find that
# walks a .build directory as SwiftPM deletes files in it fails ("No such file or directory").
SWIFT_SOURCES="$(find "${SRC_DIRS[@]}" -name .build -prune -o -type f -name '*.swift' -not -path '*/Tests/*' -not -path '*/UITests/*' -print 2>/dev/null | LC_ALL=C sort)"
SWIFT_ALL_TESTS="$(find Packages Apps \( -name .build -o -name DerivedData \) -prune -o -type f -name '*.swift' \( -path '*/Tests/*' -o -path '*/UITests/*' \) -print 2>/dev/null | LC_ALL=C sort)"
SWIFT_UNIT_TESTS="$(printf '%s\n' "$SWIFT_ALL_TESTS" | { grep '/Tests/' || true; })"

swift_sources() { [ -z "$SWIFT_SOURCES" ] || printf '%s\n' "$SWIFT_SOURCES"; }

# Runs one awk over every file in a newline-separated list ($1); does nothing for an empty list.
# xargs may split a long list over several awk processes, so programs reset per-file state on
# FNR == 1, name files by FILENAME, and leave totals to the caller.
awk_over() {
  local list="$1"; shift
  [ -n "$list" ] || return 0
  printf '%s\n' "$list" | tr '\n' '\0' | xargs -0 awk "$@"
}

count_token() {
  # count occurrences (not lines) of a fixed string in production sources
  swift_sources | tr '\n' '\0' | xargs -0 grep -oF -- "$1" 2>/dev/null | wc -l | tr -d ' '
}

count_test_sleep_calls() {
  # R0-7.1: count Task.sleep(, Thread.sleep(, and bare sleep(/usleep(/nanosleep( calls in */Tests/.
  # Excludes comments, fake-clock declarations (`func sleep(`), and member calls like `gate.sleep(`.
  awk_over "$SWIFT_UNIT_TESTS" '
      FNR == 1 { in_block = 0 }
      {
        line = $0
        while (1) {
          if (in_block) {
            idx = index(line, "*/")
            if (idx > 0) {
              line = substr(line, idx + 2)
              in_block = 0
            } else {
              line = ""
              break
            }
          } else {
            s_idx = index(line, "//")
            b_idx = index(line, "/*")
            if (s_idx > 0 && (b_idx == 0 || s_idx < b_idx)) {
              line = substr(line, 1, s_idx - 1)
              break
            } else if (b_idx > 0) {
              end_idx = index(substr(line, b_idx + 2), "*/")
              if (end_idx > 0) {
                line = substr(line, 1, b_idx - 1) " " substr(line, b_idx + 2 + end_idx + 1)
              } else {
                line = substr(line, 1, b_idx - 1)
                in_block = 1
                break
              }
            } else {
              break
            }
          }
        }
        gsub(/func[[:space:]]+sleep[[:space:]]*\(/, "", line)
        tmp = " " line
        while (match(tmp, /(Task\.sleep|Thread\.sleep|[^A-Za-z0-9_.](u|nano)?sleep)[[:space:]]*\(/)) {
          count++
          tmp = substr(tmp, RSTART + RLENGTH)
        }
      }
      END { print count + 0 }
    ' | awk '{sum += $1} END {print sum + 0}'
}

count_task_detached_calls() {
  # RFC-0001 Amendment 2 §6.2 (#82 / D8): count Task.detached calls in production sources (excluding comments).
  awk_over "$SWIFT_SOURCES" '
      FNR == 1 { in_block = 0 }
      {
        line = $0
        while (1) {
          if (in_block) {
            idx = index(line, "*/")
            if (idx > 0) {
              line = substr(line, idx + 2)
              in_block = 0
            } else {
              line = ""
              break
            }
          } else {
            s_idx = index(line, "//")
            b_idx = index(line, "/*")
            if (s_idx > 0 && (b_idx == 0 || s_idx < b_idx)) {
              line = substr(line, 1, s_idx - 1)
              break
            } else if (b_idx > 0) {
              end_idx = index(substr(line, b_idx + 2), "*/")
              if (end_idx > 0) {
                line = substr(line, 1, b_idx - 1) " " substr(line, b_idx + 2 + end_idx + 1)
              } else {
                line = substr(line, 1, b_idx - 1)
                in_block = 1
                break
              }
            } else {
              break
            }
          }
        }
        tmp = " " line
        while (match(tmp, /[^A-Za-z0-9_.]Task\.detached[^A-Za-z0-9_]/)) {
          count++
          tmp = substr(tmp, RSTART + RLENGTH - 1)
        }
      }
      END { print count + 0 }
    ' | awk '{sum += $1} END {print sum + 0}'
}

current_values() {
  local appstore_lines
  appstore_lines="$(find Packages -name .build -prune -o -type f -name 'AppStore*.swift' -path '*/Sources/*' -print0 | xargs -0 cat 2>/dev/null | wc -l | tr -d ' ')"
  echo "metric appstore_lines ${appstore_lines}"
  swift_sources | python3 -I "$(dirname "$SCRIPT_PATH")/swift_boundary_metrics.py" || return 1
  echo "metric is_demo_mode $(count_token 'isDemoMode')"
  echo "metric is_current_generation $(count_token 'isCurrentGeneration(')"
  local view_api
  view_api="$(find Packages/HappyClawFeatures/Sources -type f -name '*.swift' \( -path '*/Features/*' -o -path '*/Shell/*' \) -print0 \
    | xargs -0 grep -oF '.apiClient' 2>/dev/null | wc -l | tr -d ' ')"
  echo "metric view_api_client ${view_api}"
  echo "metric task_detached_calls $(count_task_detached_calls)"
  echo "metric test_sleep_calls $(count_test_sleep_calls)"
  # wc -l counts newlines, like the baseline always has; its "total" lines are skipped.
  swift_sources | tr '\n' '\0' | xargs -0 wc -l \
    | awk -v cap="$FILE_CAP" '$2 != "total" && $1 > cap { print "file " $2 " " $1 }'
  # grep -H prints "<file>:<count>" even for a single file; grep exits 1 when nothing matches.
  swift_sources | tr '\n' '\0' | { xargs -0 grep -HcE -- "$IF_OS_REGEX" 2>/dev/null || true; } \
    | awk '{
        n = $0; sub(/^.*:/, "", n)
        if (n + 0 == 0) next
        d = substr($0, 1, length($0) - length(n) - 1)
        if (d ~ /\//) sub(/\/[^\/]*$/, "", d); else d = "."
        sum[d] += n
      } END {for (d in sum) printf "if_os %s %d\n", d, sum[d]}' | LC_ALL=C sort
}

baseline_value() {
  # $1 = kind (metric|file|if_os), $2 = key
  awk -v k="$1" -v n="$2" '$1==k && $2==n {print $3; found=1} END {if(!found) print ""}' "$BASELINE"
}

CURRENT="$(current_values)"

if [ "$mode" = "--print" ]; then
  echo "$CURRENT"
  exit 0
fi

[ -f "$BASELINE" ] || { echo "ERROR: missing $BASELINE" >&2; exit 1; }
if LC_ALL=C grep -q $'\r' "$BASELINE"; then
  echo "ERROR: $BASELINE contains CR/CRLF line endings; use LF." >&2
  exit 1
fi

fail=0
while read -r kind key value; do
  [ -n "$kind" ] || continue
  limit="$(baseline_value "$kind" "$key")"
  if [ -z "$limit" ]; then
    if [ "$kind" = "file" ]; then
      echo "ERROR: $key has $value lines (cap $FILE_CAP). Split it; new files must not exceed the cap." >&2
    elif [ "$kind" = "if_os" ]; then
      echo "ERROR: $key has $value '#if os(' directive(s) and is not in $BASELINE. Keep platform conditionals in Shell/Apps or baselined directories (#110)." >&2
    else
      echo "ERROR: metric $key missing from $BASELINE" >&2
    fi
    fail=1
  elif ! [[ "$limit" =~ ^[0-9]+$ ]]; then
    echo "ERROR: $kind $key has invalid or duplicate baseline limit in $BASELINE" >&2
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

# Production Swift files under $1, sorted.
sources_under() {
  find "$1" -type f -name '*.swift' -not -path '*/Tests/*' -not -path '*/UITests/*' 2>/dev/null | LC_ALL=C sort
}

# Prints "<file>\t<module>" for every top-level Swift import statement under $1.
imported_modules_in() {
  local dir="$1"
  [ -d "$dir" ] || return 0
  awk_over "$(sources_under "$dir")" '
      /^[[:space:]]*(@[A-Za-z_][A-Za-z0-9_]*(\([^)]*\))?[[:space:]]+)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]+/ {
        line = $0
        sub(/^[[:space:]]*/, "", line)
        while (line ~ /^@[A-Za-z_][A-Za-z0-9_]*(\([^)]*\))?[[:space:]]+/) {
          sub(/^@[A-Za-z_][A-Za-z0-9_]*(\([^)]*\))?[[:space:]]+/, "", line)
        }
        sub(/^(public|package|internal|fileprivate|private)[[:space:]]+/, "", line)
        sub(/^import[[:space:]]+/, "", line)
        if (line ~ /^(typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+/) {
          sub(/^(typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+/, "", line)
        }
        sub(/[^A-Za-z0-9_].*$/, "", line)
        if (line != "") printf "%s\t%s\n", FILENAME, line
      }
    '
}

check_allowed_imports() {
  local label="$1" dir="$2" allowed="$3"
  [ -d "$dir" ] || return 0
  local bad
  bad="$(imported_modules_in "$dir" | awk -F'\t' -v allowed="^(${allowed})$" '$2 !~ allowed { print $1 " imports forbidden module " $2 }')"
  if [ -n "$bad" ]; then
    echo "ERROR: Import boundary violation in ${label} (RFC-0001 #110):" >&2
    echo "$bad" >&2
    fail=1
  fi
}

check_forbidden_imports() {
  local label="$1" dir="$2" forbidden="$3"
  [ -d "$dir" ] || return 0
  local bad
  bad="$(imported_modules_in "$dir" | awk -F'\t' -v forb="^(${forbidden})$" '$2 ~ forb { print $1 " imports forbidden module " $2 }')"
  if [ -n "$bad" ]; then
    echo "ERROR: Import boundary violation in ${label} (RFC-0001 #110):" >&2
    echo "$bad" >&2
    fail=1
  fi
}

# Per-target import rules (RFC-0001 Amendment 1 §2 / #110 / #85)
check_allowed_imports "HappyClawKit" "Packages/HappyClawKit/Sources" "Foundation|Security|CryptoKit|Network|os"
check_allowed_imports "HappyClawCore" "Packages/HappyClawCore/Sources" "Foundation|CryptoKit|CoreGraphics|HappyClawKit"
check_allowed_imports "HappyClawDiagnostics" "Packages/HappyClawDiagnostics/Sources" "Foundation|MetricKit|MachO|HappyClawKit"
check_allowed_imports "HappyClawDesignTokens" "Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens" "Foundation"
check_allowed_imports "HappyClawDesignSystem" "Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem" "Foundation|SwiftUI|UIKit|AppKit|Observation|CoreGraphics|HappyClawCore|HappyClawDesignTokens"
check_allowed_imports "HappyClawFeatureSupport" "Packages/HappyClawFeatureSupport/Sources" "Foundation|FoundationModels|SwiftUI|UIKit|AppKit|Observation|CoreGraphics|ImageIO|QuartzCore|OSLog|LocalAuthentication|Security|UserNotifications|HappyClawKit|HappyClawCore|HappyClawSession|HappyClawDesignTokens|HappyClawDesignSystem"
check_allowed_imports "HappyClawChatUI" "Packages/HappyClawChatUI/Sources" "Foundation|SwiftUI|UIKit|AppKit|Observation|CoreGraphics|QuartzCore|Accelerate|Compression|CryptoKit|GameController|ImageIO|Photos|PhotosUI|SafariServices|UniformTypeIdentifiers|WebKit|HappyClawKit|HappyClawCore|HappyClawSession|HappyClawDesignTokens|HappyClawDesignSystem|HappyClawFeatureSupport"
check_allowed_imports "HappyClawSession" "Packages/HappyClawSession/Sources" "Foundation|CryptoKit|Observation|HappyClawKit|HappyClawCore|GRDB"
check_allowed_imports "HappyClawDemo" "Packages/HappyClawDemo/Sources" "Foundation|HappyClawKit|HappyClawCore"
check_allowed_imports "HappyClawVoice" "Packages/HappyClawVoice/Sources" "Foundation|AVFoundation|Speech|HappyClawKit"
check_allowed_imports "ShareExtension" "Apps/ShareExtension/Sources" "Foundation|SwiftUI|UIKit|ImageIO|LocalAuthentication|Observation|UniformTypeIdentifiers|HappyClawKit|HappyClawCore|HappyClawDesignTokens|HappyClawDesignSystem"
check_allowed_imports "Widgets" "Apps/Widgets/Sources" "Foundation|SwiftUI|WidgetKit|ActivityKit|AppIntents|HappyClawKit|HappyClawCore"
check_allowed_imports "Apps/iOS/Shared" "Apps/iOS/Shared" "Foundation|ActivityKit|AppIntents|HappyClawKit|HappyClawCore"

# 迁移期单体 Features target 同样只允许聊天源码直接引入语音包（#99）。
voice_imports_outside_chat="$(imported_modules_in 'Packages/HappyClawFeatures/Sources/HappyClawFeatures' | awk -F'\t' '$2 == "HappyClawVoice" && $1 !~ /\/Features\/Chat\// { print $1 }')"
if [ -n "$voice_imports_outside_chat" ]; then
  echo "ERROR: Only chat source files may import HappyClawVoice (#99):" >&2
  echo "$voice_imports_outside_chat" >&2
  fail=1
fi

# HappyClawSession (RFC-0001 N2/N5 / #110 / #113 / R0-8.1 / P1-10): must exist, contain no `#if os(`,
# and never place SQLite databases inside an App Group container (avoids 0xdead10cc termination).
if [ ! -d "Packages/HappyClawSession/Sources" ]; then
  echo "ERROR: Missing Packages/HappyClawSession/Sources target directory (#110)." >&2
  fail=1
else
  if grep -rnE --include='*.swift' "$IF_OS_REGEX" Packages/HappyClawSession/Sources 2>/dev/null; then
    echo "ERROR: HappyClawSession must not contain #if os( directives (#110)." >&2
    fail=1
  fi
  if grep -rnF --include='*.swift' 'containerURL(forSecurityApplicationGroupIdentifier:' Packages/HappyClawSession/Sources 2>/dev/null; then
    echo "ERROR: HappyClawSession must not access App Group container; keep SQLite in Application Support (#113)." >&2
    fail=1
  fi
fi

# HappyClawKit purity (#85): uncaught exception handling belongs in HappyClawDiagnostics.
if grep -rlF --include='*.swift' 'NSSetUncaughtExceptionHandler' Packages/HappyClawKit/Sources 2>/dev/null; then
  echo "ERROR: Uncaught exception handler belongs in HappyClawDiagnostics, not HappyClawKit (#85)." >&2
  fail=1
fi

# RFC-0002 §5.1: Apps/Widgets, Apps/Shared, and Apps/iOS/Shared must maintain if_os = 0.
for zero_if_os_dir in Apps/Widgets Apps/Shared Apps/iOS/Shared; do
  [ -d "$zero_if_os_dir" ] || continue
  if grep -rnE --include='*.swift' "$IF_OS_REGEX" "$zero_if_os_dir" 2>/dev/null; then
    echo "ERROR: ${zero_if_os_dir} must not contain #if os( directives (if_os = 0, RFC-0002 §5.1)." >&2
    fail=1
  fi
done

# Feature targets & Extensions (RFC-0001 N2 / #110 / R0-8.2): forbid LocalStore write facade and HappyClawDemo.
check_no_local_store_writer() {
  local label="$1" dir="$2"
  [ -d "$dir" ] || return 0
  local hits
  hits="$(awk_over "$(sources_under "$dir")" '
      {
        line = $0
        sub(/\/\/.*$/, "", line)
        if (line ~ /(^|[^A-Za-z0-9_])(DatabaseWriter|DatabaseQueue|DatabasePool|LocalStoreWriter)([^A-Za-z0-9_]|$)/) {
          printf "%s:%d: %s\n", FILENAME, FNR, $0
        }
      }
    ')"
  if [ -n "$hits" ]; then
    echo "ERROR: ${label} must not access LocalStore write facade (#110; token scan strips // comments, avoid mentioning these identifiers in string literals or /* */ comments):" >&2
    echo "$hits" >&2
    fail=1
  fi
}

check_split_feature_target() {
  local feature_name="$1" src_dir="$2"
  [ -d "$src_dir" ] || return 0
  if [ "$feature_name" = "ChatFeature" ]; then
    check_forbidden_imports "$feature_name" "$src_dir" "GRDB|HappyClawDemo"
  else
    check_forbidden_imports "$feature_name" "$src_dir" "GRDB|HappyClawDemo|HappyClawVoice"
  fi
  check_no_local_store_writer "$feature_name" "$src_dir"
  local cross_bad
  cross_bad="$(imported_modules_in "$src_dir" | awk -F'\t' -v self="$feature_name" '$2 ~ /Feature$/ && $2 != self { print $1 " imports sibling feature " $2 }')"
  if [ -n "$cross_bad" ]; then
    echo "ERROR: Cross-feature import forbidden in ${feature_name}; route through FeatureRouter (#110):" >&2
    echo "$cross_bad" >&2
    fail=1
  fi
}

check_no_local_store_writer "HappyClawFeatureSupport" "Packages/HappyClawFeatureSupport/Sources"
check_no_local_store_writer "HappyClawChatUI" "Packages/HappyClawChatUI/Sources"
check_forbidden_imports "HappyClawFeatures/Features" "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features" "GRDB|HappyClawDemo"
check_no_local_store_writer "HappyClawFeatures/Features" "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features"
check_forbidden_imports "HappyClawFeatures/Shell" "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell" "GRDB|HappyClawDemo"
check_no_local_store_writer "HappyClawFeatures/Shell" "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell"
check_no_local_store_writer "HappyClawFeatures/Session" "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session"
check_no_local_store_writer "HappyClawFeatures/State" "Packages/HappyClawFeatures/Sources/HappyClawFeatures/State"
check_no_local_store_writer "Apps/Shared" "Apps/Shared"
check_no_local_store_writer "Apps/iOS/Shared" "Apps/iOS/Shared"
check_no_local_store_writer "ShareExtension" "Apps/ShareExtension/Sources"
check_no_local_store_writer "Widgets" "Apps/Widgets/Sources"

# Split *Feature targets (both standalone Packages/*Feature and in-package HappyClawFeatures/Sources/*Feature).
for feature_pkg in Packages/*Feature; do
  [ -d "${feature_pkg}/Sources" ] || continue
  check_split_feature_target "$(basename "$feature_pkg")" "${feature_pkg}/Sources"
done
for feature_target in Packages/HappyClawFeatures/Sources/*Feature; do
  [ -d "$feature_target" ] || continue
  check_split_feature_target "$(basename "$feature_target")" "$feature_target"
done

# Features/State/ owner table (RFC-0001 N2 / #110 / R0-8.4): every file and `// MARK:` must have an owner.
check_state_owners() {
  if [ ! -f "$STATE_OWNERS" ]; then
    echo "ERROR: Missing $STATE_OWNERS (#110)." >&2
    fail=1
    return
  fi
  [ -d "$STATE_DIR" ] || return 0
  local actual_tmp
  actual_tmp="$(mktemp)"
  _STATE_OWNERS_TMP="$actual_tmp"
  local state_files
  state_files="$(find "$STATE_DIR" -type f -name '*.swift' 2>/dev/null | LC_ALL=C sort)"
  {
    if [ -n "$state_files" ]; then
      printf '%s\n' "$state_files" | while IFS= read -r f; do printf 'file\t%s\n' "${f#"$STATE_DIR"/}"; done
    fi
    awk_over "$state_files" -v prefix="$STATE_DIR/" '
      /^[[:space:]]*\/\/[[:space:]]*MARK:/ {
        line = $0
        sub(/^[[:space:]]+/, "", line)
        sub(/[[:space:]]+$/, "", line)
        printf "mark\t%s\t%s\n", substr(FILENAME, length(prefix) + 1), line
      }
    '
  } > "$actual_tmp"

  if ! awk -F'\t' '
    NR == FNR {
      if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^[[:space:]]*#/) next
      if ($1 == "file") {
        if (NF < 3 || $3 !~ /^#[0-9]+(,#[0-9]+)*$/) {
          printf "ERROR: Invalid file owner row in %s:%d: %s\n", FILENAME, FNR, $0 > "/dev/stderr"
          err = 1; next
        }
        if ($2 in owned_files) {
          printf "ERROR: Duplicate file owner entry in %s: %s\n", FILENAME, $2 > "/dev/stderr"
          err = 1; next
        }
        owned_files[$2] = $3
      } else if ($1 == "mark") {
        if (NF < 4 || $4 !~ /^#[0-9]+(,#[0-9]+)*$/) {
          printf "ERROR: Invalid mark owner row in %s:%d: %s\n", FILENAME, FNR, $0 > "/dev/stderr"
          err = 1; next
        }
        k = $2 SUBSEP $3
        if (k in owned_marks) {
          printf "ERROR: Duplicate mark owner entry in %s: %s :: %s\n", FILENAME, $2, $3 > "/dev/stderr"
          err = 1; next
        }
        owned_marks[k] = $4
      } else {
        printf "ERROR: Unknown record kind in %s:%d: %s\n", FILENAME, FNR, $0 > "/dev/stderr"
        err = 1
      }
      next
    }
    $1 == "file" {
      if (!($2 in owned_files)) {
        printf "ERROR: Unowned file in Features/State: %s (register in ci/state-owners.txt)\n", $2 > "/dev/stderr"
        err = 1
      }
      seen_files[$2] = 1
    }
    $1 == "mark" {
      k = $2 SUBSEP $3
      if (!(k in owned_marks)) {
        printf "ERROR: Unowned MARK in Features/State/%s: %s (register in ci/state-owners.txt)\n", $2, $3 > "/dev/stderr"
        err = 1
      }
      seen_marks[k] = 1
    }
    END {
      for (f in owned_files) {
        if (!(f in seen_files)) {
          printf "ERROR: Stale file entry in ci/state-owners.txt: %s\n", f > "/dev/stderr"
          err = 1
        }
      }
      for (k in owned_marks) {
        if (!(k in seen_marks)) {
          split(k, parts, SUBSEP)
          printf "ERROR: Stale MARK entry in ci/state-owners.txt: %s :: %s\n", parts[1], parts[2] > "/dev/stderr"
          err = 1
        }
      }
      exit err
    }
  ' "$STATE_OWNERS" "$actual_tmp"; then
    fail=1
  fi
  rm -f "$actual_tmp"
}
check_state_owners

# Native iOS UX guards (moved from ios-ci.yml per #85 / R0-7.7): keyed by Swift type or module
# directory instead of individual filenames so refactors splitting files do not break CI.
require_in_dir() {
  local dir="$1" pattern="$2" reason="$3"
  if ! grep -rqF --include='*.swift' -- "$pattern" "$dir" 2>/dev/null; then
    echo "ERROR: UX guard failed ($reason): expected '$pattern' under $dir" >&2
    fail=1
  fi
}

forbid_in_dir() {
  local dir="$1" pattern="$2" reason="$3"
  if grep -rnF --include='*.swift' -- "$pattern" "$dir" 2>/dev/null; then
    echo "ERROR: UX guard failed ($reason): forbidden '$pattern' under $dir" >&2
    fail=1
  fi
}

# Checks the Swift file(s) declaring `struct <type_name>` (file-level scope, not AST-scoped
# to the struct body), so moving or renaming files keeps working without brittle path pinning.
require_in_type() {
  local type_name="$1" pattern="$2" reason="$3"
  local files
  files="$(grep -rlE --include='*.swift' "^[[:space:]]*(public[[:space:]]+|internal[[:space:]]+|private[[:space:]]+|fileprivate[[:space:]]+)?struct[[:space:]]+${type_name}[[:space:]]*[:<]" Packages/HappyClawFeatures/Sources 2>/dev/null || true)"
  if [ -z "$files" ]; then
    echo "ERROR: UX guard failed ($reason): could not find 'struct $type_name' in HappyClawFeatures" >&2
    fail=1
    return
  fi
  if ! printf '%s\n' "$files" | tr '\n' '\0' | xargs -0 grep -qF -- "$pattern" 2>/dev/null; then
    echo "ERROR: UX guard failed ($reason): expected '$pattern' in file defining struct $type_name" >&2
    fail=1
  fi
}

require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures" ".hcDirectoryRowActions(for:" "directory rows apply .hcDirectoryRowActions(for:)"
forbid_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell" "DisclosureGroup(" "Shell directory views must not use DisclosureGroup (swipe-action leakage)"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell" ".searchable(" "Shell session directory stays searchable"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell" "HCToastCapsule(" "Shell renders feedback via HCToastCapsule"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" "onScrollGeometryChange" "Chat uses native onScrollGeometryChange"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" "HCApprovalCard(" "Chat uses HCApprovalCard"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" "HCTaskRows(" "Chat uses HCTaskRows"
require_in_dir "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat" "fileImporter(" "Chat supports fileImporter"
require_in_type "ModelPickerSheet" "List {" "ModelPickerSheet uses native List"
require_in_type "ModelPickerSheet" ".searchable(" "ModelPickerSheet is searchable"
require_in_type "ModelPickerSheet" "HCSheetClose" "ModelPickerSheet uses HCSheetClose"
require_in_type "PlatformHubView" "List {" "PlatformHubView uses native List"
require_in_type "AppearanceSettingsView" "Form {" "AppearanceSettingsView uses native Form"
require_in_type "ServerLoginView" "Form {" "ServerLoginView uses native Form"
require_in_type "AgentsFeatureView" "List {" "AgentsFeatureView uses native List"
require_in_type "AutomationsFeatureView" "List {" "AutomationsFeatureView uses native List"
require_in_type "MemoryFeatureView" "List {" "MemoryFeatureView uses native List"
require_in_type "MonitorFeatureView" "List {" "MonitorFeatureView uses native List"

# Process-level entry points (RFC-0001 Amendment 1 §3 / Amendment 2 §6.2 / R0-8.6):
# forbid start(store:), static weak var store, retireIdentity, and makeWindowStore.
if swift_sources | tr '\n' '\0' | xargs -0 grep -lF 'start(store:' 2>/dev/null; then
  echo "ERROR: start(store:) is forbidden; process-level entries must read currentSession (RFC-0001 §3)." >&2
  fail=1
fi
if swift_sources | tr '\n' '\0' | xargs -0 grep -lF 'static weak var store' 2>/dev/null; then
  echo "ERROR: static weak var store is forbidden; route via AppEnvironment.active -> currentSession -> SceneRegistry (#82)." >&2
  fail=1
fi
retire_hits="$(awk_over "$SWIFT_SOURCES" '{ l=$0; sub(/\/\/.*$/, "", l); if (l ~ /(^|[^A-Za-z0-9_])retireIdentity([^A-Za-z0-9_]|$)/) printf "%s:%d: %s\n", FILENAME, FNR, $0 }')"
if [ -n "$retire_hits" ]; then
  echo "ERROR: retireIdentity is gone; close AccountSession via AccountSession.close(reason:) (#82):" >&2
  echo "$retire_hits" >&2
  fail=1
fi
clone_hits="$(awk_over "$SWIFT_SOURCES" '{ l=$0; sub(/\/\/.*$/, "", l); if (l ~ /(^|[^A-Za-z0-9_])makeWindowStore([^A-Za-z0-9_]|$)/) printf "%s:%d: %s\n", FILENAME, FNR, $0 }')"
if [ -n "$clone_hits" ]; then
  echo "ERROR: makeWindowStore is gone; every window uses SceneSession sharing one AccountSession (#140):" >&2
  echo "$clone_hits" >&2
  fail=1
fi
generation_hits="$(awk_over "$SWIFT_SOURCES" '{ l=$0; sub(/\/\/.*$/, "", l); if (l ~ /scrollSurfaceGeneration/) printf "%s:%d: %s\n", FILENAME, FNR, $0 }')"
if [ -n "$generation_hits" ]; then
  echo "ERROR: scrollSurfaceGeneration is gone; rebuild the list in place via ChatListViewportAdapter.rebuildSurface() (#84):" >&2
  echo "$generation_hits" >&2
  fail=1
fi
chat_sleep_hits="$(awk_over "$(swift_sources | { grep -E '(/Features/Chat/(Scroll/[^/]+|ChatFeatureView[^/]*)|/HappyClawChatUI/Scroll/[^/]+)\.swift$' || true; })" '{ l=$0; sub(/\/\/.*$/, "", l); if (l ~ /Task\.sleep/) printf "%s:%d: %s\n", FILENAME, FNR, $0 }')"
if [ -n "$chat_sleep_hits" ]; then
  echo "ERROR: chat scroll code must wait on the injected clock, not Task.sleep (#84):" >&2
  echo "$chat_sleep_hits" >&2
  fail=1
fi

# Resume/reconnect (#109 / #140): @Environment(\.scenePhase) is strictly confined to HappyClawSceneView (count <= 1)
# and scene phases reach sync only through HappyClawSceneView -> SceneSession -> SceneRegistry -> AppResumeController.
scene_phase_outside="$(awk_over "$(swift_sources | { grep -vxF 'Apps/Shared/HappyClawSceneView.swift' || true; })" '{ l=$0; sub(/\/\/.*$/, "", l); if (index(l, "@Environment(\\.scenePhase)") > 0) printf "%s:%d: %s\n", FILENAME, FNR, $0 }')"
if [ -n "$scene_phase_outside" ]; then
  echo "ERROR: only Apps/Shared/HappyClawSceneView.swift may observe @Environment(\\.scenePhase) (RFC-0001 Amendment 2 §6.2):" >&2
  echo "$scene_phase_outside" >&2
  fail=1
fi
if [ -f "Apps/Shared/HappyClawSceneView.swift" ]; then
  scene_phase_count="$(awk '{ l=$0; sub(/\/\/.*$/, "", l); if (index(l, "@Environment(\\.scenePhase)") > 0) c++ } END { print c + 0 }' Apps/Shared/HappyClawSceneView.swift)"
  if [ "$scene_phase_count" -gt 1 ]; then
    echo "ERROR: Apps/Shared/HappyClawSceneView.swift has ${scene_phase_count} @Environment(\\.scenePhase) declarations (max 1)." >&2
    fail=1
  fi
fi
phase_feeders="$(swift_sources | tr '\n' '\0' | xargs -0 grep -lE 'resume\.(update|remove)\(scene:' 2>/dev/null | grep -vx 'Apps/Shared/HappyClawSceneView.swift' || true)"
if [ -n "$phase_feeders" ]; then
  echo "ERROR: only Apps/Shared/HappyClawSceneView.swift may feed scene phases to AppResumeController:" >&2
  echo "$phase_feeders" >&2
  fail=1
fi
if swift_sources | tr '\n' '\0' | xargs -0 grep -lF 'handleAppDidBecomeActive' 2>/dev/null; then
  echo "ERROR: handleAppDidBecomeActive is gone; foreground sync goes through SyncCoordinator (#80)." >&2
  fail=1
fi
legacy_resume_hits="$(awk_over "$SWIFT_SOURCES" '{ l=$0; sub(/\/\/.*$/, "", l); if (index(l, "hc.sync.legacyResume") > 0 || l ~ /(^|[^A-Za-z0-9_])LegacyResumeHandlers([^A-Za-z0-9_]|$)/) printf "%s:%d: %s\n", FILENAME, FNR, $0 }')"
if [ -n "$legacy_resume_hits" ]; then
  echo "ERROR: hc.sync.legacyResume / LegacyResumeHandlers are gone; foreground sync runs solely through SyncCoordinator (#80):" >&2
  echo "$legacy_resume_hits" >&2
  fail=1
fi

# R0-7.2: Any withKnownIssue(...) in Swift tests must reference a tracked issue number (#<digits>).
check_with_known_issue_refs() {
  local bad=""
  bad="$(awk_over "$SWIFT_ALL_TESTS" '
      # Each file is checked when the next one starts and at the end (one awk reads many files).
      function report(file, n,    i, j, has_ref) {
        for (i = 1; i <= n; i++) {
          if ((" " code[i]) ~ /[^A-Za-z0-9_]withKnownIssue[[:space:]]*\(/) {
            has_ref = (raw[i] ~ /#[0-9]+/)
            for (j = i - 1; !has_ref && j >= 1 && j >= i - 3; j--) {
              if (raw[j] ~ /^[[:space:]]*\/\//) {
                if (raw[j] ~ /#[0-9]+/) has_ref = 1
              } else {
                break
              }
            }
            if (!has_ref && code[i] !~ /\)/) {
              for (j = i + 1; !has_ref && j <= n && j <= i + 3; j++) {
                if (raw[j] ~ /#[0-9]+/) has_ref = 1
                if (code[j] ~ /\)/) break
              }
            }
            if (!has_ref) {
              printf "%s:%d: %s\n", file, i, raw[i]
            }
          }
        }
        split("", raw); split("", code)
      }
      FNR == 1 {
        if (cur != "") report(cur, lines)
        cur = FILENAME
        in_block = 0
      }
      {
        lines = FNR
        raw[FNR] = $0
        line = $0
        while (1) {
          if (in_block) {
            idx = index(line, "*/")
            if (idx > 0) {
              line = substr(line, idx + 2)
              in_block = 0
            } else {
              line = ""
              break
            }
          } else {
            s_idx = index(line, "//")
            b_idx = index(line, "/*")
            if (s_idx > 0 && (b_idx == 0 || s_idx < b_idx)) {
              line = substr(line, 1, s_idx - 1)
              break
            } else if (b_idx > 0) {
              end_idx = index(substr(line, b_idx + 2), "*/")
              if (end_idx > 0) {
                line = substr(line, 1, b_idx - 1) " " substr(line, b_idx + 2 + end_idx + 1)
              } else {
                line = substr(line, 1, b_idx - 1)
                in_block = 1
                break
              }
            } else {
              break
            }
          }
        }
        code[FNR] = line
      }
      END { if (cur != "") report(cur, lines) }
    ')"
  if [ -n "$bad" ]; then
    echo "ERROR: Found withKnownIssue without an issue reference (#<issue>) (RFC-0001 R0-7.2):" >&2
    echo "$bad" >&2
    fail=1
  fi
}
check_with_known_issue_refs

# Stale baseline entries for files/if_os that shrank under the cap or were removed: ask to tighten
stale="$(awk '$1=="file" || $1=="if_os" {print $1 " " $2}' "$BASELINE" | while IFS= read -r entry; do
  if ! awk -v e="$entry" '($1 " " $2) == e { found=1 } END { exit !found }' <<< "$CURRENT"; then echo "$entry"; fi
done)"
if [ -n "$stale" ]; then
  echo "NOTE: these baseline entries are now under the cap or gone; run --tighten to drop them:" >&2
  echo "$stale" >&2
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "Architecture guards passed."
