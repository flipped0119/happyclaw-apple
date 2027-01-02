#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "Running HappyClaw Apple engineering & crash-safety guards..."

# Keep app tests outside production checks, including the TaskGroup rule.
PROD_SWIFT_DIRS=(Apps/Shared Apps/iOS/Sources Apps/macOS/Sources
  Apps/ShareExtension/Sources Apps/Widgets/Sources Packages/*/Sources)
if [[ -d Apps/iOS/Shared ]]; then
  PROD_SWIFT_DIRS+=(Apps/iOS/Shared)
fi
for dir in "${PROD_SWIFT_DIRS[@]}"; do
  [[ -d "$dir" ]] || { echo "ERROR: missing production directory $dir" >&2; exit 1; }
done

# 1. Forbid Dictionary(uniqueKeysWithValues:) in production Sources/Apps (crashes via fatalError on duplicate server/cache keys)
if grep -rn --include='*.swift' "Dictionary(uniqueKeysWithValues:" "${PROD_SWIFT_DIRS[@]}" 2>/dev/null; then
  echo "ERROR: Found Dictionary(uniqueKeysWithValues:) in production code. Use Dictionary(..., uniquingKeysWith: { _, latest in latest }) instead." >&2
  exit 1
fi

# 2. Forbid dangerous force-unwraps / fatal traps in production Sources/Apps (POSIX ERE compatible on BSD & GNU grep)
if grep -rnE --include='*.swift' '(^|[^[:alnum:]_])(try!|as!|fatalError\(|preconditionFailure\()' "${PROD_SWIFT_DIRS[@]}" 2>/dev/null; then
  echo "ERROR: Found force-unwrap or unconditional trap (try!, as!, fatalError, preconditionFailure) in production code." >&2
  exit 1
fi

if grep -rnE --include='*.swift' 'kCFBoolean(True|False)!' "${PROD_SWIFT_DIRS[@]}"; then
  echo "ERROR: Pass a Swift Bool instead of force-unwrapping a CFBoolean." >&2
  exit 1
fi

# 3. Guard NSUbiquitousKeyValueStore.default so it is ONLY accessed inside CloudSyncStore.swift
#    (where it is gated behind the HappyClawICloudKVSEnabled Info.plist flag to avoid entitlement SIGABRT).
KVS_MATCHES="$(grep -rn --include='*.swift' 'NSUbiquitousKeyValueStore\.default' "${PROD_SWIFT_DIRS[@]}" 2>/dev/null | grep -v 'Packages/HappyClawCore/Sources/HappyClawCore/CloudSyncStore.swift' || true)"
if [[ -n "$KVS_MATCHES" ]]; then
  echo "ERROR: Direct NSUbiquitousKeyValueStore.default access outside CloudSyncStore.swift is forbidden:" >&2
  echo "$KVS_MATCHES" >&2
  exit 1
fi

# 4. Ensure iOS and macOS Info.plists declare required TCC privacy usage descriptions matching referenced Apple frameworks
IOS_PLIST="Apps/iOS/Info.plist"
MACOS_PLIST="Apps/macOS/Info.plist"
check_plist_key() {
  local plist_file="$1"
  local key="$2"
  local reason="$3"
  if ! grep -q "<key>${key}</key>" "$plist_file"; then
    echo "ERROR: ${plist_file} is missing required key <key>${key}</key> (${reason})." >&2
    exit 1
  fi
}

for key in NSFaceIDUsageDescription NSCameraUsageDescription NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription NSPhotoLibraryUsageDescription; do
  check_plist_key "$IOS_PLIST" "$key" "iOS TCC"
done
for key in NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
  check_plist_key "$MACOS_PLIST" "$key" "macOS TCC"
done
check_plist_key "$IOS_PLIST" CADisableMinimumFrameDurationOnPhone "120Hz ProMotion"

# AVAudioEngine rejects invalid formats and removal of an uninstalled tap.
VOICE_FILE="Packages/HappyClawVoice/Sources/HappyClawVoice/VoiceCaptureSession.swift"
for required in 'sampleRate > 0' 'channelCount > 0' 'guard VoiceInputFormat.isUsable(' 'if tapInstalled { engine.inputNode.removeTap'; do
  if ! grep -qF "$required" "$VOICE_FILE"; then
    echo "ERROR: $VOICE_FILE missing AVAudioEngine.installTap safety check: $required" >&2
    exit 1
  fi
done

# 5. Validate plist XML well-formedness (plutil on macOS, xmllint/python fallback elsewhere)
for plist in Apps/iOS/Info.plist Apps/macOS/Info.plist ci/ExportOptions.plist; do
  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$plist" >/dev/null
  else
    python3 -c 'import plistlib, sys; plistlib.load(open(sys.argv[1], "rb"))' "$plist"
  fi
done

# 6. Forbid returning a tuple from withTaskGroup/withThrowingTaskGroup: Swift 6.3-6.4 -O miscompiles it
#    (LLVM dead-store elimination, swiftlang/swift#93208) and the Release build mixes up per-workspace
#    refresh results. Regression case #5 in docs/dev/regression-cases.md.
if grep -rnE --include='*.swift' "with(Throwing)?TaskGroup[[:space:]]*\([[:space:]]*of:[[:space:]]*\(" "${PROD_SWIFT_DIRS[@]}" 2>/dev/null; then
  echo "ERROR: Returning a tuple from withTaskGroup/withThrowingTaskGroup triggers Swift 6.3-6.4 -O LLVM DSE miscompile (swiftlang/swift#93208). Use a named Sendable struct + @inline(never) helper instead." >&2
  exit 1
fi

# 7. Validate GitHub Actions workflow expressions (secrets.* is forbidden in step/job `if:` lines)
if grep -rnE '^[[:space:]]*if:.*(^|[^[:alnum:]_])secrets\.' .github/workflows/*.yml 2>/dev/null; then
  echo "ERROR: GitHub Actions does not permit 'secrets.*' inside 'if:' expressions. Map the secret to 'env:' and test 'env.*' instead." >&2
  exit 1
fi
if command -v actionlint >/dev/null 2>&1; then
  actionlint .github/workflows/*.yml
fi

# 8. Stage 2 motion guard (#141 M3): forbid hardcoded SwiftUI animation curves outside MotionSystem.swift.
#    All motion must flow through semantic HCMotion tokens (resolved via HCMotion.resolve when Reduce Motion applies).
MOTION_SYSTEM_FILE="Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/MotionSystem.swift"
MOTION_VIOLATIONS="$(
  grep -rnE --include='*.swift' \
    '(withAnimation[[:space:]]*\([[:space:]]*\.|\.animation[[:space:]]*\([[:space:]]*\.|(^|[^[:alnum:]_])Animation\.(spring|smooth|snappy|bouncy|easeIn|easeOut|easeInOut|linear|interpolatingSpring|timingCurve|interactiveSpring)([^[:alnum:]_]|$)|\.(spring|smooth|snappy|bouncy|easeIn|easeOut|easeInOut|linear|interpolatingSpring|timingCurve|interactiveSpring)[[:space:]]*\()' \
    "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -v "^${MOTION_SYSTEM_FILE}:" \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$MOTION_VIOLATIONS" ]]; then
  echo "ERROR: Hardcoded SwiftUI animation curve outside ${MOTION_SYSTEM_FILE} (#141 M3). Route through HCMotion tokens instead:" >&2
  echo "$MOTION_VIOLATIONS" >&2
  exit 1
fi
UNRESOLVED_MOTION_VIOLATIONS="$(
  grep -rnE --include='*.swift' \
    '(withAnimation|\.animation)[[:space:]]*\([[:space:]]*HCMotion\.[a-zA-Z0-9_]+' \
    "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -v "^${MOTION_SYSTEM_FILE}:" \
    | grep -vE 'HCMotion\.(resolve|reduced)([^[:alnum:]_]|$)' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$UNRESOLVED_MOTION_VIOLATIONS" ]]; then
  echo "ERROR: Direct HCMotion token passed to withAnimation/.animation without HCMotion.resolve(..., reduceMotion:) (#141 M3):" >&2
  echo "$UNRESOLVED_MOTION_VIOLATIONS" >&2
  exit 1
fi

# 8b. Indirect tokens (#157 review): any single-line withAnimation/.animation argument must go through
#     HCMotion.resolve (or be nil / HCMotion.reduced); a local variable or ternary of tokens otherwise skips Reduce Motion.
INDIRECT_MOTION_VIOLATIONS="$(
  grep -rnE --include='*.swift' '(withAnimation|\.animation)[[:space:]]*\([[:space:]]*[^)[:space:]]' \
    "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -v "^${MOTION_SYSTEM_FILE}:" \
    | grep -vE '(withAnimation|\.animation)[[:space:]]*\([[:space:]]*(HCMotion\.(resolve|reduced)|nil)([^[:alnum:]_]|$)' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$INDIRECT_MOTION_VIOLATIONS" ]]; then
  echo "ERROR: withAnimation/.animation argument must be HCMotion.resolve(..., reduceMotion:) (#141 M3):" >&2
  echo "$INDIRECT_MOTION_VIOLATIONS" >&2
  exit 1
fi

# 9. Stage 2 haptics guard (#141 I7): forbid SwiftUI .sensoryFeedback(...) and direct UI*FeedbackGenerator /
#    NSHapticFeedbackManager / CHHapticEngine usage outside Haptics.swift so HCHaptics.isEnabled governs all tactile feedback.
HAPTICS_FILE="Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/Haptics.swift"
SENSORY_VIOLATIONS="$(
  grep -rnF --include='*.swift' '.sensoryFeedback(' \
    "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$SENSORY_VIOLATIONS" ]]; then
  echo "ERROR: Direct .sensoryFeedback(...) usage is forbidden (#141 I7). Route tactile feedback through HCHaptics:" >&2
  echo "$SENSORY_VIOLATIONS" >&2
  exit 1
fi
GENERATOR_VIOLATIONS="$(
  grep -rnE --include='*.swift' '(UIImpactFeedbackGenerator|UINotificationFeedbackGenerator|UISelectionFeedbackGenerator|UIFeedbackGenerator|NSHapticFeedbackManager|CHHapticEngine)' \
    "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -v "^${HAPTICS_FILE}:" \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$GENERATOR_VIOLATIONS" ]]; then
  echo "ERROR: Direct haptic generator usage outside ${HAPTICS_FILE} is forbidden (#141 I7). Use HCHaptics instead:" >&2
  echo "$GENERATOR_VIOLATIONS" >&2
  exit 1
fi

# 10. RFC-0003 (#167) 120Hz render budget: endless animations and sub-second timelines keep the display
#     at full refresh. Ambient motion goes through HCAmbientAnimationGate (scenePhase + Reduce Motion);
#     haptic generators are not pre-warmed per event (prepare() before each trigger costs a Taptic spin-up).
AMBIENT_VIOLATIONS="$(
  grep -rnE --include='*.swift' 'withAnimation\(.*repeatForever|\.repeatForever\(|TimelineView\(\.animation|TimelineView\(\.periodic\(from:[^)]*by: *0?\.[0-9]' \
    "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$AMBIENT_VIOLATIONS" ]]; then
  echo "ERROR: Endless/sub-second animation sources are forbidden (#167). Use symbolEffect + HCAmbientAnimationGate or a >=1s TimelineView:" >&2
  echo "$AMBIENT_VIOLATIONS" >&2
  exit 1
fi
if grep -nE 'Generator[A-Za-z]*\.prepare\(\)|generator\.prepare\(\)' "$HAPTICS_FILE" >/dev/null; then
  echo "ERROR: Per-event haptic generator prepare() is forbidden (#167)." >&2
  exit 1
fi

# 11. Dynamic Type: UI text uses type roles (.hcFont / Font.hc) so it follows the system text size.
#     Fixed point sizes need an explicit `hc-allow-fixed-font: <reason>` marker on the same line.
FIXED_FONT_VIOLATIONS="$(
  grep -rnE --include='*.swift' '\.system\([[:space:]]*size:' \
    "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -v 'hc-allow-fixed-font' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$FIXED_FONT_VIOLATIONS" ]]; then
  echo "ERROR: Fixed font sizes are forbidden. Use .hcFont(role) / Font.hc(role), or mark the line with hc-allow-fixed-font: <reason>:" >&2
  echo "$FIXED_FONT_VIOLATIONS" >&2
  exit 1
fi

# 12. Test preferences hygiene: tests open UserDefaults suites only through TestDefaults.suite(named:),
#     which removes each domain and its ~/Library/Preferences plist when the test process exits.
#     Direct UserDefaults(suiteName:) in tests leaked one plist per run per test (110k files broke cfprefsd).
DEFAULTS_MATCHES="$(grep -rn --include='*.swift' 'UserDefaults(suiteName:' Apps/*/Tests Apps/*/UITests Packages/*/Tests 2>/dev/null | grep -v '/TestDefaults.swift:' || true)"
if [[ -n "$DEFAULTS_MATCHES" ]]; then
  echo "ERROR: Tests must open UserDefaults suites with TestDefaults.suite(named:), not UserDefaults(suiteName:):" >&2
  echo "$DEFAULTS_MATCHES" >&2
  exit 1
