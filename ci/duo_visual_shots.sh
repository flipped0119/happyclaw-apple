#!/usr/bin/env bash
# One-command iPhone Duo / iPad full-load visual inspection capture for HappyClaw Apple.
# Produces 4 core screenshots into scratch/duo-visual-check/ (or --out-dir) for `Read` inspection:
#   01-duo-unfolded-drawer.png             Duo unfolded landscape idle + floating Liquid Glass drawer
#   02-duo-folded-scrolled-translucent.png Duo folded outer screen scrolled away from bottom (translucent footer)
#   03-duo-full-load-compound.png          Full-load compound state (thinking + queued tray + background tasks)
#   04-settings-sheet.png                  Single-column native Settings Sheet
#
# Usage:
#   bash ci/duo_visual_shots.sh [options]
#   bash ci/duo_visual_shots.sh --dry-run
#   bash ci/duo_visual_shots.sh --self-test
#
# Compatible with bash 3.2 (macOS default) and GNU bash (Linux CI).
set -euo pipefail

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
ROOT_DIR="${HC_DUO_VISUAL_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
XCRUN="${HC_DUO_XCRUN:-xcrun}"
DEV_BIN="${HC_DUO_DEV:-dev}"
PY="${HC_DUO_PYTHON:-python3}"

OUT_DIR_REL="scratch/duo-visual-check"
BUNDLE_ID="${HC_DUO_BUNDLE_ID:-}"
APP_PATH="${HC_DUO_APP_PATH:-}"
DEVICE_FAMILY="auto"
DO_BUILD=0
KEEP_SIM=0
DRY_RUN=0
SELF_TEST=0

CREATED_SIM_UDID=""
ACTIVE_SESSION=""
SELF_TEST_TMP=""

usage() {
  cat <<'EOF'
Usage: bash ci/duo_visual_shots.sh [options]

Options:
  --out-dir <path>             Output directory (default: scratch/duo-visual-check)
  --bundle-id <id>             iOS app bundle identifier (default: HAPPYCLAW_BUNDLE_ID from Config.defaults.xcconfig)
  --app-path <path>            Path to HappyClaw.app bundle to install on the ephemeral simulator
  --build                      Build iOS simulator app via `dev build-ios` before capturing
  --device-family <auto|duo|ipad>
                               Simulator family preference (default: auto = prefer iPhone Duo, fallback iPad)
  --keep-sim                   Keep the ephemeral simulator after exit (default: auto shutdown & delete)
  --dry-run                    Resolve simulator spec & print the 4-shot plan without booting or capturing
  --self-test                  Run hermetic self-test with stubbed xcrun/dev (works on Linux & macOS)
  -h, --help                   Show this help message
EOF
}

resolve_default_bundle_id() {
  local xcconfig="$ROOT_DIR/Config.defaults.xcconfig"
  if [ -f "$xcconfig" ]; then
    local parsed
    parsed="$(awk -F'=' '/^[[:space:]]*HAPPYCLAW_BUNDLE_ID[[:space:]]*=/{gsub(/[[:space:]]+/, "", $2); print $2; exit}' "$xcconfig")"
    if [ -n "$parsed" ]; then
      printf '%s\n' "$parsed"
      return 0
    fi
  fi
  printf '%s\n' "io.happyclaw.ios"
}

