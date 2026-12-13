#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

INCLUDE_KEYCHAIN_SELFTEST=false
if [ "${CI:-false}" = "true" ] || [ "${1:-}" = "--include-keychain-selftest" ]; then
  INCLUDE_KEYCHAIN_SELFTEST=true
fi

echo "=== 1. Engineering & crash-safety guards ==="
bash ci/check_engineering_guards.sh

echo ""
echo "=== 2. CI script syntax, YAML, and self-tests ==="
bash -n ci/check_engineering_guards.sh
bash -n ci/check_architecture_guards.sh
bash ci/check_architecture_guards.sh --self-test
bash ci/check_architecture_guards.sh
bash -n ci/run_all_tests.sh
bash -n ci/import_signing_cert.sh
ruby -c ci/asc_jwt.rb
ruby -c ci/select_testflight_build_number.rb
ruby -c ci/attach_testflight_groups.rb
ruby -c ci/cleanup_ephemeral_dev_certs.rb
ruby -c ci/provision_reusable_dev_cert.rb
ruby -c ci/ensure_apple_capabilities.rb
ruby -c ci/generate_project.rb
ruby -c ci/test_project_capabilities.rb
ruby -c ci/audit_regression_test.rb
ruby -c ci/generate_release_notes.rb
ruby -c ci/sync_testflight_localizations.rb
ruby ci/asc_jwt.rb --self-test
ruby ci/generate_release_notes.rb --self-test
ruby ci/cleanup_ephemeral_dev_certs.rb --self-test
ruby ci/provision_reusable_dev_cert.rb --self-test
ruby ci/ensure_apple_capabilities.rb --self-test
ruby ci/audit_regression_test.rb
if [ "$INCLUDE_KEYCHAIN_SELFTEST" = "true" ]; then
  bash ci/import_signing_cert.sh --self-test
else
  echo "Skipping ci/import_signing_cert.sh --self-test on local dev machine (pass --include-keychain-selftest or set CI=true to run keychain round-trip)."
fi
python3 -I ci/opus_review_gate.py --self-test
python3 -I ci/local_ci_gate.py --self-test
ruby -ryaml -e 'Dir[".github/workflows/*.yml"].each { |f| YAML.load_file(f) }'
echo "All CI scripts & workflow YAML checks passed."

for pkg in \
  Packages/HappyClawKit \
  Packages/HappyClawDiagnostics \
  Packages/HappyClawCore \
  Packages/HappyClawDemo \
  Packages/HappyClawSession \
  Packages/HappyClawVoice \
  Packages/HappyClawDesignSystem \
  Packages/HappyClawFeatures
do
  echo ""
  echo "=== Running swift test in ${pkg} ==="
  swift test --package-path "$pkg"
done

echo ""
echo "All guards, CI self-tests, and SwiftPM test suites passed."

# Evidence for the PR (CONTRIBUTING.md): paste this into the PR description and the remote
# "SwiftPM Unit Tests" job is skipped for this exact diff instead of running the same suites again.
if git rev-parse --verify -q origin/main >/dev/null 2>&1; then
  echo ""
  echo "Local CI record for the PR description:"
  python3 -I ci/local_ci_gate.py stamp || echo "(no record: see the message above)"
fi
