#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "Running HappyClaw Apple engineering & crash-safety guards..."

# Production Swift directories shared by rules 1, 2, and 11 (skip optional directories that do not exist yet).
PROD_SWIFT_DIRS=(Apps/iOS/Sources Apps/macOS/Sources)
AMBIENT_EXTRA_DIRS=()
for extra_dir in Apps/Widgets/Sources Apps/iOS/Shared; do
  if [[ -d "$extra_dir" ]]; then
    PROD_SWIFT_DIRS+=("$extra_dir")
    AMBIENT_EXTRA_DIRS+=("$extra_dir")
  fi
done

# 1. Forbid Dictionary(uniqueKeysWithValues:) in production Sources/Apps (crashes via fatalError on duplicate server/cache keys)
if grep -rn --include='*.swift' "Dictionary(uniqueKeysWithValues:" "${PROD_SWIFT_DIRS[@]}" Packages/*/Sources 2>/dev/null; then
  echo "ERROR: Found Dictionary(uniqueKeysWithValues:) in production code. Use Dictionary(..., uniquingKeysWith: { _, latest in latest }) instead." >&2
  exit 1
fi

# 2. Forbid dangerous force-unwraps / fatal traps in production Sources/Apps (POSIX ERE compatible on BSD & GNU grep)
if grep -rnE --include='*.swift' '(^|[^[:alnum:]_])(try!|as!|fatalError\(|preconditionFailure\()' "${PROD_SWIFT_DIRS[@]}" Packages/*/Sources 2>/dev/null; then
  echo "ERROR: Found force-unwrap or unconditional trap (try!, as!, fatalError, preconditionFailure) in production code." >&2
  exit 1
fi

# 3. Guard NSUbiquitousKeyValueStore.default so it is ONLY accessed inside CloudSyncStore.swift
#    (where it is gated behind the HappyClawICloudKVSEnabled Info.plist flag to avoid entitlement SIGABRT).
KVS_MATCHES="$(grep -rn --include='*.swift' 'NSUbiquitousKeyValueStore\.default' Apps/iOS/Sources Apps/macOS/Sources Packages/*/Sources 2>/dev/null | grep -v 'Packages/HappyClawCore/Sources/HappyClawCore/CloudSyncStore.swift' || true)"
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
    echo "ERROR: ${plist_file} is missing required privacy key <key>${key}</key> (${reason})." >&2
    exit 1
  fi
}

if grep -rq --include='*.swift' 'LAContext' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "$IOS_PLIST" "NSFaceIDUsageDescription" "LAContext biometric authentication"
fi
if grep -rq --include='*.swift' 'AVAudioEngine' Apps/iOS/Sources Apps/macOS/Sources Packages/*/Sources; then
  check_plist_key "$IOS_PLIST" "NSMicrophoneUsageDescription" "AVAudioEngine audio capture"
  check_plist_key "$MACOS_PLIST" "NSMicrophoneUsageDescription" "AVAudioEngine audio capture on macOS"
fi
if grep -rq --include='*.swift' 'SFSpeechRecognizer' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "$IOS_PLIST" "NSSpeechRecognitionUsageDescription" "SFSpeechRecognizer speech dictation"
fi
if grep -rq --include='*.swift' 'PhotosPicker' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "$IOS_PLIST" "NSPhotoLibraryUsageDescription" "PhotosPicker photo library access"
fi
if grep -rq --include='*.swift' 'AVCaptureDevice' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "$IOS_PLIST" "NSCameraUsageDescription" "AVCaptureDevice camera / QR scanning"
fi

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
if grep -rnE --include='*.swift' "with(Throwing)?TaskGroup[[:space:]]*\([[:space:]]*of:[[:space:]]*\(" Apps Packages/*/Sources 2>/dev/null; then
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
STAGE2_SCAN_DIRS=(
  Apps/Shared
  Apps/iOS/Sources
  Apps/macOS/Sources
  Apps/ShareExtension
  Apps/Widgets
)
if [[ -d "Apps/iOS/Shared" ]]; then
  STAGE2_SCAN_DIRS+=(Apps/iOS/Shared)
fi
MOTION_SYSTEM_FILE="Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/MotionSystem.swift"
MOTION_VIOLATIONS="$(
  grep -rnE --include='*.swift' \
    '(withAnimation[[:space:]]*\([[:space:]]*\.|\.animation[[:space:]]*\([[:space:]]*\.|(^|[^[:alnum:]_])Animation\.(spring|smooth|snappy|bouncy|easeIn|easeOut|easeInOut|linear|interpolatingSpring|timingCurve|interactiveSpring)([^[:alnum:]_]|$)|\.(spring|smooth|snappy|bouncy|easeIn|easeOut|easeInOut|linear|interpolatingSpring|timingCurve|interactiveSpring)[[:space:]]*\()' \
    "${STAGE2_SCAN_DIRS[@]}" Packages/*/Sources 2>/dev/null \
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
    "${STAGE2_SCAN_DIRS[@]}" Packages/*/Sources 2>/dev/null \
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
    "${STAGE2_SCAN_DIRS[@]}" Packages/*/Sources 2>/dev/null \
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
    "${STAGE2_SCAN_DIRS[@]}" Packages/*/Sources 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true
)"
if [[ -n "$SENSORY_VIOLATIONS" ]]; then
  echo "ERROR: Direct .sensoryFeedback(...) usage is forbidden (#141 I7). Route tactile feedback through HCHaptics:" >&2
  echo "$SENSORY_VIOLATIONS" >&2
  exit 1
fi
GENERATOR_VIOLATIONS="$(
  grep -rnE --include='*.swift' '(UIImpactFeedbackGenerator|UINotificationFeedbackGenerator|UISelectionFeedbackGenerator|UIFeedbackGenerator|NSHapticFeedbackManager|CHHapticEngine)' \
    "${STAGE2_SCAN_DIRS[@]}" Packages/*/Sources 2>/dev/null \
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
  grep -rnE --include='*.swift' '\.repeatForever\(|TimelineView\(\.animation|TimelineView\(\.periodic\(from:[^)]*by: *0?\.[0-9]' \
    ${AMBIENT_EXTRA_DIRS[@]+"${AMBIENT_EXTRA_DIRS[@]}"} Packages/*/Sources 2>/dev/null \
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
    "${PROD_SWIFT_DIRS[@]}" Packages/*/Sources 2>/dev/null \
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

echo "All engineering & crash-safety guards passed."