fi

# 13. UI tests launch the app through XCUIApplication.happyClaw(), which keeps its console off xcodebuild's
#     terminal: slow reads there block the app's main thread inside XCTest's queries (#248).
LAUNCH_MATCHES="$(grep -rnE --include='*.swift' 'XCUIApplication(\.init)?[[:space:]]*\([[:space:]]*\)' Apps/iOS/UITests 2>/dev/null | grep -v '/XCUIApplication+HappyClaw.swift:' || true)"
if [[ -n "$LAUNCH_MATCHES" ]]; then
  echo "ERROR: UI tests must use XCUIApplication.happyClaw(), not XCUIApplication():" >&2
  echo "$LAUNCH_MATCHES" >&2
  exit 1
fi
# The app must still honour the switch the helper sets, or the stall comes back as a rare hang.
if ! grep -q '"HC_UITEST_SILENCE_CONSOLE"' "Apps/iOS/UITests/XCUIApplication+HappyClaw.swift" \
  || ! grep -q '"HC_UITEST_SILENCE_CONSOLE"' Apps/iOS/Sources/HappyClawApp.swift \
  || ! grep -q '^ *Self\.silenceConsoleForUITesting()' Apps/iOS/Sources/HappyClawApp.swift; then
  echo "ERROR: HappyClawApp must silence its console when XCUIApplication.happyClaw() sets HC_UITEST_SILENCE_CONSOLE (#248)." >&2
  exit 1
