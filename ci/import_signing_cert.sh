#!/usr/bin/env bash
set -euo pipefail

# Imports a reusable Apple Development PKCS#12 certificate into an isolated temporary
# macOS keychain so `xcodebuild archive -allowProvisioningUpdates` reuses a fixed
# certificate instead of minting & revoking a new ephemeral "Created via API" cert
# on every TestFlight run (which triggers Apple "Certificate Revoked" emails).
#
# Usage:
#   bash ci/import_signing_cert.sh              # Import from APPLE_DEV_CERT_P12_BASE64 + APPLE_DEV_CERT_PASSWORD
#   bash ci/import_signing_cert.sh --cleanup    # Remove only the temporary signing keychain from disk & search list
#   bash ci/import_signing_cert.sh --self-test  # End-to-end self-test (including failure cleanup & stale-lock recovery)

KEYCHAIN_LOCK_DIR="${HAPPYCLAW_KEYCHAIN_LOCK_DIR:-${TMPDIR:-/tmp}/hc-keychain-list.lock}"
KEYCHAIN_LOCK_STALE_SECONDS=120
LOCK_HELD_BY_ME=false
ACTIVE_LOCK_DIR=""

write_env() {
  local line="$1"
  if [ -n "${GITHUB_ENV:-}" ]; then
    printf '%s\n' "$line" >> "$GITHUB_ENV"
  fi
}

list_user_keychains() {
  while IFS= read -r line; do
    local cleaned
    cleaned="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
    if [ -n "$cleaned" ]; then
      printf '%s\n' "$cleaned"
    fi
  done < <(security list-keychains -d user)
}

search_list_contains() {
  local needle="$1"
  local current
  current="$(list_user_keychains)"
  grep -Fq -- "$needle" <<< "$current"
}

canonical_path() {
  local p="$1"
  if [ -e "$p" ]; then
    local dir base
    dir="$(cd "$(dirname "$p")" 2>/dev/null && pwd -P)" || dir="$(dirname "$p")"
    base="$(basename "$p")"
    printf '%s/%s\n' "$dir" "$base"
  else
    printf '%s\n' "$p"
  fi
}

is_lock_stale() {
  local lock_dir="$1"
  local now
  now="$(date +%s)"

  if [ -f "${lock_dir}/pid" ]; then
    local holder_pid
    holder_pid="$(cat "${lock_dir}/pid" 2>/dev/null || true)"
    if [[ "$holder_pid" =~ ^[0-9]+$ ]] && ! kill -0 "$holder_pid" 2>/dev/null; then
      return 0
    fi
  fi

  if [ -f "${lock_dir}/ts" ]; then
    local lock_ts
    lock_ts="$(cat "${lock_dir}/ts" 2>/dev/null || true)"
    if [[ "$lock_ts" =~ ^[0-9]+$ ]] && [ $((now - lock_ts)) -ge "$KEYCHAIN_LOCK_STALE_SECONDS" ]; then
      return 0
    fi
  else
    # Lock dir exists without metadata; check directory mtime in case creator died before writing pid/ts.
    local mtime
    mtime="$(stat -f %m "$lock_dir" 2>/dev/null || stat -c %Y "$lock_dir" 2>/dev/null || echo "$now")"
    if [ $((now - mtime)) -ge 15 ]; then
      return 0
    fi
  fi

  return 1
}

acquire_keychain_lock() {
  local lock_dir="${1:-$KEYCHAIN_LOCK_DIR}"
  local waited=0
  while ! mkdir "$lock_dir" 2>/dev/null; do
    if is_lock_stale "$lock_dir"; then
      local stale_tmp="${lock_dir}.stale.$$.${RANDOM:-0}"
      if mv "$lock_dir" "$stale_tmp" 2>/dev/null; then
        rm -rf "$stale_tmp" 2>/dev/null || true
      fi
      continue
    fi
    waited=$((waited + 1))
    if [ "$waited" -ge 120 ]; then
      echo "ERROR: Timed out waiting for keychain search-list lock at ${lock_dir}" >&2
      return 1
    fi
    sleep 0.5
  done
  LOCK_HELD_BY_ME=true
  ACTIVE_LOCK_DIR="$lock_dir"
  printf '%s\n' "$$" > "${lock_dir}/pid"
  date +%s > "${lock_dir}/ts"
}

