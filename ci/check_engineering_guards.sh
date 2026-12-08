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

# 2. Forbid dangerous force-unwraps / fatal traps in production Sources/Apps (POSIX ERE compatible on BSD & GNU grep)
if grep -rnE --include='*.swift' '(^|[^[:alnum:]_])(try!|as!|fatalError\(|preconditionFailure\()' Apps/iOS/Sources Apps/macOS/Sources Packages/*/Sources 2>/dev/null; then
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

echo "All engineering & crash-safety guards passed."