fi

# 14. Static performance guards (FLP-462): bounded NSCache, reused Foundation formatters,
#     no UserDefaults.synchronize(), no unpaused TimelineView(.animation), and .frame(in: .global) ratchet.
python3 -I ci/check_perf_guards.py

# 15. Zero @AppStorage regression guard (FLP-463): @AppStorage couples SwiftUI view identity to
#     UserDefaults KVO notifications and bypasses AppEnvironment / PreferencesStore isolation.
APPSTORAGE_MATCHES="$(
  grep -rnE --include='*.swift' '(^|[^[:alnum:]_])@AppStorage([^[:alnum:]_]|$)' "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$APPSTORAGE_MATCHES" ]]; then
  echo "ERROR: @AppStorage is forbidden in production sources (FLP-463). Use PreferencesStore or explicit UserDefaults read/write:" >&2
  echo "$APPSTORAGE_MATCHES" >&2
  exit 1
fi

# 16. Known system non-Sendable background callback closure guard (FLP-463):
#     Under Swift 6 MainActor default isolation, unannotated closures passed to system background
#     callbacks trap with `_dispatch_assert_queue_fail` at runtime. Require explicit `@Sendable`.
#     Uses a multiline-aware Python scanner so identifiers containing `n`, multiline calls, or
#     nested `@Sendable` closures cannot evade it.
python3 -I - "${PROD_SWIFT_DIRS[@]}" <<'PY'
import os, re, sys