resolve_out_dir() {
  local raw="$1"
  case "$raw" in
    /*) printf '%s\n' "$raw" ;;
    *) printf '%s/%s\n' "$ROOT_DIR" "$raw" ;;
  esac
}

# Reads `simctl list -j` on stdin and outputs a runtime-compatible pair:
#   <runtime_id>\t<devicetype_id>\t<devicetype_name>\t<is_foldable>
select_sim_spec() {
  local family="$1"
  HC_FAMILY="$family" "$PY" -I -c '
import json, os, re, sys

family = os.environ["HC_FAMILY"]
data = json.load(sys.stdin)

def ver_key(v):
    return tuple(int(p) for p in re.findall(r"\d+", str(v)))

def runtime_code(rt):
    parts = list(ver_key(rt.get("version") or rt.get("identifier")))
    while len(parts) < 3:
        parts.append(0)
    return (parts[0] << 16) | (parts[1] << 8) | parts[2]

runtimes = [
    rt for rt in data.get("runtimes", [])
    if rt.get("isAvailable", True)
    and ("iOS" in str(rt.get("identifier", "")) or "iOS" in str(rt.get("name", "")))
]
if not runtimes:
    sys.stderr.write("ERROR: no available iOS simulator runtime found.\n")
    sys.exit(1)
runtimes.sort(key=lambda rt: ver_key(rt.get("version") or rt.get("identifier")), reverse=True)

all_types = data.get("devicetypes", [])

def supports_type(rt, dt):
    supported = rt.get("supportedDeviceTypes")
    if supported is not None:
        ids = {str(item.get("identifier", "")) for item in supported if isinstance(item, dict)}
        if dt.get("identifier") not in ids:
            return False
    code = runtime_code(rt)
    min_v = dt.get("minRuntimeVersion")
    max_v = dt.get("maxRuntimeVersion")
    if isinstance(min_v, int) and min_v > 0 and code < min_v:
        return False
    if isinstance(max_v, int) and max_v > 0 and code > max_v:
        return False
    return True

def is_duo(dt):
    return "iPhone Duo" in str(dt.get("name", "")) or "iPhone-Duo" in str(dt.get("identifier", ""))

def is_ipad(dt):
    return str(dt.get("name", "")).startswith("iPad")

def ipad_rank(dt):
    name = str(dt.get("name", ""))
    lower = name.lower()
    if "ipad mini" in lower:
        tier = -1
    elif "ipad pro" in lower:
        tier = 2
    elif "ipad air" in lower:
        tier = 1
    else:
        tier = 0
    return (tier, ver_key(name), name)

def pick_best(predicate, rank_fn):
    for rt in runtimes:
        matches = [dt for dt in all_types if predicate(dt) and supports_type(rt, dt)]
        if matches:
            matches.sort(key=rank_fn, reverse=True)
            return rt["identifier"], matches[0]
    return None

duo_rank = lambda dt: (ver_key(dt.get("name", "")), str(dt.get("name", "")))
result = None
is_foldable = "0"
if family == "duo":
    result = pick_best(is_duo, duo_rank)
    if result:
        is_foldable = "1"
elif family == "ipad":
    result = pick_best(is_ipad, ipad_rank)
elif family == "auto":
    result = pick_best(is_duo, duo_rank)
    if result:
        is_foldable = "1"
    else:
        result = pick_best(is_ipad, ipad_rank)
else:
    sys.stderr.write(f"ERROR: unsupported device family: {family}\n")
    sys.exit(2)

if not result:
    sys.stderr.write(f"ERROR: no runtime-compatible simulator devicetype found for family={family}.\n")
    sys.exit(1)

runtime_id, chosen = result
print("\t".join([runtime_id, chosen["identifier"], chosen["name"], is_foldable]))
'
}

discover_app_bundle() {
  if [ -n "$APP_PATH" ]; then
    printf '%s\n' "$APP_PATH"
    return 0
  fi
  local search_roots=()
  if [ -n "${XCSLOT_DERIVED_DATA:-}" ]; then
    search_roots+=("$XCSLOT_DERIVED_DATA")
  fi
  search_roots+=("$ROOT_DIR/DerivedData")
  local root found
  for root in "${search_roots[@]}"; do
    [ -d "$root" ] || continue
    found="$(find "$root" -maxdepth 5 -type d -path '*/Build/Products/Debug-iphonesimulator/HappyClaw.app' -print -quit 2>/dev/null || true)"
    if [ -n "$found" ]; then
      printf '%s\n' "$found"
      return 0
    fi
  done
  return 0
}

