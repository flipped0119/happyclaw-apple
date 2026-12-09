#!/usr/bin/env bash
set -euo pipefail

# Static crash-safety & layout-stability gate enforced in CI on every PR.
# Catches the exact classes of iOS/macOS crashes & SwiftUI feedback loops we have hit in production:
#   1. Dictionary(uniqueKeysWithValues:) traps on duplicate server/WS IDs
#   2. Force-unwrapped kCFBooleanTrue!/kCFBooleanFalse! in Keychain queries
#   3. Missing TCC privacy usage descriptions in iOS/macOS Info.plist (triggers instant SIGABRT)
#   4. Unscoped withAnimation(...repeatForever) leaking into LazyVStack/List layouts (chat jumping)
#   5. Invalid Info.plist XML syntax
#   6. AVAudioEngine installTap without sampleRate/channelCount validation

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

FAILURES=0

fail() {
  echo "❌ [CRASH GUARD] $1" >&2
  FAILURES=$((FAILURES + 1))
}

echo "=== Running HappyClaw Apple Static Crash & Stability Guards ==="

# 1. Ban Dictionary(uniqueKeysWithValues:) in production Sources
if grep -rn "Dictionary(uniqueKeysWithValues:" Packages/*/Sources 2>/dev/null; then
  fail "Found unsafe Dictionary(uniqueKeysWithValues:) in Sources — use Dictionary(..., uniquingKeysWith: { _, latest in latest }) to prevent duplicate-ID fatalError traps."
fi

# 2. Ban kCFBooleanTrue! / kCFBooleanFalse! force-unwraps
if grep -rnE "kCFBoolean(True|False)!" Packages Apps 2>/dev/null; then
  fail "Found force-unwrapped kCFBooleanTrue!/kCFBooleanFalse! — pass Swift Bool instead."
fi

# 3. Verify required TCC privacy keys exist in iOS & macOS Info.plist
for key in NSFaceIDUsageDescription NSCameraUsageDescription NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription NSPhotoLibraryUsageDescription; do
  if ! grep -q "<key>${key}</key>" Apps/iOS/Info.plist; then
    fail "Apps/iOS/Info.plist is missing required TCC privacy key: ${key} (causes instant SIGABRT on device)."
  fi
done
# 3b. Verify ProMotion 120Hz frame-rate unlock key on iOS
if ! grep -q "<key>CADisableMinimumFrameDurationOnPhone</key>" Apps/iOS/Info.plist; then
  fail "Apps/iOS/Info.plist is missing CADisableMinimumFrameDurationOnPhone (required for 120Hz ProMotion on iPhone Pro)."
fi
for key in NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
  if ! grep -q "<key>${key}</key>" Apps/macOS/Info.plist; then
    fail "Apps/macOS/Info.plist is missing required TCC privacy key: ${key}."
  fi
done

# 4. Lint Info.plist files when plutil is available (macOS runners)
if command -v plutil >/dev/null 2>&1; then
  for plist in Apps/iOS/Info.plist Apps/macOS/Info.plist; do
    if ! plutil -lint "$plist" >/dev/null; then
      fail "Invalid plist syntax: $plist"
    fi
  done
fi

# 5. Ban unscoped withAnimation(...repeatForever) inside Packages (leaks animation into LazyVStack/List)
if grep -rnE "withAnimation\(.*repeatForever" Packages/ 2>/dev/null; then
  fail "Found unscoped withAnimation(...repeatForever) — use scoped PhaseAnimator + .transaction { \$0.animation = nil } to prevent chat viewport jumping."
fi

# 6. Ensure AVAudioEngine installTap guards both sampleRate > 0 and channelCount > 0
VOICE_FILE="Packages/HappyClawVoice/Sources/HappyClawVoice/VoiceCaptureSession.swift"
if [ ! -f "$VOICE_FILE" ] || ! grep -q "channelCount > 0" "$VOICE_FILE" || ! grep -q "sampleRate > 0" "$VOICE_FILE"; then
  fail "$VOICE_FILE must validate both sampleRate > 0 and channelCount > 0 before AVAudioEngine.installTap."
fi
if [ -f "$VOICE_FILE" ] && ! grep -q 'if tapInstalled { engine.inputNode.removeTap' "$VOICE_FILE"; then
  fail "$VOICE_FILE must release only taps that were installed."
fi

if [ "$FAILURES" -gt 0 ]; then
  echo "❌ Crash & stability guard failed with $FAILURES violation(s)." >&2
  exit 1
fi

echo "✅ All static crash-safety & layout-stability guards passed."