release_keychain_lock() {
  local lock_dir="${1:-${ACTIVE_LOCK_DIR:-$KEYCHAIN_LOCK_DIR}}"
  if [ "$LOCK_HELD_BY_ME" = "true" ]; then
    rm -rf "$lock_dir" 2>/dev/null || true
    LOCK_HELD_BY_ME=false
    ACTIVE_LOCK_DIR=""
  fi
}

trap release_keychain_lock EXIT

add_keychain_to_search_list() {
  local target_kc="$1"
  local target_canon
  target_canon="$(canonical_path "$target_kc")"

  acquire_keychain_lock
  local updated=("$target_kc")
  while IFS= read -r entry; do
    if [ -z "$entry" ]; then
      continue
    fi
    local entry_canon
    entry_canon="$(canonical_path "$entry")"
    # Keep all other existing keychains untouched; prune missing stale happyclaw-signing entries.
    if [ "$entry" = "$target_kc" ] || [ "$entry_canon" = "$target_canon" ]; then
      continue
    fi
    if [[ "$entry" == *happyclaw-signing-*.keychain-db ]] && [ ! -f "$entry" ]; then
      continue
    fi
    updated+=("$entry")
  done < <(list_user_keychains)

  security list-keychains -d user -s "${updated[@]}"
  release_keychain_lock
}

remove_keychain_from_search_list() {
  local target_kc="$1"
  if [ -z "$target_kc" ]; then
    return 0
  fi
  local target_canon
  target_canon="$(canonical_path "$target_kc")"

  acquire_keychain_lock
  local remaining=()
  while IFS= read -r entry; do
    if [ -z "$entry" ]; then
      continue
    fi
    local entry_canon
    entry_canon="$(canonical_path "$entry")"
    if [ "$entry" = "$target_kc" ] || [ "$entry_canon" = "$target_canon" ]; then
      continue
    fi
    if [[ "$entry" == *happyclaw-signing-*.keychain-db ]] && [ ! -f "$entry" ]; then
      continue
    fi
    remaining+=("$entry")
  done < <(list_user_keychains)

  if [ "${#remaining[@]}" -gt 0 ]; then
    security list-keychains -d user -s "${remaining[@]}" >/dev/null 2>&1 || true
  fi
  release_keychain_lock
}

cleanup_keychain() {
  local kc="${1:-${HAPPYCLAW_SIGNING_KEYCHAIN:-}}"
  if [ -z "$kc" ]; then
    return 0
  fi
  remove_keychain_from_search_list "$kc"
  if [ -f "$kc" ]; then
    security delete-keychain "$kc" >/dev/null 2>&1 || rm -f "$kc"
    echo "Deleted temporary signing keychain: $kc"
  fi
}

extract_cert_serial() {
  local p12_file="$1"
  local p12_pass="$2"
  local cert_pem=""

  # Pass PKCS#12 password over stdin so it never appears in process argv (`ps`).
  if cert_pem="$(printf '%s\n' "$p12_pass" | openssl pkcs12 -legacy -in "$p12_file" -passin stdin -clcerts -nokeys 2>/dev/null)" && [ -n "$cert_pem" ]; then
    :
  else
    cert_pem="$(printf '%s\n' "$p12_pass" | openssl pkcs12 -in "$p12_file" -passin stdin -clcerts -nokeys 2>/dev/null || true)"
  fi

  if [ -n "$cert_pem" ]; then
    printf '%s\n' "$cert_pem" \
      | openssl x509 -noout -serial 2>/dev/null \
      | sed 's/^serial=//' | tr '[:lower:]' '[:upper:]' || true
  fi
}