cleanup() {
  local rc=$?
  local delete_failed=0
  if [ -n "${ACTIVE_SESSION:-}" ]; then
    "$DEV_BIN" ui close --session "$ACTIVE_SESSION" >/dev/null 2>&1 || true
    ACTIVE_SESSION=""
  fi
  if [ -n "${CREATED_SIM_UDID:-}" ] && [ "$KEEP_SIM" -eq 0 ]; then
    local udid="$CREATED_SIM_UDID"
    "$XCRUN" simctl shutdown "$udid" >/dev/null 2>&1 || true
    if ! "$XCRUN" simctl delete "$udid" >/dev/null 2>&1; then
      echo "ERROR: failed to delete temporary simulator ${udid}; run 'xcrun simctl delete ${udid}' manually." >&2
      delete_failed=1
    else
      CREATED_SIM_UDID=""
    fi
  fi
  if [ -n "${SELF_TEST_TMP:-}" ]; then
    rm -rf -- "$SELF_TEST_TMP"
    SELF_TEST_TMP=""
  fi
  if [ "$rc" -eq 0 ] && [ "$delete_failed" -ne 0 ]; then
    exit 1
  fi
  return "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ui_has() {
  local selector="$1"
  "$DEV_BIN" ui find "$selector" exists --session "$ACTIVE_SESSION" >/dev/null 2>&1
}

ui_wait() {
  local selector="$1" timeout_ms="${2:-8000}"
  "$DEV_BIN" ui wait "$selector" "$timeout_ms" --session "$ACTIVE_SESSION" >/dev/null
}

ui_wait_text() {
  local needle="$1" timeout_ms="${2:-10000}"
  "$DEV_BIN" ui wait text "$needle" "$timeout_ms" --session "$ACTIVE_SESSION" >/dev/null
}

ensure_drawer_open() {
  if ! ui_has 'id="sidebar-list"'; then
    "$DEV_BIN" ui press 'id="collapsed-rail-expand"' --settle --session "$ACTIVE_SESSION" >/dev/null
  fi
  ui_wait 'id="sidebar-list"' 8000
}

capture_shot() {
  local out_file="$1"
  if ! "$DEV_BIN" ui screenshot --out "$out_file" --session "$ACTIVE_SESSION" >/dev/null 2>&1; then
    "$XCRUN" simctl io "$CREATED_SIM_UDID" screenshot "$out_file" >/dev/null
  fi
  if [ ! -s "$out_file" ]; then
    echo "ERROR: screenshot missing or empty: $out_file" >&2
    return 1
  fi
}

