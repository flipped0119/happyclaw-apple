#!/usr/bin/env bash
set -euo pipefail

# Imports a reusable Apple Development PKCS#12 certificate into an isolated temporary
# macOS keychain so `xcodebuild archive -allowProvisioningUpdates` reuses a fixed
# certificate instead of minting & revoking a new ephemeral "Created via API" cert
# on every TestFlight run (which triggers Apple "Certificate Revoked" emails).
#
# Usage:
#   bash ci/import_signing_cert.sh              # Import from APPLE_DEV_CERT_P12_BASE64 + APPLE_DEV_CERT_PASSWORD
#   bash ci/import_signing_cert.sh --cleanup    # Remove the temporary signing keychain & restore search list
#   bash ci/import_signing_cert.sh --self-test  # End-to-end self-test using a throwaway self-signed .p12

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

restore_user_keychains() {
  local saved_list_file="$1"
  if [ -n "$saved_list_file" ] && [ -f "$saved_list_file" ]; then
    local restored=()
    while IFS= read -r kc_entry; do
      if [ -n "$kc_entry" ] && [ -f "$kc_entry" ]; then
        restored+=("$kc_entry")
      fi
    done < "$saved_list_file"
    if [ "${#restored[@]}" -gt 0 ]; then
      security list-keychains -d user -s "${restored[@]}" >/dev/null 2>&1 || true
    fi
    rm -f "$saved_list_file"
  fi
}

cleanup_keychain() {
  local kc="${1:-${HAPPYCLAW_SIGNING_KEYCHAIN:-}}"
  local saved_list_file="${2:-${HAPPYCLAW_PREV_KEYCHAINS_FILE:-}}"
  restore_user_keychains "$saved_list_file"
  if [ -n "$kc" ] && [ -f "$kc" ]; then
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
  local p12_b64="${APPLE_DEV_CERT_P12_BASE64:-}"
  local p12_pass="${APPLE_DEV_CERT_PASSWORD:-}"

  if [ -z "$p12_b64" ]; then
    echo "APPLE_DEV_CERT_P12_BASE64 is not configured; falling back to ASC API automatic development signing."
    write_env "USING_FIXED_DEV_CERT=false"
    return 0
  fi

  # Mark fixed-cert mode immediately so even if a subsequent step fails, downstream
  # `if: always()` ephemeral-cert cleanup never revokes the fixed reusable certificate.
  write_env "USING_FIXED_DEV_CERT=true"

  if [ -z "$p12_pass" ]; then
    echo "ERROR: APPLE_DEV_CERT_P12_BASE64 is set but APPLE_DEV_CERT_PASSWORD is empty." >&2
    return 1
  fi

  local tmp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
  local work_dir
  work_dir="$(mktemp -d "${tmp_root%/}/happyclaw-cert.XXXXXX")"
  chmod 700 "$work_dir"

  local p12_file="${work_dir}/dev-cert.p12"
  local keychain_path="${HAPPYCLAW_SIGNING_KEYCHAIN:-${tmp_root%/}/happyclaw-signing-$$.keychain-db}"
  local prev_list_file="${HAPPYCLAW_PREV_KEYCHAINS_FILE:-${tmp_root%/}/happyclaw-prev-keychains-$$.txt}"
  local keychain_pass
  keychain_pass="$(openssl rand -hex 24)"

  if ! printf '%s' "$p12_b64" | tr -d '[:space:]' | base64 --decode > "$p12_file"; then
    rm -rf "$work_dir"
    echo "ERROR: Failed to base64-decode APPLE_DEV_CERT_P12_BASE64." >&2
    return 1
  fi
  chmod 600 "$p12_file"

  if [ ! -s "$p12_file" ]; then
    rm -rf "$work_dir"
    echo "ERROR: Decoded PKCS#12 file is empty." >&2
    return 1
  fi

  # Save current user keychain search list before mutating it so cleanup/failures can restore cleanly.
  list_user_keychains > "$prev_list_file"
  chmod 600 "$prev_list_file"

  # Remove any stale keychain at the same path before creating fresh.
  if [ -f "$keychain_path" ]; then
    security delete-keychain "$keychain_path" >/dev/null 2>&1 || rm -f "$keychain_path"
  fi

  security create-keychain -p "$keychain_pass" "$keychain_path"
  security set-keychain-settings -lut 21600 "$keychain_path"
  security unlock-keychain -p "$keychain_pass" "$keychain_path"

  local existing_keychains=()
  while IFS= read -r cleaned; do
    if [ -n "$cleaned" ] && [ "$cleaned" != "$keychain_path" ]; then
      existing_keychains+=("$cleaned")
    fi
  done < "$prev_list_file"

  if [ "${#existing_keychains[@]}" -gt 0 ]; then
    security list-keychains -d user -s "$keychain_path" "${existing_keychains[@]}"
  else
    security list-keychains -d user -s "$keychain_path"
  fi

  # Note: macOS security(1) import only accepts the PKCS#12 passphrase via `-P`;
  # OpenSSL serial extraction below uses `-passin stdin`. Restrict ACL to Apple signing tools (no `-A`).
  if ! security import "$p12_file" \
    -k "$keychain_path" \
    -P "$p12_pass" \
    -T /usr/bin/codesign \
    -T /usr/bin/security \
    -T /usr/bin/productbuild >/dev/null; then
    rm -rf "$work_dir"
    cleanup_keychain "$keychain_path" "$prev_list_file"
    return 1
  fi

  if ! security set-key-partition-list \
    -S apple-tool:,apple:,codesign: \
    -s -k "$keychain_pass" \
    "$keychain_path" >/dev/null; then
    rm -rf "$work_dir"
    cleanup_keychain "$keychain_path" "$prev_list_file"
    return 1
  fi

  local imported_count
  imported_count="$(security find-certificate -a "$keychain_path" | grep -c '^keychain:' || true)"
  if [ "${imported_count:-0}" -lt 1 ]; then
    rm -rf "$work_dir"
    echo "ERROR: No certificate found in temporary keychain after import." >&2
    cleanup_keychain "$keychain_path" "$prev_list_file"
    return 1
  fi

  local cert_serial
  cert_serial="$(extract_cert_serial "$p12_file" "$p12_pass")"
  rm -rf "$work_dir"

  write_env "HAPPYCLAW_SIGNING_KEYCHAIN=${keychain_path}"
  write_env "HAPPYCLAW_PREV_KEYCHAINS_FILE=${prev_list_file}"
  if [ -n "$cert_serial" ]; then
    write_env "PRESERVE_DEV_CERT_SERIAL=${cert_serial}"
  fi

  echo "Imported reusable signing certificate into temporary keychain (${imported_count} certificate(s) loaded)."
}