CALL_RE = re.compile(
    r'(?:PHPhotoLibrary\.shared\(\)\.performChanges'
    r'|SFSpeechRecognizer\.requestAuthorization'
    r'|loadFileRepresentation\s*\(\s*forTypeIdentifier:'
    r'|loadDataRepresentation\s*\(\s*forTypeIdentifier:)'
)
LINE_COMMENT_RE = re.compile(r'//[^\n]*')
BLOCK_COMMENT_RE = re.compile(r'/\*.*?\*/', re.S)

def strip_comments_preserving_lines(src: str) -> str:
    src = BLOCK_COMMENT_RE.sub(lambda m: '\n' * m.group(0).count('\n'), src)
    return LINE_COMMENT_RE.sub('', src)

violations = []
for root in sys.argv[1:]:
    if not os.path.isdir(root):
        continue
    for dirpath, _, filenames in os.walk(root):
        for fname in sorted(filenames):
            if not fname.endswith('.swift'):
                continue
            path = os.path.join(dirpath, fname)
            with open(path, 'r', encoding='utf-8', errors='replace') as fh:
                raw = fh.read()
            cleaned = strip_comments_preserving_lines(raw)
            for match in CALL_RE.finditer(cleaned):
                # Find the opening brace of the callback closure following the call (within 240 chars).
                tail = cleaned[match.end():match.end() + 240]
                brace = tail.find('{')
                if brace == -1:
                    continue
                # Inspect only the outer callback closure's own signature header before any nested
                # brace or the closure's `in` keyword, so a nested `Task { @Sendable in` inside an
                # unannotated outer callback cannot bypass the guard.
                after_brace = tail[brace + 1:]
                nested = re.search(r'[{}]', after_brace)
                pre_nested = after_brace[:nested.start()] if nested else after_brace
                in_kw = re.search(r'\bin\b', pre_nested)
                outer_header = pre_nested[:in_kw.start()] if in_kw else ''
                if '@Sendable' not in outer_header:
                    line_no = cleaned.count('\n', 0, match.start()) + 1
                    snippet = raw.splitlines()[line_no - 1].strip()
                    violations.append(f"{path}:{line_no}: {snippet}")