run_capture() {
  [ -n "$BUNDLE_ID" ] || BUNDLE_ID="$(resolve_default_bundle_id)"
  local out_dir
  out_dir="$(resolve_out_dir "$OUT_DIR_REL")"

  local sim_json spec runtime_id devicetype_id devicetype_name is_foldable
  sim_json="$("$XCRUN" simctl list -j)"
  spec="$(printf '%s' "$sim_json" | select_sim_spec "$DEVICE_FAMILY")"
  IFS=$'\t' read -r runtime_id devicetype_id devicetype_name is_foldable <<< "$spec"

  local shot1 shot2 shot3 shot4
  if [ "$is_foldable" = "1" ]; then
    shot1="$out_dir/01-duo-unfolded-drawer.png"
    shot2="$out_dir/02-duo-folded-scrolled-translucent.png"
    shot3="$out_dir/03-duo-full-load-compound.png"
  else
    shot1="$out_dir/01-ipad-landscape-drawer.png"
    shot2="$out_dir/02-ipad-portrait-scrolled-translucent.png"
    shot3="$out_dir/03-ipad-full-load-compound.png"
  fi
  shot4="$out_dir/04-settings-sheet.png"

  if [ "$DRY_RUN" -eq 1 ]; then
    echo "Dry-run plan (no simulator created):"
    echo "  device_family:      $DEVICE_FAMILY"
    echo "  devicetype:         $devicetype_name ($devicetype_id)"
    echo "  runtime:            $runtime_id"
    echo "  foldable_duo:       $is_foldable"
    echo "  duo_folded_covered: $is_foldable"
    echo "  bundle_id:          $BUNDLE_ID"
    echo "  out_dir:            $out_dir"
    echo "  shot_1:             $shot1"
    echo "  shot_2:             $shot2"
    echo "  shot_3:             $shot3"
    echo "  shot_4:             $shot4"
    if [ "$is_foldable" != "1" ]; then
      echo "  note:               iPad fallback is non-foldable; Duo folded outer-screen check (02-duo-folded-scrolled-translucent.png) is NOT covered."
    fi
    return 0
  fi

  command -v "$DEV_BIN" >/dev/null 2>&1 || { echo "ERROR: '$DEV_BIN' CLI not found in PATH." >&2; return 1; }

  if [ "$DO_BUILD" -eq 1 ]; then
    (cd "$ROOT_DIR" && "$DEV_BIN" build-ios)
  fi

  local resolved_app
  resolved_app="$(discover_app_bundle)"
  if [ -z "$resolved_app" ] || [ ! -d "$resolved_app" ]; then
    echo "ERROR: HappyClaw.app not found. Pass --build or --app-path <path-to-HappyClaw.app>." >&2
    return 1
  fi

  mkdir -p "$out_dir"
  # Clear managed screenshot filenames from prior runs so stale Duo/iPad artifacts cannot masquerade
  # as fresh evidence from the current run.
  rm -f \
    "$out_dir/01-duo-unfolded-drawer.png" \
    "$out_dir/02-duo-folded-scrolled-translucent.png" \
    "$out_dir/03-duo-full-load-compound.png" \
    "$out_dir/01-ipad-landscape-drawer.png" \
    "$out_dir/02-ipad-portrait-scrolled-translucent.png" \
    "$out_dir/03-ipad-full-load-compound.png" \
    "$out_dir/04-settings-sheet.png"

  local sim_name="hc-duo-visual-$$"
  CREATED_SIM_UDID="$("$XCRUN" simctl create "$sim_name" "$devicetype_id" "$runtime_id" | tr -d '[:space:]')"
  [ -n "$CREATED_SIM_UDID" ] || { echo "ERROR: simctl create returned empty UDID." >&2; return 1; }

  if [ "${HC_DUO_SLIM_SIM:-1}" = "1" ] && [ -f "$ROOT_DIR/ci/sim_slim.sh" ] && [ "$XCRUN" = "xcrun" ]; then
    bash "$ROOT_DIR/ci/sim_slim.sh" "$CREATED_SIM_UDID" >/dev/null 2>&1 || true
  fi

  "$XCRUN" simctl boot "$CREATED_SIM_UDID" >/dev/null
  "$XCRUN" simctl bootstatus "$CREATED_SIM_UDID" -b >/dev/null
  "$XCRUN" simctl install "$CREATED_SIM_UDID" "$resolved_app" >/dev/null

  ACTIVE_SESSION="hc-duo-visual-$$"

  # Shot 1: Unfolded Duo landscape idle + floating Liquid Glass drawer
  "$DEV_BIN" ui open "$BUNDLE_ID" \
    --session "$ACTIVE_SESSION" \
    --udid "$CREATED_SIM_UDID" \
    --relaunch \
    --no-snapshot \
    --launch-args=--demo \
    --launch-args=--demo-long-history=60 \
    --launch-args=--reset-read-anchors >/dev/null
  if [ "$is_foldable" = "1" ]; then
    "$DEV_BIN" ui fold open --session "$ACTIVE_SESSION" >/dev/null
  fi
  "$DEV_BIN" ui orientation landscape-left --session "$ACTIVE_SESSION" >/dev/null
  ensure_drawer_open
  capture_shot "$shot1"

  # Shot 2: On foldable Duo, fold closed to verify compact outer screen translucency;
  # on non-foldable iPad fallback, capture portrait translucency under an explicit iPad filename
  # (never masquerading iPad portrait as a Duo folded outer-screen check).
  if ui_has 'id="sidebar-collapse-button"'; then
    "$DEV_BIN" ui press 'id="sidebar-collapse-button"' --settle --session "$ACTIVE_SESSION" >/dev/null
  fi
  if [ "$is_foldable" = "1" ]; then
    "$DEV_BIN" ui fold closed --session "$ACTIVE_SESSION" >/dev/null
  else
    "$DEV_BIN" ui orientation portrait --session "$ACTIVE_SESSION" >/dev/null
  fi
  if ! ui_has 'id="chat-message-scroll"'; then
    "$DEV_BIN" ui press 'id="feed-session-web:home::main"' --settle --session "$ACTIVE_SESSION" >/dev/null
  fi
  ui_wait 'id="chat-message-scroll"' 8000
  "$DEV_BIN" ui scroll up 0.65 --settle --session "$ACTIVE_SESSION" >/dev/null
  ui_wait 'id="chat-jump-to-bottom-button"' 8000
  capture_shot "$shot2"

  # Shot 3: Full-load compound state (live thinking preview + detached 32pt queued tray + background capsule)
  # `--demo-token-ms=1200` sustains the ~15-token thinking sequence for ~18s so active thinking
  # remains visible through composer fill, queued follow-up submission, and screenshot capture.
  "$DEV_BIN" ui open "$BUNDLE_ID" \
    --session "$ACTIVE_SESSION" \
    --udid "$CREATED_SIM_UDID" \
    --relaunch \
    --no-snapshot \
    --launch-args=--demo \
    --launch-args=--demo-long-history=60 \
    --launch-args=--demo-work-items \
    --launch-args=--demo-long-reply \
    --launch-args=--demo-autostream=2 \
    --launch-args=--demo-token-ms=1200 \
    --launch-args=--reset-read-anchors >/dev/null
  if [ "$is_foldable" = "1" ]; then
    "$DEV_BIN" ui fold open --session "$ACTIVE_SESSION" >/dev/null
  fi
  "$DEV_BIN" ui orientation landscape-left --session "$ACTIVE_SESSION" >/dev/null
  ui_wait 'id="chat-background-work-capsule"' 10000
  ui_wait_text "思考中" 12000
  "$DEV_BIN" ui fill 'id="chat-composer-input"' "Queued follow-up check" --settle --session "$ACTIVE_SESSION" >/dev/null
  "$DEV_BIN" ui press 'id="chat-send-button"' --settle --session "$ACTIVE_SESSION" >/dev/null
  ui_wait 'id="chat-queued-followups-toggle"' 8000
  ui_wait 'id="chat-background-work-capsule"' 5000
  ui_wait_text "思考中" 3000
  capture_shot "$shot3"

  # Shot 4: Single-column native Settings Sheet
  ensure_drawer_open
  "$DEV_BIN" ui press 'id="sidebar-workspace-menu"' --settle --session "$ACTIVE_SESSION" >/dev/null
  "$DEV_BIN" ui press 'id="section-bar-platform"' --settle --session "$ACTIVE_SESSION" >/dev/null
  ui_wait 'id="settings-sheet-close"' 8000
  capture_shot "$shot4"

  if [ "$is_foldable" = "1" ]; then
    echo "Duo visual inspection shots saved to ${out_dir}:"
  else
    echo "WARNING: non-foldable iPad fallback cannot verify Duo folded outer-screen posture; 02-duo-folded-scrolled-translucent.png was NOT produced." >&2
    echo "iPad fallback visual inspection shots saved to ${out_dir} (Duo folded posture NOT covered):"
  fi
  printf '  %s\n' "$shot1" "$shot2" "$shot3" "$shot4"
}