import_cert() {
  # Run inside a subshell so an EXIT trap reliably cleans up work_dir, lock, and
  # partial keychain state on ANY `set -e` / signal abort without clobbering caller traps.
  (
    local p12_b64="${APPLE_DEV_CERT_P12_BASE64:-}"
    local p12_pass="${APPLE_DEV_CERT_PASSWORD:-}"

    if [ -z "$p12_b64" ]; then
      echo "APPLE_DEV_CERT_P12_BASE64 is not configured; falling back to ASC API automatic development signing."
      write_env "USING_FIXED_DEV_CERT=false"
      exit 0
    fi

    # Mark fixed-cert mode immediately so even if a subsequent step fails, downstream
    # `if: always()` ephemeral-cert cleanup never revokes the fixed reusable certificate.
    write_env "USING_FIXED_DEV_CERT=true"

    if [ -z "$p12_pass" ]; then
      echo "ERROR: APPLE_DEV_CERT_P12_BASE64 is set but APPLE_DEV_CERT_PASSWORD is empty." >&2
      exit 1
    fi

    local tmp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
    local work_dir=""
    local keychain_path="${HAPPYCLAW_SIGNING_KEYCHAIN:-${tmp_root%/}/happyclaw-signing-$$.keychain-db}"
    local import_succeeded=false

    # Record keychain path before mutating macOS keychain state so workflow `if: always()`
    # cleanup can always locate and remove it even if this process is killed mid-step.
    write_env "HAPPYCLAW_SIGNING_KEYCHAIN=${keychain_path}"

    on_import_exit() {
      release_keychain_lock || true
      if [ -n "$work_dir" ] && [ -d "$work_dir" ]; then
        rm -rf "$work_dir"
      fi
      if [ "$import_succeeded" != "true" ]; then
        cleanup_keychain "$keychain_path" >/dev/null 2>&1 || true
      fi
    }
    trap on_import_exit EXIT

    work_dir="$(mktemp -d "${tmp_root%/}/happyclaw-cert.XXXXXX")"
    chmod 700 "$work_dir"

    local p12_file="${work_dir}/dev-cert.p12"
    local keychain_pass
    keychain_pass="$(openssl rand -hex 24)"

    if ! printf '%s' "$p12_b64" | tr -d '[:space:]' | base64 --decode > "$p12_file"; then
      echo "ERROR: Failed to base64-decode APPLE_DEV_CERT_P12_BASE64." >&2
      exit 1
    fi
    chmod 600 "$p12_file"

    if [ ! -s "$p12_file" ]; then
      echo "ERROR: Decoded PKCS#12 file is empty." >&2
      exit 1
    fi

    # Remove any stale keychain at the same path before creating fresh.
    if [ -f "$keychain_path" ]; then
      cleanup_keychain "$keychain_path" >/dev/null 2>&1 || true
    fi

    security create-keychain -p "$keychain_pass" "$keychain_path"
    security set-keychain-settings -lut 21600 "$keychain_path"
    security unlock-keychain -p "$keychain_pass" "$keychain_path"

    # Insert only this temporary keychain into the search list (preserving all concurrent keychains).
    add_keychain_to_search_list "$keychain_path"

    # Note: macOS security(1) `import` only supports non-interactive PKCS#12 unlock via `-P`
    # (no stdin/file option exists in Apple's security CLI); OpenSSL serial extraction below uses `-passin stdin`.
    # Restrict ACL to Apple signing tools (no `-A`).
    security import "$p12_file" \
      -k "$keychain_path" \
      -P "$p12_pass" \
      -T /usr/bin/codesign \
      -T /usr/bin/security \
      -T /usr/bin/productbuild >/dev/null

    security set-key-partition-list \
      -S apple-tool:,apple:,codesign: \
      -s -k "$keychain_pass" \
      "$keychain_path" >/dev/null

    local imported_count
    imported_count="$(security find-certificate -a "$keychain_path" | grep -c '^keychain:' || true)"
    if [ "${imported_count:-0}" -lt 1 ]; then
      echo "ERROR: No certificate found in temporary keychain after import." >&2
      exit 1
    fi

    local cert_serial
    cert_serial="$(extract_cert_serial "$p12_file" "$p12_pass")"
    if [ -n "$cert_serial" ]; then
      write_env "PRESERVE_DEV_CERT_SERIAL=${cert_serial}"
    fi

    import_succeeded=true
    echo "Imported reusable signing certificate into temporary keychain (${imported_count} certificate(s) loaded)."
  )
}