run_self_test() {
  echo "Running ci/import_signing_cert.sh self-test..."
  # Serialize keychain search-list mutations across concurrent jobs on shared self-hosted runners.
  local lock_dir="${TMPDIR:-/tmp}/hc-keychain-selftest.lock"
  local lock_acquired=false
  local waited=0
  while ! mkdir "$lock_dir" 2>/dev/null; do
    waited=$((waited + 1))
    if [ "$waited" -ge 120 ]; then
      echo "ERROR: Timed out waiting for keychain self-test lock at ${lock_dir}" >&2
      return 1
    fi
    sleep 0.5
  done
  lock_acquired=true

  local tmp_dir
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/hc-cert-selftest.XXXXXX")"
  chmod 700 "$tmp_dir"
  local test_env="${tmp_dir}/github.env"
  local test_kc="${tmp_dir}/selftest.keychain-db"
  local test_prev_kc="${tmp_dir}/prev-keychains.txt"
  local snapshot_before="${tmp_dir}/before-keychains.txt"
  list_user_keychains > "$snapshot_before"

  cleanup_selftest() {
    cleanup_keychain "$test_kc" "$test_prev_kc" >/dev/null 2>&1 || true
    restore_user_keychains "$snapshot_before"
    rm -rf "$tmp_dir"
    if [ "$lock_acquired" = "true" ]; then
      rmdir "$lock_dir" 2>/dev/null || true
    fi
  }
  trap cleanup_selftest RETURN

  # 1. Empty secret falls back gracefully without error.
  : > "$test_env"
  GITHUB_ENV="$test_env" APPLE_DEV_CERT_P12_BASE64="" APPLE_DEV_CERT_PASSWORD="" import_cert
  grep -qx "USING_FIXED_DEV_CERT=false" "$test_env"

  # 2. Missing password with non-empty base64 fails cleanly AND still emits USING_FIXED_DEV_CERT=true
  #    so downstream always() cleanup can never revoke the fixed certificate.
  : > "$test_env"
  if GITHUB_ENV="$test_env" APPLE_DEV_CERT_P12_BASE64="dGVzdA==" APPLE_DEV_CERT_PASSWORD="" import_cert 2>/dev/null; then
    echo "FAIL: Expected missing password to fail." >&2
    return 1
  fi
  grep -qx "USING_FIXED_DEV_CERT=true" "$test_env"

  # 2b. Wrong password / invalid PKCS#12 payload fails cleanly, leaves no stray temp keychain,
  #     restores keychain list, AND still emits USING_FIXED_DEV_CERT=true.
  : > "$test_env"
  if GITHUB_ENV="$test_env" HAPPYCLAW_SIGNING_KEYCHAIN="$test_kc" HAPPYCLAW_PREV_KEYCHAINS_FILE="$test_prev_kc" \
    APPLE_DEV_CERT_P12_BASE64="dGVzdA==" APPLE_DEV_CERT_PASSWORD="wrong-password" import_cert 2>/dev/null; then
    echo "FAIL: Expected corrupt PKCS#12 payload to fail." >&2
    return 1
  fi
  grep -qx "USING_FIXED_DEV_CERT=true" "$test_env"
  if [ -f "$test_kc" ]; then
    echo "FAIL: Temporary keychain should be deleted on import failure." >&2
    return 1
  fi

  # 3. Real throwaway self-signed PKCS#12 round-trip into an isolated macOS keychain + cleanup.
  local pass="hc-selftest-pass-$(openssl rand -hex 8)"
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "${tmp_dir}/key.pem" \
    -out "${tmp_dir}/cert.pem" \
    -days 1 \
    -subj "/CN=HappyClaw SelfTest Dev Cert" >/dev/null 2>&1

  # Prefer OpenSSL 3/4 -legacy so macOS security(1) accepts the PKCS#12 cipher; fall back to LibreSSL PBE flags.
  # Pass password over stdin so it is never exposed in process arguments.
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

  local b64
  b64="$(base64 < "${tmp_dir}/cert.p12" | tr -d '\n')"
  : > "$test_env"
  GITHUB_ENV="$test_env" \
  HAPPYCLAW_SIGNING_KEYCHAIN="$test_kc" \
  HAPPYCLAW_PREV_KEYCHAINS_FILE="$test_prev_kc" \
  APPLE_DEV_CERT_P12_BASE64="$b64" \
  APPLE_DEV_CERT_PASSWORD="$pass" \
    import_cert

  grep -qx "USING_FIXED_DEV_CERT=true" "$test_env"
  grep -qx "HAPPYCLAW_SIGNING_KEYCHAIN=${test_kc}" "$test_env"
  grep -q "^PRESERVE_DEV_CERT_SERIAL=" "$test_env"
  test -f "$test_kc"

  # 4. Cleanup deletes the temporary keychain and restores the user's original keychain search list.
  cleanup_keychain "$test_kc" "$test_prev_kc"
  if [ -f "$test_kc" ]; then
    echo "FAIL: Temporary keychain still exists after cleanup." >&2
    return 1
  fi
  local snapshot_after="${tmp_dir}/after-keychains.txt"
  list_user_keychains > "$snapshot_after"
  if ! diff -u "$snapshot_before" "$snapshot_after" >/dev/null 2>&1; then
    echo "FAIL: User keychain search list was not restored cleanly after cleanup." >&2
    return 1
  fi

  echo "ci/import_signing_cert.sh self-test passed."
}

case "${1:-}" in
  --cleanup)
    cleanup_keychain "${2:-}" "${3:-}"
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