run_self_test() {
  local tmp bin repo log out_dry out_err rc
  tmp="$(mktemp -d)"
  SELF_TEST_TMP="$tmp"
  bin="$tmp/bin"
  repo="$tmp/repo"
  log="$tmp/calls.log"
  mkdir -p "$bin" "$repo/ci" "$repo/DerivedData/Build/Products/Debug-iphonesimulator/HappyClaw.app"
  printf 'HAPPYCLAW_BUNDLE_ID = io.happyclaw.ios\n' > "$repo/Config.defaults.xcconfig"

  # Stub xcrun supporting duo/ipad/incompatible-duo catalogs and delete failure injection
  cat > "$bin/xcrun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'xcrun %s\n' "$*" >> "$STUB_LOG"
if [ "${1:-}" = "simctl" ] && [ "${2:-}" = "list" ]; then
  if [ "$#" -ne 3 ] || [ "${3:-}" != "-j" ]; then
    echo "stub xcrun: expected 'simctl list -j', got: $*" >&2
    exit 64
  fi
  case "${STUB_CATALOG:-duo}" in
    duo)
      cat <<'JSON'
{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-3","version":"27.3","isAvailable":true,"name":"iOS 27.3","supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"},{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4"}]}],"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo","name":"iPhone Duo","minRuntimeVersion":1769728},{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4","name":"iPad Pro 13-inch (M4)","minRuntimeVersion":1703936}]}
JSON
      ;;
    incompatible-duo)
      cat <<'JSON'
{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-2","version":"26.2","isAvailable":true,"name":"iOS 26.2","supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4"}]}],"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo","name":"iPhone Duo","minRuntimeVersion":1769728},{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4","name":"iPad Pro 13-inch (M4)","minRuntimeVersion":1703936}]}
JSON
      ;;
    ipad)
      cat <<'JSON'
{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","version":"27.2","isAvailable":true,"name":"iOS 27.2","supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4"},{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-mini-A17-Pro"}]}],"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4","name":"iPad Pro 13-inch (M4)"},{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-mini-A17-Pro","name":"iPad mini (A17 Pro)"}]}
JSON
      ;;
  esac
  exit 0
fi
if [ "${1:-}" = "simctl" ] && [ "${2:-}" = "create" ]; then
  printf '%s\n' "11111111-2222-3333-4444-555555555555"
  exit 0
fi
if [ "${1:-}" = "simctl" ] && [ "${2:-}" = "delete" ] && [ "${STUB_FAIL_DELETE:-0}" = "1" ]; then
  exit 9
fi
exit 0
EOF
  chmod +x "$bin/xcrun"

  # Stub dev supporting normal capture and injected mid-run failure via STUB_FAIL_ON
  cat > "$bin/dev" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'dev %s\n' "$*" >> "$STUB_LOG"
if [ -n "${STUB_FAIL_ON:-}" ] && [[ "$*" == *"$STUB_FAIL_ON"* ]]; then
  echo "injected failure on $STUB_FAIL_ON" >&2
  exit 42
fi
if [ "${1:-}" = "ui" ] && [ "${2:-}" = "find" ]; then
  # Simulate drawer collapsed initially so ensure_drawer_open exercises the expand transition.
  if [[ "$*" == *'id="sidebar-list"'* ]]; then
    exit 1
  fi
  exit 0
fi
if [ "${1:-}" = "ui" ] && [ "${2:-}" = "screenshot" ]; then
  out=""
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --out) out="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  if [ -n "$out" ]; then
    printf 'PNG-STUB' > "$out"
  fi