run_self_test() {
  echo "Running ci/import_signing_cert.sh self-test..."
  # Run inside a subshell with an EXIT trap so even `set -e` failures always clean up
  # temp files, temp keychains, and locks.
  (
    local tmp_dir=""
    local test_kc=""
    local test_lock_dir=""

    cleanup_selftest() {
      if [ -n "$test_kc" ]; then
        cleanup_keychain "$test_kc" >/dev/null 2>&1 || true
      fi
      release_keychain_lock || true
      if [ -n "$test_lock_dir" ]; then
        rm -rf "$test_lock_dir" 2>/dev/null || true
      fi
      if [ -n "$tmp_dir" ] && [ -d "$tmp_dir" ]; then
        rm -rf "$tmp_dir"
      fi
    }
    trap cleanup_selftest EXIT

    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/hc-cert-selftest.XXXXXX")"
    chmod 700 "$tmp_dir"
    local test_env="${tmp_dir}/github.env"
    test_kc="${tmp_dir}/selftest.keychain-db"
    test_lock_dir="${tmp_dir}/stale-test.lock"

    # 1. Empty secret falls back gracefully without error.
    : > "$test_env"
    GITHUB_ENV="$test_env" APPLE_DEV_CERT_P12_BASE64="" APPLE_DEV_CERT_PASSWORD="" import_cert
    grep -qx "USING_FIXED_DEV_CERT=false" "$test_env"

    # 2. Missing password with non-empty base64 fails cleanly AND still emits USING_FIXED_DEV_CERT=true.
    : > "$test_env"
    if GITHUB_ENV="$test_env" APPLE_DEV_CERT_P12_BASE64="dGVzdA==" APPLE_DEV_CERT_PASSWORD="" import_cert 2>/dev/null; then
      echo "FAIL: Expected missing password to fail." >&2
      exit 1
    fi
    grep -qx "USING_FIXED_DEV_CERT=true" "$test_env"

    # 3. Corrupt PKCS#12 fails cleanly, deletes temp keychain, removes it from search list,
    #    AND emits both USING_FIXED_DEV_CERT=true and HAPPYCLAW_SIGNING_KEYCHAIN.
    : > "$test_env"
    if GITHUB_ENV="$test_env" HAPPYCLAW_SIGNING_KEYCHAIN="$test_kc" \
      APPLE_DEV_CERT_P12_BASE64="dGVzdA==" APPLE_DEV_CERT_PASSWORD="wrong-password" import_cert 2>/dev/null; then
      echo "FAIL: Expected corrupt PKCS#12 payload to fail." >&2
      exit 1
    fi
    grep -qx "USING_FIXED_DEV_CERT=true" "$test_env"
    grep -qx "HAPPYCLAW_SIGNING_KEYCHAIN=${test_kc}" "$test_env"
    if [ -f "$test_kc" ]; then
      echo "FAIL: Temporary keychain should be deleted on import failure." >&2
      exit 1
    fi
    if search_list_contains "$(basename "$test_kc")"; then
      echo "FAIL: Temporary keychain should be removed from search list on import failure." >&2
      exit 1
    fi

    # 4. Stale lock recovery: dead PID lock is reclaimed immediately without blocking.
    true &
    local dead_pid=$!
    wait "$dead_pid"
    mkdir -p "$test_lock_dir"
    printf '%s\n' "$dead_pid" > "${test_lock_dir}/pid"
    printf '%s\n' "1" > "${test_lock_dir}/ts"
    acquire_keychain_lock "$test_lock_dir"
    release_keychain_lock "$test_lock_dir"
    if [ -d "$test_lock_dir" ]; then
      echo "FAIL: Expected lock directory to be removed after release." >&2
      exit 1
    fi

    # 5. EXIT trap guarantees lock cleanup even when a subshell aborts under `set -e`.
    if (
      trap 'release_keychain_lock "$test_lock_dir"' EXIT
      acquire_keychain_lock "$test_lock_dir"
      false
    ); then
      echo "FAIL: Expected failing subshell to exit non-zero." >&2
      exit 1
    fi
    if [ -d "$test_lock_dir" ]; then
      echo "FAIL: Expected EXIT trap to release lock after errexit abort." >&2
      exit 1
    fi

    # 6. Real throwaway self-signed PKCS#12 round-trip into an isolated macOS keychain + surgical cleanup.
    local pass="hc-selftest-pass-$(openssl rand -hex 8)"
    openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "${tmp_dir}/key.pem" \
      -out "${tmp_dir}/cert.pem" \
      -days 1 \
      -subj "/CN=HappyClaw SelfTest Dev Cert" >/dev/null 2>&1

    if ! printf '%s\n' "$pass" | openssl pkcs12 -export -legacy \
      -inkey "${tmp_dir}/key.pem" \
      -in "${tmp_dir}/cert.pem" \
      -out "${tmp_dir}/cert.p12" \
      -passout stdin >/dev/null 2>&1; then
      printf '%s\n' "$pass" | openssl pkcs12 -export \
        -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
        -inkey "${tmp_dir}/key.pem" \
        -in "${tmp_dir}/cert.pem" \
        -out "${tmp_dir}/cert.p12" \
        -passout stdin >/dev/null 2>&1
    fi

    local before_other
    before_other="$(list_user_keychains | grep -Fv "$(basename "$test_kc")" || true)"

    local b64
    b64="$(base64 < "${tmp_dir}/cert.p12" | tr -d '\n')"
    : > "$test_env"
    GITHUB_ENV="$test_env" \
    HAPPYCLAW_SIGNING_KEYCHAIN="$test_kc" \
    APPLE_DEV_CERT_P12_BASE64="$b64" \
    APPLE_DEV_CERT_PASSWORD="$pass" \
      import_cert

    grep -qx "USING_FIXED_DEV_CERT=true" "$test_env"
    grep -qx "HAPPYCLAW_SIGNING_KEYCHAIN=${test_kc}" "$test_env"
    grep -q "^PRESERVE_DEV_CERT_SERIAL=" "$test_env"
    test -f "$test_kc"
    if ! search_list_contains "$(basename "$test_kc")"; then
      echo "FAIL: Imported temporary keychain missing from user search list." >&2
      exit 1
    fi

    # Cleanup removes ONLY the temporary keychain from disk and search list, preserving other keychains.
    cleanup_keychain "$test_kc"
    if [ -f "$test_kc" ]; then
      echo "FAIL: Temporary keychain still exists after cleanup." >&2
      exit 1
    fi
    if search_list_contains "$(basename "$test_kc")"; then
      echo "FAIL: Temporary keychain still present in user search list after cleanup." >&2
      exit 1
    fi
    local after_other
    after_other="$(list_user_keychains | grep -Fv "$(basename "$test_kc")" || true)"
    if [ "$before_other" != "$after_other" ]; then
      echo "FAIL: Existing user keychains were unexpectedly altered during surgical cleanup." >&2
      exit 1
    fi

    echo "ci/import_signing_cert.sh self-test passed."
  )
}

case "${1:-}" in
  --cleanup)
    cleanup_keychain "${2:-}"
    ;;
  --self-test)
    run_self_test
    ;;
  "")
    import_cert
    ;;
  *)
    echo "Usage: $0 [--cleanup | --self-test]" >&2
    exit 2
    ;;
esac