if violations:
    print("ERROR: System background callback closure must be explicitly annotated @Sendable (FLP-463):", file=sys.stderr)
    print('\n'.join(violations), file=sys.stderr)
    sys.exit(1)
PY

# 17. Swift 6 / Xcode 26-27 known compiler & runtime traps (FLP-463):
#     a) UNUserNotificationCenterDelegate async methods crash/mismatch Obj-C dispatch on Xcode 26-27.
UN_ASYNC_VIOLATIONS="$(
  grep -rnE --include='*.swift' 'func[[:space:]]+userNotificationCenter\([^)]*\)[^\{]*\basync\b' "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$UN_ASYNC_VIOLATIONS" ]]; then
  echo "ERROR: UNUserNotificationCenterDelegate async method is forbidden (use completionHandler variant):" >&2
  echo "$UN_ASYNC_VIOLATIONS" >&2
  exit 1
fi

#     b) Button(configuration).buttonStyle(.glass) miscompiles/breaks press rendering on iOS 26-27.
BUTTON_CONFIG_GLASS_VIOLATIONS="$(
  grep -rnE --include='*.swift' 'Button[[:space:]]*\([[:space:]]*configuration[[:space:]]*\)[[:space:]]*\.buttonStyle[[:space:]]*\([[:space:]]*\.glass' "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$BUTTON_CONFIG_GLASS_VIOLATIONS" ]]; then
  echo "ERROR: Button(configuration).buttonStyle(.glass) is forbidden (use .hcLiquidGlass instead):" >&2
  echo "$BUTTON_CONFIG_GLASS_VIOLATIONS" >&2
  exit 1
fi

#     c) .toolbarVisibility(..., for: .tabBar) breaks compact push/pop tab-bar restoration; use .toolbar(..., for: .tabBar).
TOOLBAR_VIS_TABBAR_VIOLATIONS="$(
  grep -rnE --include='*.swift' '\.toolbarVisibility[[:space:]]*\([^)]*for:[[:space:]]*\.tabBar' "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$TOOLBAR_VIS_TABBAR_VIOLATIONS" ]]; then
  echo "ERROR: .toolbarVisibility(..., for: .tabBar) is forbidden; use .toolbar(..., for: .tabBar):" >&2
  echo "$TOOLBAR_VIS_TABBAR_VIOLATIONS" >&2
  exit 1
fi

#     d) Binding(get:set:) passing a direct method tear-off instead of closures triggers MainActor isolation traps.
BINDING_TEAROFF_VIOLATIONS="$(
  grep -rnE --include='*.swift' 'Binding[[:space:]]*\([[:space:]]*get:[[:space:]]*[^\{[:space:]]|Binding[[:space:]]*\([^)]*,[[:space:]]*set:[[:space:]]*[^\{[:space:]]' "${PROD_SWIFT_DIRS[@]}" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$BINDING_TEAROFF_VIOLATIONS" ]]; then
  echo "ERROR: Binding(get:set:) must pass explicit closures instead of @MainActor method tear-offs (FLP-463):" >&2
  echo "$BINDING_TEAROFF_VIOLATIONS" >&2
  exit 1
fi

# 18. Apple-platform & crash-safety L1 static guards:
#     - Forbid UISplitViewController / NavigationSplitView on UIKit paths (iOS 27.3.1 _solveLayout OOM)
#     - Require HCTransferableFilename sanitization on .fileExporter(defaultFilename:) and .suggestedFileName on Transferable representations
#     - Forbid #available(...) inside @ToolbarContentBuilder declaration bodies (Release -O buildLimitedAvailability link failure)
#     - Require UserNotificationCenterAvailability.isAvailable() before UNUserNotificationCenter.current()
#     - Require #if DEBUG protection in Tests/ when referencing #if DEBUG symbols from Sources/
python3 -I ci/check_apple_crash_guards.py

echo "All engineering & crash-safety guards passed."