fi
exit 0
EOF
  chmod +x "$bin/dev"

  # 1. Dry-run prefers compatible iPhone Duo and never creates a simulator
  : > "$log"
  out_dry="$(STUB_LOG="$log" STUB_CATALOG="duo" HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" --dry-run)"
  grep -qF "devicetype:         iPhone Duo" <<< "$out_dry"
  grep -qF "foldable_duo:       1" <<< "$out_dry"
  grep -qF "duo_folded_covered: 1" <<< "$out_dry"
  grep -qF "01-duo-unfolded-drawer.png" <<< "$out_dry"
  grep -qF "02-duo-folded-scrolled-translucent.png" <<< "$out_dry"
  grep -qF "04-settings-sheet.png" <<< "$out_dry"
  if grep -qF "simctl create" "$log"; then
    echo "SELF-TEST FAIL: --dry-run must not call simctl create" >&2
    exit 1
  fi

  # 2. Incompatible Duo devicetype for installed runtime falls back to compatible iPad without claiming Duo folded coverage
  : > "$log"
  out_dry="$(STUB_LOG="$log" STUB_CATALOG="incompatible-duo" HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" --dry-run)"
  grep -qF "devicetype:         iPad Pro 13-inch (M4)" <<< "$out_dry"
  grep -qF "foldable_duo:       0" <<< "$out_dry"
  grep -qF "duo_folded_covered: 0" <<< "$out_dry"
  grep -qF "02-ipad-portrait-scrolled-translucent.png" <<< "$out_dry"

  # 3. iPad-only catalog prefers iPad Pro over iPad mini (A17 Pro)
  : > "$log"
  out_dry="$(STUB_LOG="$log" STUB_CATALOG="ipad" HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" --dry-run)"
  grep -qF "devicetype:         iPad Pro 13-inch (M4)" <<< "$out_dry"
  grep -qF "foldable_duo:       0" <<< "$out_dry"

  # 4. Explicit --device-family ipad overrides Duo
  : > "$log"
  out_dry="$(STUB_LOG="$log" STUB_CATALOG="duo" HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" --device-family ipad --dry-run)"
  grep -qF "devicetype:         iPad Pro 13-inch (M4)" <<< "$out_dry"
  grep -qF "foldable_duo:       0" <<< "$out_dry"

  # 5. Full mocked Duo run establishes landscape, verifies all target states, seeds queued follow-up, and cleans up
  : > "$log"
  STUB_LOG="$log" STUB_CATALOG="duo" HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" >/dev/null
  for f in \
    01-duo-unfolded-drawer.png \
    02-duo-folded-scrolled-translucent.png \
    03-duo-full-load-compound.png \
    04-settings-sheet.png; do
    [ -s "$repo/scratch/duo-visual-check/$f" ] || { echo "SELF-TEST FAIL: missing $f" >&2; exit 1; }
  done
  grep -qF "xcrun simctl list -j" "$log"
  grep -qF "dev ui orientation landscape-left" "$log"
  grep -qF "dev ui fold open" "$log"
  grep -qF "dev ui fold closed" "$log"
  grep -qF 'id="chat-jump-to-bottom-button"' "$log"
  grep -qF "dev ui wait text 思考中" "$log"
  grep -qF 'id="chat-composer-input"' "$log"
  grep -qF 'id="chat-queued-followups-toggle"' "$log"
  grep -qF 'id="settings-sheet-close"' "$log"
  grep -qF "dev ui close" "$log"
  grep -qF "xcrun simctl shutdown 11111111-2222-3333-4444-555555555555" "$log"
  grep -qF "xcrun simctl delete 11111111-2222-3333-4444-555555555555" "$log"

  # 6. Full mocked iPad fallback purges stale Duo screenshots, never writes 02-duo-folded-scrolled-translucent.png, and warns explicitly
  : > "$log"
  mkdir -p "$tmp/ipad-out"
  printf 'STALE-DUO-PNG' > "$tmp/ipad-out/02-duo-folded-scrolled-translucent.png"
  out_err="$(STUB_LOG="$log" STUB_CATALOG="ipad" HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" --out-dir "$tmp/ipad-out" 2>&1 >/dev/null)"
  [ ! -e "$tmp/ipad-out/02-duo-folded-scrolled-translucent.png" ] || { echo "SELF-TEST FAIL: iPad fallback must purge stale 02-duo-folded-scrolled-translucent.png" >&2; exit 1; }
  [ -s "$tmp/ipad-out/02-ipad-portrait-scrolled-translucent.png" ] || { echo "SELF-TEST FAIL: missing 02-ipad-portrait-scrolled-translucent.png" >&2; exit 1; }
  grep -qF "02-duo-folded-scrolled-translucent.png was NOT produced" <<< "$out_err"

  # 7. Failed required UI interaction (Settings navigation) fails non-zero and cleans up temp simulator
  : > "$log"
  rc=0
  STUB_LOG="$log" STUB_CATALOG="duo" STUB_FAIL_ON="section-bar-platform" HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" --out-dir "$tmp/fail-ui" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "SELF-TEST FAIL: expected non-zero exit when required UI interaction fails" >&2; exit 1; }
  grep -qF "dev ui close" "$log"
  grep -qF "xcrun simctl delete 11111111-2222-3333-4444-555555555555" "$log"

  # 8. Mid-run fold failure triggers trap cleanup
  : > "$log"
  rc=0
  STUB_LOG="$log" STUB_CATALOG="duo" STUB_FAIL_ON="fold closed" HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" --out-dir "$tmp/fail-fold" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "SELF-TEST FAIL: expected non-zero exit on injected fold failure" >&2; exit 1; }
  grep -qF "xcrun simctl delete 11111111-2222-3333-4444-555555555555" "$log"

  # 9. Failed simctl delete reports undeleted UDID and fails an otherwise successful run
  : > "$log"
  rc=0
  out_err="$(STUB_LOG="$log" STUB_CATALOG="duo" STUB_FAIL_DELETE=1 HC_DUO_VISUAL_ROOT="$repo" HC_DUO_XCRUN="$bin/xcrun" HC_DUO_DEV="$bin/dev" \
    bash "$SCRIPT_PATH" --out-dir "$tmp/fail-del" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "SELF-TEST FAIL: expected non-zero exit when simctl delete fails" >&2; exit 1; }
  grep -qF "11111111-2222-3333-4444-555555555555" <<< "$out_err"

  # 10. Unknown CLI argument is rejected cleanly
  rc=0
  bash "$SCRIPT_PATH" --no-such-flag >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || { echo "SELF-TEST FAIL: unknown flag should exit 2, got $rc" >&2; exit 1; }

  echo "duo_visual_shots.sh self-test: passed (10 scenarios)"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out-dir)
      [ "$#" -ge 2 ] || { echo "ERROR: --out-dir requires a value" >&2; exit 2; }
      OUT_DIR_REL="$2"; shift 2 ;;
    --bundle-id)
      [ "$#" -ge 2 ] || { echo "ERROR: --bundle-id requires a value" >&2; exit 2; }
      BUNDLE_ID="$2"; shift 2 ;;
    --app-path)
      [ "$#" -ge 2 ] || { echo "ERROR: --app-path requires a value" >&2; exit 2; }
      APP_PATH="$2"; shift 2 ;;
    --device-family)
      [ "$#" -ge 2 ] || { echo "ERROR: --device-family requires a value" >&2; exit 2; }
      DEVICE_FAMILY="$2"; shift 2 ;;
    --build)
      DO_BUILD=1; shift ;;
    --keep-sim)
      KEEP_SIM=1; shift ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    --self-test)
      SELF_TEST=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 2 ;;
  esac
done

case "$DEVICE_FAMILY" in
  auto|duo|ipad) ;;
  *) echo "ERROR: --device-family must be auto, duo, or ipad (got '$DEVICE_FAMILY')" >&2; exit 2 ;;
esac

if [ "$SELF_TEST" -eq 1 ]; then
  run_self_test
  exit 0
fi

run_capture
