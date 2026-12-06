#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "Running HappyClaw Apple engineering & crash-safety guards..."

# 1. Forbid Dictionary(uniqueKeysWithValues:) in production Sources/Apps (crashes via fatalError on duplicate server/cache keys)
if grep -rn --include='*.swift' "Dictionary(uniqueKeysWithValues:" Apps/iOS/Sources Apps/macOS/Sources Packages/*/Sources 2>/dev/null; then
  echo "ERROR: Found Dictionary(uniqueKeysWithValues:) in production code. Use Dictionary(..., uniquingKeysWith: { _, latest in latest }) instead." >&2
  exit 1
fi

# 2. Forbid dangerous force-unwraps / fatal traps in production Sources/Apps
if grep -rnE --include='*.swift' '\b(try!|as!|fatalError\(|preconditionFailure\()' Apps/iOS/Sources Apps/macOS/Sources Packages/*/Sources 2>/dev/null; then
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

# 4. Ensure iOS Info.plist declares every required TCC privacy usage description matching referenced Apple frameworks
IOS_PLIST="Apps/iOS/Info.plist"
check_plist_key() {
  local key="$1"
  local reason="$2"
  if ! grep -q "<key>${key}</key>" "$IOS_PLIST"; then
    echo "ERROR: ${IOS_PLIST} is missing required privacy key <key>${key}</key> (${reason})." >&2
    exit 1
  fi
}

if grep -rq --include='*.swift' 'LAContext' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "NSFaceIDUsageDescription" "LAContext biometric authentication"
fi
if grep -rq --include='*.swift' 'AVAudioEngine' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "NSMicrophoneUsageDescription" "AVAudioEngine audio capture"
fi
if grep -rq --include='*.swift' 'SFSpeechRecognizer' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "NSSpeechRecognitionUsageDescription" "SFSpeechRecognizer speech dictation"
fi
if grep -rq --include='*.swift' 'PhotosPicker' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "NSPhotoLibraryUsageDescription" "PhotosPicker photo library access"
fi
if grep -rq --include='*.swift' 'AVCaptureDevice' Apps/iOS/Sources Packages/*/Sources; then
  check_plist_key "NSCameraUsageDescription" "AVCaptureDevice camera / QR scanning"
fi

# 5. Validate plist XML well-formedness (plutil on macOS, xmllint/python fallback elsewhere)
for plist in Apps/iOS/Info.plist Apps/macOS/Info.plist ci/ExportOptions.plist; do
  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$plist" >/dev/null
  else
    python3 -c 'import plistlib, sys; plistlib.load(open(sys.argv[1], "rb"))' "$plist"
  fi
done

echo "All engineering & crash-safety guards passed."
