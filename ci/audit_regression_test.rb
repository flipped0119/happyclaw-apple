# frozen_string_literal: true
Encoding.default_external = Encoding::UTF_8
require 'json'
require 'rexml/document'
require 'yaml'
require_relative 'select_testflight_build_number'

# Standalone assertions keep CI independent of gems such as minitest.
class AuditRegressionTest
  attr_reader :assertions

  def initialize
    @assertions = 0
  end

  def assert(condition, message)
    @assertions += 1
    raise message unless condition
  end

  def assert_equal(expected, actual)
    assert(expected == actual, "Expected #{expected.inspect}, got #{actual.inspect}")
  end

  def assert_includes(value, expected)
    assert(value.include?(expected), "Missing #{expected.inspect}")
  end

  def refute(condition, message = 'Expected false')
    assert(!condition, message)
  end

  def refute_empty(value)
    assert(value && !value.empty?, 'Expected non-empty value')
  end
  def test_build_maximum_follows_all_pages_including_absolute_links
    seen = []
    pages = {
      '/builds' => { 'data' => [{ 'attributes' => { 'version' => '20' } }], 'links' => { 'next' => 'https://api.appstoreconnect.apple.com/page2' } },
      'https://api.appstoreconnect.apple.com/page2' => { 'data' => [{ 'attributes' => { 'version' => '300' } }], 'links' => { 'next' => '/page3' } },
      '/page3' => { 'data' => [{ 'attributes' => { 'version' => 'invalid' } }, { 'attributes' => { 'version' => '99' } }] }
    }
    maximum = maximum_build_number('/builds', fetch: ->(url) { seen << url; pages.fetch(url) })
    assert_equal 300, maximum
    assert_equal 3, seen.length
  end
  def test_local_config_and_face_id_permission_are_wired
    root = File.expand_path('..', __dir__)
    project = YAML.load_file(File.join(root, 'project.yml'))
    assert_equal 'Config.defaults.xcconfig', project.fetch('configFiles').fetch('Debug')
    assert_equal 'Config.defaults.xcconfig', project.fetch('configFiles').fetch('Release')
    assert_includes File.read(File.join(root, 'Config.defaults.xcconfig')), '#include? "Config.xcconfig"'
    plist = File.read(File.join(root, 'Apps/iOS/Info.plist'))
    description = plist[/<key>NSFaceIDUsageDescription<\/key>\s*<string>([^<]+)<\/string>/, 1]
    refute_empty description
    refute File.exist?(File.join(root, '.github/workflows/macos-release.yml'))
    refute File.exist?(File.join(root, '.github/workflows/ios-testflight.yml'))
  end

  def test_testflight_trigger_and_capability_plist_wiring
    root = File.expand_path('..', __dir__)
    tf_workflow = YAML.load_file(File.join(root, '.github/workflows/release.yml'))
    on_block = tf_workflow[true] || tf_workflow['on']
    push_block = on_block.fetch('push')
    # Releases are on demand: a tag or workflow_dispatch, never a push to main or another workflow.
    refute push_block.key?('branches')
    refute on_block.key?('workflow_run')
    assert on_block.key?('workflow_dispatch'), 'Expected workflow_dispatch'
    assert_equal 'release', tf_workflow.dig('concurrency', 'group')
    assert_equal false, tf_workflow.dig('concurrency', 'cancel-in-progress')
    jobs = tf_workflow.fetch('jobs')
    # The release tests run once per commit through iOS CI and are reused through a commit status.
    assert_equal './.github/workflows/ios-ci.yml', jobs.dig('tests', 'uses')
    assert_equal true, jobs.dig('tests', 'with', 'full')
    assert_includes jobs.dig('tests', 'if'), "needs.resolve.outputs.tested != 'true'"
    %w[targets system_extensions apns icloud_kvs time_sensitive mac_apns].each do |cap_input|
      assert(jobs.dig('tests', 'with').key?(cap_input), "release.yml tests job must propagate #{cap_input}")
    end
    assert_equal %w[auto on off], on_block.dig('workflow_dispatch', 'inputs', 'system_extensions', 'options')

    mark_tested_if = jobs.dig('mark-tested', 'if').to_s
    assert_includes mark_tested_if, '!inputs.skip_tests'
    assert_includes mark_tested_if, 'needs.tests.outputs.verified_targets'
    assert_includes mark_tested_if, 'needs.tests.outputs.executed_fingerprint'
    mark_tested_run = jobs.dig('mark-tested', 'steps', 0, 'run').to_s
    assert_includes mark_tested_run, 'targets=(ios|macos|both),ext=[YN],apns=[YN],icloud=[YN],ts=[YN],mac_apns=[YN]'
    assert_includes mark_tested_run, 'context="$CONTEXT"'

    # TestFlight must not run ci/generate_project.rb twice back-to-back, and must run post-export bidirectional audits.
    tf_steps = jobs.dig('testflight', 'steps') || []
    tf_gen_steps = tf_steps.select { |st| st['name'].to_s.include?('Generate Xcode project') || st['name'].to_s.include?('Regenerate Xcode project') }
    assert_equal 1, tf_gen_steps.length
    tf_audit = tf_steps.find { |st| st['name'].to_s.include?('Post-export bidirectional iOS IPA') }
    assert(!tf_audit.nil?, 'testflight job must run post-export bidirectional iOS IPA audit')
    assert_includes tf_audit['run'].to_s, 'NSSupportsLiveActivities'
    assert_includes tf_audit['run'].to_s, 'HappyClawWidgets.appex'
    assert_includes tf_audit['run'].to_s, 'HappyClawShare.appex'
    assert_includes tf_audit['run'].to_s, 'com.apple.developer.usernotifications.time-sensitive'

    mac_tf_steps = jobs.dig('mac-testflight', 'steps') || []
    mac_cap_step = mac_tf_steps.find { |st| st['run'].to_s.include?('ensure_apple_capabilities.rb --platform macos') }
    assert(!mac_cap_step.nil?, 'mac-testflight job must provision macOS capabilities via --platform macos')
    mac_pkg_audit = mac_tf_steps.find { |st| st['name'].to_s.include?('Post-export bidirectional macOS PKG') }
    assert(!mac_pkg_audit.nil?, 'mac-testflight job must run post-export bidirectional macOS PKG audit')
    assert_includes mac_pkg_audit['run'].to_s, 'pkgutil --expand-full'
    assert_includes mac_pkg_audit['run'].to_s, 'com.apple.developer.aps-environment'
    %w[testflight macos].each do |job|
      assert_includes jobs.dig(job, 'if'), "needs.tests.result == 'success' || needs.tests.result == 'skipped'"
      checkout = jobs.dig(job, 'steps').find { |st| st['name'] == 'Checkout' }
      assert_equal '${{ needs.resolve.outputs.sha }}', checkout.dig('with', 'ref')
      cleanup = jobs.dig(job, 'steps').last
      assert_includes cleanup['if'], 'always()'
    end
    # TestFlight and the macOS package run in parallel across the two self-hosted runner instances.
    refute jobs.dig('macos', 'needs').include?('testflight')
    assert_includes jobs.dig('macos', 'needs'), 'tests'
    ci_workflow = YAML.load_file(File.join(root, '.github/workflows/ios-ci.yml'))
    ci_on = ci_workflow[true] || ci_workflow['on']
    assert_equal ['main'], ci_on.dig('push', 'branches')
    assert ci_on.key?('workflow_call'), 'Expected iOS CI to be reusable'
    # UI tests run on releases (inputs.full), on-demand workflow_dispatch, or PRs labeled `run-ui-tests`.
    assert ci_on.key?('workflow_dispatch'), 'Expected iOS CI to support on-demand workflow_dispatch'
    assert_equal true, ci_on.dig('workflow_dispatch', 'inputs', 'ui_tests', 'default')
    ui_if = ci_workflow.dig('jobs', 'ui-tests', 'if')
    assert_includes ui_if, 'inputs.full'
    assert_includes ui_if, 'inputs.ui_tests'
    assert_includes ui_if, 'run-ui-tests'
    ui_steps = ci_workflow.dig('jobs', 'ui-tests', 'steps')
    upload_step = ui_steps.find { |st| st['uses'].to_s.start_with?('actions/upload-artifact@') }
    assert(!upload_step.nil?, 'Expected ui-tests job to upload screenshot and xcresult artifacts')
    assert upload_step['uses'].match?(/@[0-9a-f]{40}\z/), "Unpinned upload-artifact action: #{upload_step['uses']}"
    assert_includes upload_step['if'].to_s, 'always()'
    assert File.exist?(File.join(root, 'Apps/iOS/UITests/HappyClawLoopbackE2EUITests.swift')),
           'Expected real-network loopback UI E2E test suite'
    assert File.exist?(File.join(root, 'Apps/iOS/UITests/LoopbackHappyClawUITestServer.swift')),
           'Expected loopback UI test server'
    assert File.exist?(File.join(root, 'Apps/iOS/UITests/LoopbackHappyClawUITestRoutes.swift')),
           'Expected loopback UI test route table'
    # Default GITHUB_* and RUNNER_* variables cannot be overridden; GitHub silently ignores such env keys.
    Dir[File.join(root, '.github/workflows/*.yml')].each do |file|
      wf = YAML.load_file(file)
      envs = [wf['env']]
      (wf['jobs'] || {}).each_value do |job|
        envs << job['env']
        (job['steps'] || []).each { |st| envs << st['env'] }
      end
      envs.compact.each do |env|
        env.each_key do |k|
          refute k.to_s.start_with?('GITHUB_')
          refute %w[RUNNER_NAME RUNNER_OS RUNNER_ARCH RUNNER_TEMP RUNNER_TOOL_CACHE RUNNER_DEBUG RUNNER_ENVIRONMENT].include?(k.to_s)
        end
      end
    end
    assert_includes push_block.fetch('tags'), 'v*'
    assert_includes push_block.fetch('tags'), 'ios-v*'
    assert File.exist?(File.join(root, '.github/workflows/provision-dev-cert.yml')),
           'Expected provision-dev-cert.yml workflow'
    prov_workflow = YAML.load_file(File.join(root, '.github/workflows/provision-dev-cert.yml'))
    prov_job = prov_workflow.dig('jobs', 'provision')
    refute prov_job.key?('env')
    assert_equal "github.ref == 'refs/heads/main'", prov_job['if']
    prov_steps = prov_job.fetch('steps')
    prov_steps.select { |s| s.key?('uses') }.each do |step|
      assert step.fetch('uses').match?(/@[0-9a-f]{40}\z/), "Unpinned action in provision-dev-cert.yml: #{step['uses']}"
    end
    mint_steps = prov_steps.select { |s| (s['env'] || {}).key?('APP_STORE_CONNECT_PRIVATE_KEY') }
    assert_equal 1, mint_steps.length
    assert_equal 'Mint the certificate', mint_steps.first['name']

    guidelines = File.read(File.join(root, 'docs/DEVELOPMENT_GUIDELINES.md'))
    assert_includes guidelines, 'provision-dev-cert.yml'
    refute guidelines.include?('普通 PR 合入 `main` 不自动发版')

    ios_plist = File.read(File.join(root, 'Apps/iOS/Info.plist'))
    assert_includes ios_plist, '<key>HappyClawICloudKVSEnabled</key>'
    assert_includes ios_plist, '<string>$(DEVELOPMENT_TEAM).$(HAPPYCLAW_BUNDLE_ID)</string>'
    assert_includes ios_plist, '<key>HappyClawLiveActivitiesEnabled</key>'
    assert_includes ios_plist, '<string>$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)</string>'
    assert_includes ios_plist, '<key>HappyClawTimeSensitiveEnabled</key>'
    assert_includes ios_plist, '<string>$(HAPPYCLAW_TIME_SENSITIVE_ENABLED)</string>'
    refute ios_plist.include?('<key>NSSupportsLiveActivities</key>'),
           'NSSupportsLiveActivities must be synthesized as native Boolean via INFOPLIST_KEY_NSSupportsLiveActivities, not <string> in Info.plist'
    refute ios_plist.include?('<key>NSSupportsLiveActivitiesFrequentUpdates</key>'),
           'NSSupportsLiveActivitiesFrequentUpdates must be synthesized as native Boolean via INFOPLIST_KEY_NSSupportsLiveActivitiesFrequentUpdates, not <string> in Info.plist'
    gen_script = File.read(File.join(root, 'ci/generate_project.rb'))
    assert_includes gen_script, "INFOPLIST_KEY_NSSupportsLiveActivities"
    assert_includes gen_script, "INFOPLIST_KEY_NSSupportsLiveActivitiesFrequentUpdates"
    assert_includes ios_plist, '<key>UIBackgroundModes</key>'
    assert_includes ios_plist, '<string>remote-notification</string>'
    refute ios_plist.include?('HappyClawWatchEnabled')

    widget_plist = File.read(File.join(root, 'Apps/Widgets/Info.plist'))
    assert_includes widget_plist, '<string>$(HAPPYCLAW_SHARED_APP_GROUP)</string>'

    sys_ext = YAML.load_file(File.join(root, 'Apps/iOS/system-extensions.yml'))
    assert([true, 'YES'].include?(sys_ext.dig('targets', 'HappyClaw', 'settings', 'base', 'HAPPYCLAW_LIVE_ACTIVITIES_ENABLED')),
           'system-extensions.yml must enable HAPPYCLAW_LIVE_ACTIVITIES_ENABLED')
    assert_equal '$(HAPPYCLAW_APP_GROUP)', sys_ext.dig('targets', 'HappyClawWidgets', 'settings', 'base', 'HAPPYCLAW_SHARED_APP_GROUP')
    widget_src_paths = (sys_ext.dig('targets', 'HappyClawWidgets', 'sources') || []).map { |s| s['path'] }
    assert_includes widget_src_paths, '../Widgets/Sources'
    assert_includes widget_src_paths, '../iOS/Shared'
    refute (sys_ext.dig('targets', 'HappyClawWidgets', 'entitlements', 'properties') || {}).key?('keychain-access-groups')

    refute File.exist?(File.join(root, 'Apps/iOS/live-activities.yml'))

    macos_plist = File.read(File.join(root, 'Apps/macOS/Info.plist'))
    refute macos_plist.include?('HappyClawICloudKVSEnabled')
    assert_includes macos_plist, '<key>HappyClawAPNsEnabled</key>'
    assert_includes macos_plist, '<string>$(HAPPYCLAW_MAC_APNS_ENABLED)</string>'
    refute File.exist?(File.join(root, 'Apps/Widgets/HappyClawWidgets.entitlements'))

    # ios-ci.yml must propagate all 5 capabilities without hardcoded blanking and use explicit YES extension check.
    ui_env = ci_workflow.dig('jobs', 'ui-tests', 'env') || {}
    refute ui_env['HAPPYCLAW_APNS'].to_s.empty?
    refute ui_env['HAPPYCLAW_ICLOUD_KVS'].to_s.empty?
    assert_includes ui_env['HAPPYCLAW_SYSTEM_EXTENSIONS'].to_s, "'NO'"
    ui_run = (ui_steps.find { |st| st['run'].to_s.include?('ci/run_ios_smoke_and_audit.sh') } || {})['run'].to_s
    assert_includes ui_run, '[[ "${HAPPYCLAW_SYSTEM_EXTENSIONS:-NO}" != "YES" ]]'
    assert_includes ci_workflow.dig('jobs', 'build', 'if').to_s, "inputs.mac_apns == 'YES'"
  end

  # QA 2026-12-07：界面文案、无障碍与布局类问题，逻辑部分见 QA20261207Tests.swift。
  def test_qa_20261207_copy_accessibility_and_layout
    root = File.expand_path('..', __dir__)
    src = ->(rel) { File.read(File.join(root, 'Packages/HappyClawFeatures/Sources/HappyClawFeatures', rel)) }
    appearance = src.call('Features/Platform/AppearanceAndSettingsViews.swift')
    assert_includes appearance, '字体与全局字号'
    refute appearance.include?('全球字号')
    ['Features/Platform/PlatformHubView.swift', 'Shell/MacSettingsSidebarView.swift'].each do |rel|
      assert_includes src.call(rel), '.accessibilityLabel("待处理收件箱，\\(store.pendingInboxBadgeCount) 项")'
    end
    chat = src.call('Features/Chat/ChatFeatureView.swift')
    assert_includes chat, 'openInspectorFromMenu()'
    switcher = src.call('Features/Chat/QuickWorkspaceSwitcherSheet.swift')
    assert_includes switcher, "placement: .navigationBarDrawer(displayMode: .always), prompt: \"搜索工作区或会话\""
    assert_includes switcher, '」的工作区或会话'
    automations = src.call('Features/Automations/AutomationsFeatureView.swift')
    assert_includes automations, 'MarkdownProseText(content: text)'
  end

  def parse_plist_value(node)
    case node.name
    when 'dict'
      result = {}
      children = node.elements.to_a
      children.each_slice(2) do |key_node, val_node|
        raise "Malformed plist <dict>: expected <key>, got <#{key_node&.name}>" unless key_node&.name == 'key' && val_node
        result[key_node.text.to_s] = parse_plist_value(val_node)
      end
      result
    when 'array'
      node.elements.map { |child| parse_plist_value(child) }
    when 'true' then true
    when 'false' then false
    when 'integer' then node.text.to_i
    else node.text.to_s
    end
  end

  # RFC-0001 #115 / R0-5.6: drop NSAllowsArbitraryLoads across iOS, macOS, and Share Extension
  # while retaining NSAllowsLocalNetworking and the scoped Tailscale MagicDNS (ts.net) exception,
  # and keeping plist NSExceptionDomains strictly in sync with ServerURLPolicy.atsExceptionDomains.
  def test_ats_hardening_across_app_and_extension_plists
    root = File.expand_path('..', __dir__)
    policy_src = File.read(File.join(root, 'Packages/HappyClawCore/Sources/HappyClawCore/ServerURLPolicy.swift'))
    policy_match = policy_src.match(/public static let atsExceptionDomains:\s*Set<String>\s*=\s*\[([^\]]+)\]/)
    assert(!policy_match.nil?, 'ServerURLPolicy.swift must declare atsExceptionDomains')
    policy_domains = policy_match[1].scan(/"([^"]+)"/).flatten.sort
    assert_equal(['ts.net'], policy_domains)

    %w[Apps/iOS/Info.plist Apps/macOS/Info.plist Apps/ShareExtension/Info.plist].each do |rel|
      raw = File.read(File.join(root, rel))
      refute raw.include?('NSAllowsArbitraryLoads')

      doc = REXML::Document.new(raw)
      root_dict = doc.root&.elements&.first
      assert(root_dict && root_dict.name == 'dict', "#{rel} must contain a root <dict>")
      plist = parse_plist_value(root_dict)

      ats = plist['NSAppTransportSecurity']
      assert(ats.is_a?(Hash), "#{rel} must define NSAppTransportSecurity dictionary")
      refute ats.key?('NSAllowsArbitraryLoads')
      assert_equal(true, ats['NSAllowsLocalNetworking'])

      exceptions = ats['NSExceptionDomains']
      assert(exceptions.is_a?(Hash), "#{rel} must define NSExceptionDomains dictionary")
      assert_equal(policy_domains, exceptions.keys.sort)

      policy_domains.each do |domain|
        entry = exceptions[domain]
        assert(entry.is_a?(Hash), "#{rel} NSExceptionDomains[#{domain}] must be a dictionary")
        assert_equal(true, entry['NSExceptionAllowsInsecureHTTPLoads'])
        assert_equal(true, entry['NSIncludesSubdomains'])
      end
    end
  end

  # RFC-0001 #85 (W6, R0-7.7, R0-8.8): HappyClawDiagnostics split, HappyClawDesignTokens Core-free,
  # minimal extension dependencies, and UX guards moved out of ios-ci.yml into check_architecture_guards.sh.
  def test_package_boundaries_and_extension_linkage
    root = File.expand_path('..', __dir__)

    # 1. HappyClawDesignTokens target must not depend on HappyClawCore or import business packages / SwiftUI.
    ds_pkg = File.read(File.join(root, 'Packages/HappyClawDesignSystem/Package.swift'))
    tokens_target = ds_pkg[/\.target\(\s*name:\s*"HappyClawDesignTokens".*?\n\s*\)/m]
    assert(!tokens_target.nil?, 'HappyClawDesignTokens target definition missing')
    refute tokens_target.include?('HappyClawCore')
    Dir[File.join(root, 'Packages/HappyClawDesignSystem/Sources/HappyClawDesignTokens/**/*.swift')].each do |file|
      src = File.read(file)
      refute src.match?(/^\s*import\s+(HappyClawCore|HappyClawKit|HappyClawDiagnostics|HappyClawFeatures|SwiftUI)\b/)
    end

    # 2. HappyClawDiagnostics package exists, exports library, and stays free of SwiftUI.
    diag_pkg = File.read(File.join(root, 'Packages/HappyClawDiagnostics/Package.swift'))
    assert_includes diag_pkg, 'name: "HappyClawDiagnostics"'
    assert_includes diag_pkg, '.package(path: "../HappyClawKit")'
    diag_sources = Dir[File.join(root, 'Packages/HappyClawDiagnostics/Sources/HappyClawDiagnostics/**/*.swift')]
    refute_empty diag_sources
    diag_sources.each do |file|
      refute File.read(file).match?(/^\s*import\s+SwiftUI\b/)
    end

    # 3. HappyClawKit stays free of MetricKit, uncaught exception handlers, and sherpa-onnx.
    kit_pkg = File.read(File.join(root, 'Packages/HappyClawKit/Package.swift'))
    refute kit_pkg.downcase.include?('sherpa')
    Dir[File.join(root, 'Packages/HappyClawKit/Sources/**/*.swift')].each do |file|
      src = File.read(file)
      refute src.match?(/^\s*import\s+(MetricKit|HappyClawDiagnostics|SherpaOnnx)\b/)
      refute src.include?('NSSetUncaughtExceptionHandler')
    end

    # 4. Extensions link only HappyClawKit + HappyClawCore (never Diagnostics, Features, DesignSystem, or sherpa-onnx).
    sys_ext = YAML.load_file(File.join(root, 'Apps/iOS/system-extensions.yml'))
    %w[HappyClawWidgets HappyClawShare].each do |ext_name|
      deps = sys_ext.dig('targets', ext_name, 'dependencies').map { |d| d['package'] }.sort
      assert_equal(%w[HappyClawCore HappyClawKit], deps)
    end

    # 5. ios-ci.yml runs HappyClawDiagnostics tests and delegates UX guards to check_architecture_guards.sh.
    ci_raw = File.read(File.join(root, '.github/workflows/ios-ci.yml'))
    assert_includes ci_raw, 'Packages/HappyClawDiagnostics'
    refute ci_raw.include?('Native iOS UX & architecture baseline guard')
  end

  # RFC-0001 N2 (#110): HappyClawSession target + FeatureRouter, target import boundaries,
  # Features/State owner table, and per-directory #if os( baselines.
  def test_n2_session_module_boundaries_and_state_owners
    root = File.expand_path('..', __dir__)

    # 1. HappyClawSession package exists, depends only on Kit & Core, and exports FeatureRouter without UI or #if os(.
    session_pkg = File.read(File.join(root, 'Packages/HappyClawSession/Package.swift'))
    assert_includes session_pkg, 'name: "HappyClawSession"'
    assert_includes session_pkg, '.package(path: "../HappyClawKit")'
    assert_includes session_pkg, '.package(path: "../HappyClawCore")'
    refute session_pkg.include?('HappyClawDesignSystem')
    refute session_pkg.include?('HappyClawDemo')

    session_sources = Dir[File.join(root, 'Packages/HappyClawSession/Sources/HappyClawSession/**/*.swift')]
    refute_empty session_sources
    combined_session = session_sources.map { |f| File.read(f) }.join("\n")
    assert_includes combined_session, 'protocol FeatureRouter'
    assert_includes combined_session, 'func makeChat(sessionKey: String)'
    session_sources.each do |file|
      src = File.read(file)
      refute src.match?(/^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+(SwiftUI|UIKit|AppKit|HappyClawDesignSystem|HappyClawDesignTokens|WidgetKit|UserNotifications|HappyClawDemo)\b/)
      refute src.match?(/^\s*#(else)?if\s+.*\bos\(/)
    end

    # 2. Features/State owner table exists and covers every file and MARK in Features/State/.
    owners_path = File.join(root, 'ci/state-owners.txt')
    assert(File.exist?(owners_path), 'Missing ci/state-owners.txt')
    owner_lines = File.readlines(owners_path, chomp: true).reject { |l| l.strip.empty? || l.lstrip.start_with?('#') }
    owned_files = owner_lines.select { |l| l.start_with?("file\t") }.map { |l| l.split("\t")[1] }.sort
    state_dir = File.join(root, 'Packages/HappyClawFeatures/Sources/HappyClawFeatures/State')
    actual_files = Dir[File.join(state_dir, '**/*.swift')].map { |p| p.delete_prefix("#{state_dir}/") }.sort
    assert_equal(actual_files, owned_files)
    owned_marks = owner_lines.select { |l| l.start_with?("mark\t") }.map { |l| parts = l.split("\t"); [parts[1], parts[2]] }.sort
    actual_marks = actual_files.flat_map do |rel|
      File.readlines(File.join(state_dir, rel), chomp: true)
        .select { |line| line.match?(%r{^\s*//\s*MARK:}) }
        .map { |line| [rel, line.strip] }
    end.sort
    assert_equal(actual_marks, owned_marks)

    # 3. Baseline records per-directory #if os( counts and CI runs HappyClawSession tests + guard self-test.
    baseline = File.read(File.join(root, 'ci/architecture-baseline.txt'))
    assert(baseline.lines.any? { |l| l.start_with?('if_os ') }, 'ci/architecture-baseline.txt must record if_os directory baselines')
    ci_raw = File.read(File.join(root, '.github/workflows/ios-ci.yml'))
    assert_includes ci_raw, 'Packages/HappyClawSession'
    assert_includes ci_raw, 'bash ci/check_architecture_guards.sh --self-test'
  end

  # RFC-0001 N5 (#113 Train 4 infra): account-scoped SQLite LocalStore pins exact GRDB version,
  # stays out of App Group containers, and is never linked into Share Extension or Widgets.
  def test_n5_local_store_sqlite_infra
    root = File.expand_path('..', __dir__)

    session_pkg = File.read(File.join(root, 'Packages/HappyClawSession/Package.swift'))
    assert(
      session_pkg.match?(%r{\.package\(url:\s*"https://github\.com/groue/GRDB\.swift",\s*exact:\s*"\d+\.\d+\.\d+"\)}),
      'HappyClawSession must pin GRDB.swift to an exact semantic version (exact: "x.y.z")'
    )
    # Negative guard: a range/branch-based dependency must fail the exact-pin assertion above.
    range_manifest = '.package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0")'
    assert(
      !range_manifest.match?(%r{\.package\(url:\s*"https://github\.com/groue/GRDB\.swift",\s*exact:\s*"\d+\.\d+\.\d+"\)}),
      'Range-based GRDB dependency must not satisfy the exact-pin check'
    )

    session_sources = Dir[File.join(root, 'Packages/HappyClawSession/Sources/HappyClawSession/**/*.swift')]
    refute_empty session_sources
    combined = session_sources.map { |f| File.read(f) }.join("\n")
    assert_includes combined, 'class LocalStore'
    assert_includes combined, 'class LocalStoreReader'
    assert_includes combined, 'class LocalStoreWriter'
    assert_includes combined, 'completeUntilFirstUserAuthentication'
    refute combined.include?('containerURL(forSecurityApplicationGroupIdentifier:')

    sys_ext = File.read(File.join(root, 'Apps/iOS/system-extensions.yml'))
    refute sys_ext.include?('HappyClawSession')
    refute sys_ext.include?('GRDB')
  end

  # RFC-0001 W7 (#86 / R0-4.4, 4.8, 4.9, 4.10, 4.11, 7.1, 7.2):
  # Pinned server fixture manifest, zero withKnownIssue in ServerContractTests,
  # test_sleep_calls baseline metric, StreamSteps outcome/resultFacts, capabilities & error codes.
  def test_w7_contract_guards_and_stream_steps
    root = File.expand_path('..', __dir__)

    contract_test = File.read(File.join(root, 'Packages/HappyClawKit/Tests/HappyClawKitTests/ServerContractTests.swift'))
    non_comment_lines = contract_test.lines.map { |line| line.sub(%r{//.*$}, '') }.join
    refute non_comment_lines.match?(/\bwithKnownIssue\s*\(/)

    baseline = File.read(File.join(root, 'ci/architecture-baseline.txt'))
    assert(baseline.lines.any? { |l| l.start_with?('metric test_sleep_calls ') }, 'ci/architecture-baseline.txt must record metric test_sleep_calls')

    fixtures_dir = File.join(root, 'Packages/HappyClawKit/Tests/HappyClawKitTests/Fixtures/server')
    manifest_path = File.join(fixtures_dir, 'manifest.json')
    assert(File.exist?(manifest_path), 'Missing Fixtures/server/manifest.json')
    manifest = JSON.parse(File.read(manifest_path))
    assert(manifest['pinnedCommits'].is_a?(Hash) && !manifest['pinnedCommits'].empty?, 'manifest.json must declare pinnedCommits')
    assert(manifest['fixtures'].is_a?(Array) && !manifest['fixtures'].empty?, 'manifest.json must list fixtures')
    manifest['fixtures'].each do |entry|
      rel = entry.is_a?(Hash) ? entry.fetch('path') : entry
      tier = entry.is_a?(Hash) ? entry.fetch('tier') : 'main'
      assert(File.exist?(File.join(fixtures_dir, rel)), "Fixture listed in manifest.json is missing on disk: #{rel}")
      assert_equal(tier == 'proposed', rel.start_with?('proposed/'))
    end
    assert(File.exist?(File.join(root, 'ci/extract_stream_event_types.py')), 'Missing ci/extract_stream_event_types.py')

    kit_dir = File.join(root, 'Packages/HappyClawKit/Sources/HappyClawKit')
    stream_steps = File.read(File.join(kit_dir, 'StreamSteps.swift'))
    assert_includes stream_steps, 'enum StepOutcome'
    assert_includes stream_steps, 'struct StepResultFacts'

    reducer = File.read(File.join(kit_dir, 'StreamTurnReducer.swift'))
    assert_includes reducer, 'enum StreamEventClassification'

    capabilities = File.read(File.join(kit_dir, 'ServerCapabilities.swift'))
    assert_includes capabilities, 'struct ServerCapabilities'

    api_error = File.read(File.join(kit_dir, 'HappyClawAPIError.swift'))
    assert_includes api_error, 'enum HappyClawErrorCode'
    assert_includes api_error, 'retry_after_seconds'

    resilient = File.read(File.join(kit_dir, 'ResilientDecoding.swift'))
    assert_includes resilient, 'struct ResilientArray'
    refute resilient.include?('enum HappyClawAPIError')

    models = File.read(File.join(kit_dir, 'Models.swift'))
    refute models.include?('let isOwner:')
    refute models.include?('let ownerId:')
  end

  def test_w2_transport_injection_and_demo_hub_isolation
    root = File.expand_path('..', __dir__)

    demo_pkg_path = File.join(root, 'Packages/HappyClawDemo/Package.swift')
    assert(File.exist?(demo_pkg_path), 'Packages/HappyClawDemo/Package.swift must exist')
    demo_pkg = File.read(demo_pkg_path)
    assert_includes demo_pkg, 'HappyClawKit'
    assert_includes demo_pkg, 'HappyClawCore'
    refute demo_pkg.include?('HappyClawFeatures')
    refute demo_pkg.include?('HappyClawSession')

    extensions_yml = File.read(File.join(root, 'Apps/iOS/system-extensions.yml'))
    refute extensions_yml.include?('HappyClawDemo')
    session_pkg = File.read(File.join(root, 'Packages/HappyClawSession/Package.swift'))
    refute session_pkg.include?('HappyClawDemo')

    # Moved fixtures live in HappyClawDemo, not HappyClawCore; test-only FakeHub lives in HappyClawDemoTesting.
    assert(File.exist?(File.join(root, 'Packages/HappyClawDemo/Sources/HappyClawDemo/HappyClawFixtures.swift')), 'Missing HappyClawFixtures in HappyClawDemo')
    assert(File.exist?(File.join(root, 'Packages/HappyClawDemo/Sources/HappyClawDemo/HappyClawStressFixtures.swift')), 'Missing HappyClawStressFixtures in HappyClawDemo')
    assert(File.exist?(File.join(root, 'Packages/HappyClawDemo/Sources/HappyClawDemoTesting/FakeHub.swift')), 'Missing FakeHub in HappyClawDemoTesting')
    refute File.exist?(File.join(root, 'Packages/HappyClawDemo/Sources/HappyClawDemo/FakeHub.swift'))
    refute File.read(File.join(root, 'project.yml')).include?('HappyClawDemoTesting')
    refute File.exist?(File.join(root, 'Packages/HappyClawCore/Sources/HappyClawCore/HappyClawFixtures.swift'))
    refute File.exist?(File.join(root, 'Packages/HappyClawCore/Sources/HappyClawCore/HappyClawStressFixtures.swift'))

    # Transports boundary in HappyClawKit.
    transports = File.read(File.join(root, 'Packages/HappyClawKit/Sources/HappyClawKit/Transports.swift'))
    assert_includes transports, 'protocol HTTPTransport'
    assert_includes transports, 'protocol EventTransport'

    # No direct URLSession.data(for:) in package Sources outside Transports.swift.
    source_files = Dir.glob(File.join(root, 'Packages/*/Sources/**/*.swift')).reject { |p| p.include?('/.build/') }
    direct_data_calls = source_files.reject { |p| File.basename(p) == 'Transports.swift' }.select do |p|
      File.read(p).include?('.data(for:')
    end
    assert_equal [], direct_data_calls

    # Zero isDemoMode anywhere in Packages/ or Apps/ Swift sources.
    all_swift = Dir.glob(File.join(root, '{Packages,Apps}/**/*.swift')).reject { |p| p.include?('/.build/') }
    demo_flag_hits = all_swift.select { |p| File.read(p).include?('isDemoMode') }
    assert_equal [], demo_flag_hits

    # R0-7.3: Zero URLProtocol subclasses or nonisolated(unsafe) captures in package test suites.
    test_files = Dir.glob(File.join(root, 'Packages/*/Tests/**/*.swift')).reject { |p| p.include?('/.build/') }
    url_protocol_hits = test_files.select { |p| File.read(p).include?('URLProtocol') }
    unsafe_hits = test_files.select { |p| File.read(p).include?('nonisolated(unsafe)') }
    assert_equal [], url_protocol_hits
    assert_equal [], unsafe_hits

    # Baseline and CI wiring.
    baseline = File.read(File.join(root, 'ci/architecture-baseline.txt'))
    assert_includes baseline, 'metric is_demo_mode 0'
    ios_ci = File.read(File.join(root, '.github/workflows/ios-ci.yml'))
    assert_includes ios_ci, 'Packages/HappyClawDemo'
    run_all = File.read(File.join(root, 'ci/run_all_tests.sh'))
    assert_includes run_all, 'HappyClawDemo'
  end

  def test_ios_ci_on_demand_ui_tests_and_artifact_controls
    root = File.expand_path('..', __dir__)
    workflow_path = File.join(root, '.github/workflows/ios-ci.yml')
    workflow = YAML.load_file(workflow_path)

    # YAML.load_file treats bare `on:` as boolean true in YAML 1.1
    triggers = workflow['on'] || workflow[true]
    assert(triggers.is_a?(Hash), 'ios-ci.yml must define trigger mapping')

    dispatch_inputs = triggers.dig('workflow_dispatch', 'inputs')
    assert(dispatch_inputs.is_a?(Hash), 'workflow_dispatch.inputs must be defined')
    assert_equal('boolean', dispatch_inputs.dig('ui_tests', 'type'))
    assert_equal(true, dispatch_inputs.dig('ui_tests', 'default'))
    assert_equal('string', dispatch_inputs.dig('only_testing', 'type'))
    assert_equal('choice', dispatch_inputs.dig('export_xcresults', 'type'))
    assert_equal('auto', dispatch_inputs.dig('export_xcresults', 'default'))
    assert_equal(%w[auto always never], dispatch_inputs.dig('export_xcresults', 'options'))

    ui_job = workflow.dig('jobs', 'ui-tests')
    assert(ui_job.is_a?(Hash), 'jobs.ui-tests must be defined')
    job_if = ui_job['if'].to_s
    assert_includes job_if, 'inputs.full'
    assert_includes job_if, "github.event_name == 'workflow_dispatch' && inputs.ui_tests"
    assert_includes job_if, 'run-ui-tests'

    run_step = (ui_job['steps'] || []).find { |s| s['run'].to_s.include?('ci/run_ios_smoke_and_audit.sh') }
    assert(!run_step.nil?, 'ui-tests must invoke ci/run_ios_smoke_and_audit.sh')
    step_env = run_step['env'] || {}
    assert_includes step_env['ARTIFACT_DIR'].to_s, 'ios-ui-test-artifacts'
    assert_includes step_env['ONLY_TESTING'].to_s, 'inputs.only_testing'
    assert_includes step_env['EXPORT_XCRESULTS'].to_s, 'inputs.export_xcresults'
    assert_includes step_env['EXPORT_XCRESULTS'].to_s, "runner.environment == 'github-hosted'"
    assert_includes step_env['EXPORT_XCRESULTS'].to_s, "'never'"

    # Public-repo privacy: every upload-artifact step is SHA-pinned, and raw .xcresult uploads
    # only run on github-hosted runners so self-hosted Mac hostnames/paths are never published.
    upload_steps = (ui_job['steps'] || []).select { |s| s['uses'].to_s.start_with?('actions/upload-artifact@') }
    assert(upload_steps.length >= 2, 'Expected both screenshot/diagnostic and xcresult upload steps')
    upload_steps.each do |step|
      assert step['uses'].match?(/@[0-9a-f]{40}\z/), "Unpinned upload-artifact action: #{step['uses']}"
    end
    xcresult_upload = upload_steps.find { |s| s.dig('with', 'path').to_s.include?('xcresults') }
    assert(!xcresult_upload.nil?, 'Expected dedicated xcresult upload step')
    assert_includes xcresult_upload['if'].to_s, 'always()'
    assert_includes xcresult_upload['if'].to_s, "runner.environment == 'github-hosted'"

    # Defense in depth: smoke script blocks self-hosted raw .xcresult export and sanitizes .ips crash reports.
    smoke_script = File.read(File.join(root, 'ci/run_ios_smoke_and_audit.sh'))
    assert_includes smoke_script, 'RUNNER_ENVIRONMENT'
    assert_includes smoke_script, 'sanitize_crash_report.py'
    refute smoke_script.include?('cp "$report" "$ARTIFACT_DIR/crash-reports/"')

    # Verify sanitize_crash_report.py strips $HOME, /Users/<name> (raw & JSON-escaped), and hostnames.
    sanitizer = File.join(root, 'ci/sanitize_crash_report.py')
    assert(File.exist?(sanitizer), 'Expected ci/sanitize_crash_report.py')
    require 'tmpdir'
    Dir.mktmpdir('hc-ips-sanitize-test') do |dir|
      src_path = File.join(dir, 'HappyClaw-test.ips')
      dst_path = File.join(dir, 'sanitized.ips')
      sample = <<~IPS
        {"app_name":"HappyClaw","bug_type":"309"}
        {"procPath":"/Users/ci-secret-user/Library/Developer/CoreSimulator/Devices/ABC/HappyClaw.app/HappyClaw","escaped":"\\/Users\\/ci-secret-user\\/Library\\/Logs","home":"#{ENV['HOME']}/Desktop","host":"MyPrivateMacMini.local","shortHost":"MyPrivateMacMini","exception":{"type":"EXC_BAD_ACCESS"}}
      IPS
      File.write(src_path, sample)
      ok = system(
        { 'SANITIZE_EXTRA_HOSTS' => "MyPrivateMacMini.local\nMyPrivateMacMini" },
        'python3', '-I', sanitizer, src_path, dst_path
      )
      assert(ok, 'sanitize_crash_report.py exited non-zero')
      out = File.read(dst_path)
      refute out.include?('ci-secret-user')
      refute out.include?('MyPrivateMacMini')
      refute out.include?(ENV['HOME']) unless ENV['HOME'].to_s.empty? || ENV['HOME'] == '/'
      assert_includes out, '/Users/<REDACTED>/Library/Developer/CoreSimulator/Devices/ABC/HappyClaw.app/HappyClaw'
      assert_includes out, '\\/Users\\/<REDACTED>\\/Library\\/Logs'
      assert_includes out, '<REDACTED_HOST>'
      assert_includes out, 'EXC_BAD_ACCESS'
    end
  end

  # UI tests run by test plan, not by class lists: Full (the scheme's default, nightly) runs every
  # unit and UI test unfiltered, Smoke (releases) selects a few; ci/check_test_plans.py checks that
  # each selected test still exists. One job builds once and runs iPhone (+ iPad for full).
  def test_ui_tests_use_full_and_smoke_test_plans
    root = File.expand_path('..', __dir__)
    workflow = YAML.load_file(File.join(root, '.github/workflows/ios-ci.yml'))
    job = workflow.dig('jobs', 'ui-tests')
    assert(job['strategy'].nil?, 'ui-tests must be one job that builds once')
    full = JSON.parse(File.read(File.join(root, 'Apps/iOS/TestPlans/Full.xctestplan')))
    names = full['testTargets'].map { |t| t.dig('target', 'name') }
    assert_equal %w[HappyClawTests HappyClawUITests], names.sort
    full['testTargets'].each do |t|
      assert(t['selectedTests'].nil?, 'Full must not filter tests')
      assert(t['skippedTests'].nil?, 'Full must not skip tests')
    end
    project = File.read(File.join(root, 'project.yml'))
    assert(project.match?(%r{path: Apps/iOS/TestPlans/Full\.xctestplan\n\s+defaultPlan: true}), 'Full plan must be the default')
    run = job['steps'].find { |s| s['run'].to_s.include?('ci/run_ios_smoke_and_audit.sh') }['run']
    assert_includes run, 'plan=Smoke'
    # iPhone and iPad simulators go to the script as destinations (';') of slim simulators each.
    assert_includes run, 'SIM_GROUPS="${SIM_UDID_SHARDS:-$SIM_UDID}${SIM_UDID_IPAD:+;${SIM_UDID_IPAD_SHARDS:-$SIM_UDID_IPAD}}"'
    # Xcode's parallel-testing clones boot stock under new UDIDs that the log and crash audits never
    # see (load 743 on the Mac); CI shards across its own slim simulators instead.
    assert_includes run, 'PARALLEL_WORKERS=1'

    # Self-hosted simulator concurrency guardrail: cap simultaneous booted simulators to <=2 via
    # ci-simulator max-booted and run_ios_smoke_and_audit.sh MAX_CONCURRENT_SIMS wave execution.
    sim_steps = job['steps'].select { |s| s['uses'] == './.github/actions/ci-simulator' }
    assert_equal 2, sim_steps.length
    sim_steps.each do |st|
      assert_includes st.dig('with', 'max-booted').to_s, "HC_UI_MAX_CONCURRENT_SIMS || '2'"
    end
    run_step = job['steps'].find { |s| s['run'].to_s.include?('ci/run_ios_smoke_and_audit.sh') }
    assert_includes run_step.dig('env', 'MAX_CONCURRENT_SIMS').to_s, "HC_UI_MAX_CONCURRENT_SIMS || '2'"
    sim_action = File.read(File.join(root, '.github/actions/ci-simulator/action.yml'))
    assert_includes sim_action, 'max-booted:'
    assert_includes sim_action, 'HC_CI_BOOTED_COUNT'
    smoke_script = File.read(File.join(root, 'ci/run_ios_smoke_and_audit.sh'))
    assert_includes smoke_script, 'resolve_wave_size'
    assert_includes smoke_script, 'shutdown_and_wait'
    repo_checks_run = (workflow.dig('jobs', 'repo-checks', 'steps') || []).map { |s| s['run'].to_s }.join("\n")
    assert_includes repo_checks_run, 'bash ci/run_ios_smoke_and_audit.sh --self-test'

    # Xcode 27.2 CAS compilation caching: wired on self-hosted stable DerivedData with all 5
    # path-independent relocatable flags, and disabled on release archives.
    prepare_action = File.read(File.join(root, '.github/actions/prepare-apple-runner/action.yml'))
    assert_includes prepare_action, 'HC_COMPILATION_CACHE_CAS_PATH'
    assert_includes prepare_action, 'HC_COMPILATION_CACHE_LIMIT_SIZE'
    assert_includes prepare_action, 'HC_XCODEBUILD_JOBS'

    relocatable_cas_flags = %w[
      COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES=YES
      SWIFT_ENABLE_PREFIX_MAPPING=YES
      SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES
      CLANG_ENABLE_PREFIX_MAPPING=YES
      CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES
    ]
    %w[
      .github/workflows/ios-ci.yml
      ci/run_ios_smoke_and_audit.sh
      ci/run_all_tests.sh
      .dev.json
    ].each do |rel_path|
      content = File.read(File.join(root, rel_path))
      assert_includes content, 'COMPILATION_CACHE_ENABLE_CACHING=YES'
      # Every block that enables CAS must pass all 5 Xcode 27 relocatable flags.
      enable_count = content.scan(/COMPILATION_CACHE_ENABLE_CACHING=YES/).length
      relocatable_cas_flags.each do |flag|
        flag_count = content.scan(Regexp.new(Regexp.escape(flag))).length
        assert(
          flag_count >= enable_count,
          "#{rel_path}: expected #{flag} alongside every COMPILATION_CACHE_ENABLE_CACHING=YES (#{flag_count} < #{enable_count})"
        )
      end
    end

    baseline_path = File.join(root, 'ci/ui-test-durations-baseline.json')
    assert(File.exist?(baseline_path), 'Missing ci/ui-test-durations-baseline.json')
    baseline_json = JSON.parse(File.read(baseline_path))
    assert(baseline_json['iphone'].is_a?(Hash) && !baseline_json['iphone'].empty?, 'Baseline must define iphone weights')
    assert(baseline_json['ipad'].is_a?(Hash) && !baseline_json['ipad'].empty?, 'Baseline must define ipad weights')

    release = YAML.load_file(File.join(root, '.github/workflows/release.yml'))
    assert_equal 'smoke', release.dig('jobs', 'tests', 'with', 'ui_scope')
    nightly = YAML.load_file(File.join(root, '.github/workflows/ios-nightly.yml'))
    assert_equal 'full', nightly.dig('jobs', 'regression', 'with', 'ui_scope')
  end

  def test_binary_symbol_guard_wired_in_ci_and_release
    root = File.expand_path('..', __dir__)
    assert(File.exist?(File.join(root, 'ci/check_binary_symbols.sh')), 'Missing ci/check_binary_symbols.sh')

    release = YAML.load_file(File.join(root, '.github/workflows/release.yml'))
    %w[testflight macos mac-testflight].each do |job_name|
      steps = release.dig('jobs', job_name, 'steps') || []
      archive_step = steps.find { |s| s['run'].to_s.include?('ci/check_binary_symbols.sh') && s['run'].to_s.include?('--archive "$archive_path"') }
      assert(!archive_step.nil?, "release.yml job #{job_name} must run check_binary_symbols.sh --archive")
      run_text = archive_step['run'].to_s
      assert_includes run_text, 'git show "${GITHUB_SHA}:ci/check_binary_symbols.sh"'
      if run_text.include?('-exportArchive')
        assert(
          run_text.index('--archive "$archive_path"') < run_text.index('-exportArchive'),
          "release.yml job #{job_name} must run check_binary_symbols.sh before -exportArchive"
        )
      end
    end

    ci = YAML.load_file(File.join(root, '.github/workflows/ios-ci.yml'))
    repo_checks_run = (ci.dig('jobs', 'repo-checks', 'steps') || []).map { |s| s['run'].to_s }.join("\n")
    assert_includes repo_checks_run, 'bash ci/check_binary_symbols.sh --self-test'

    build_run = (ci.dig('jobs', 'build', 'steps') || []).map { |s| s['run'].to_s }.join("\n")
    assert_includes build_run, 'ci/check_binary_symbols.sh --app'
    assert_includes build_run, 'Debug-iphonesimulator/HappyClaw.app'
    assert_includes build_run, 'macos-debug/Build/Products/Debug/HappyClaw.app'

    kit_run = (ci.dig('jobs', 'kit-tests', 'steps') || []).map { |s| s['run'].to_s }.join("\n")
    assert_includes kit_run, 'ci/check_binary_symbols.sh" --xctest-dir'
  end

  def test_baseline_monotonicity_gate_wired_in_ci
    root = File.expand_path('..', __dir__)
    assert(File.exist?(File.join(root, 'ci/check_baseline_monotonicity.py')), 'Missing ci/check_baseline_monotonicity.py')
    ci = YAML.load_file(File.join(root, '.github/workflows/ios-ci.yml'))
    steps = ci.dig('jobs', 'repo-checks', 'steps') || []
    mono_step = steps.find { |s| s['run'].to_s.include?('ci/check_baseline_monotonicity.py') && s.dig('env', 'BASE_SHA').to_s.include?('pull_request.base.sha') }
    assert(!mono_step.nil?, 'ios-ci.yml repo-checks must run check_baseline_monotonicity.py against pull_request.base.sha')
    assert_includes mono_step['run'].to_s, 'git show "$BASE_SHA:ci/architecture-baseline.txt"'
    assert_includes mono_step['run'].to_s, 'git show "$BASE_SHA:$checker"'

    opus_gate = File.read(File.join(root, '.github/workflows/opus-review-gate.yml'))
    assert_includes opus_gate, '.github/workflows/ios-ci.yml'
    assert_includes opus_gate, 'ci/check_baseline_monotonicity.py'
  end

  def test_release_notes_legacy_revision_compatibility
    require 'fileutils'
    require 'open3'
    require 'tmpdir'

    root = File.expand_path('..', __dir__)
    release = YAML.load_file(File.join(root, '.github/workflows/release.yml'))
    target_steps = {
      'testflight' => 'Format structured TestFlight release notes',
      'mac-testflight' => 'Format TestFlight release notes (same rules as iOS)',
    }

    new_generator_src = File.read(File.join(root, 'ci/generate_release_notes.rb'))
    legacy_generator_src = <<~'RUBY'
      #!/usr/bin/env ruby
      locale_idx = ARGV.index("--locale")
      locale = locale_idx && ARGV[locale_idx + 1] ? ARGV[locale_idx + 1] : "zh-Hans"
      notes = "Legacy #{locale}: #{ENV.fetch('CUSTOM_RELEASE_NOTES', '')}"
      File.write(ENV["OUTPUT_FILE"], notes) if ENV["OUTPUT_FILE"] && !ENV["OUTPUT_FILE"].empty?
      puts notes
    RUBY

    target_steps.each do |job_name, step_name|
      steps = release.dig('jobs', job_name, 'steps') || []
      step = steps.find { |s| s['name'] == step_name }
      assert(!step.nil?, "release.yml job #{job_name} missing step #{step_name.inspect}")
      assert_equal '${{ github.sha }}', step.dig('env', 'WORKFLOW_SHA')

      run_script = step['run'].to_s
      assert_includes run_script, 'git show "${WORKFLOW_SHA}:ci/generate_release_notes.rb"'
      assert_includes run_script, 'OUTPUT_FILE="${notes_zh_file}"'
      assert_includes run_script, 'OUTPUT_FILE="${notes_en_file}"'

      Dir.mktmpdir("hc-release-notes-compat-#{job_name}-") do |dir|
        repo = File.join(dir, 'repo')
        runner_temp = File.join(dir, 'runner_temp')
        FileUtils.mkdir_p(File.join(repo, 'ci'))
        FileUtils.mkdir_p(runner_temp)

        git = ->(*args) do
          out, status = Open3.capture2e('git', '-C', repo, *args)
          raise "git #{args.join(' ')} failed: #{out}" unless status.success?
          out.strip
        end
        git.call('init', '-q', '-b', 'main')
        git.call('config', 'user.email', 'test@example.invalid')
        git.call('config', 'user.name', 'test')
        git.call('config', 'commit.gpgsign', 'false')

        File.write(File.join(repo, 'ci/generate_release_notes.rb'), legacy_generator_src)
        git.call('add', 'ci/generate_release_notes.rb')
        git.call('commit', '-q', '-m', 'feat: legacy generator baseline')
        legacy_sha = git.call('rev-parse', 'HEAD')

        File.write(File.join(repo, 'ci/generate_release_notes.rb'), new_generator_src)
        git.call('add', 'ci/generate_release_notes.rb')
        git.call('commit', '-q', '-m', 'feat(ci): add bilingual generator')
        workflow_sha = git.call('rev-parse', 'HEAD')

        # Simulate checking out an older ref that still has the legacy generator.
        git.call('checkout', '-q', legacy_sha)

        base_env = {
          'GITHUB_REF_TYPE' => 'branch',
          'GITHUB_REF_NAME' => 'main',
          'GITHUB_REPOSITORY' => 'flipped0119/happyclaw-apple',
          'RUNNER_TEMP' => runner_temp,
          'MARKETING_VERSION' => '0.4.1',
          'BUILD_NUMBER' => '101',
          'HAS_PREEXISTING_RELEASE' => 'false',
        }

        # Case 1: WORKFLOW_SHA is available -> uses workflow revision's bilingual generator.
        gh_env_1 = File.join(dir, 'github_env_1')
        File.write(gh_env_1, '')
        env_1 = base_env.merge(
          'GITHUB_ENV' => gh_env_1,
          'WORKFLOW_SHA' => workflow_sha,
          'INPUT_NOTES' => '中文测试说明',
          'INPUT_NOTES_EN' => 'English test notes'
        )
        out_1, status_1 = Open3.capture2e(env_1, 'bash', '-c', run_script, chdir: repo)
        assert(status_1.success?, "#{job_name} workflow-sha bilingual fallback failed: #{out_1}")
        assert_equal '中文测试说明', File.read(File.join(runner_temp, 'release-notes-zh-Hans.txt')).strip
        assert_equal 'English test notes', File.read(File.join(runner_temp, 'release-notes-en-US.txt')).strip

        # Case 2: WORKFLOW_SHA unavailable -> falls back to legacy --locale + OUTPUT_FILE interface.
        FileUtils.rm_f(File.join(runner_temp, 'release-notes-zh-Hans.txt'))
        FileUtils.rm_f(File.join(runner_temp, 'release-notes-en-US.txt'))
        gh_env_2 = File.join(dir, 'github_env_2')
        File.write(gh_env_2, '')
        env_2 = base_env.merge(
          'GITHUB_ENV' => gh_env_2,
          'WORKFLOW_SHA' => '',
          'INPUT_NOTES' => 'Manual legacy note',
          'INPUT_NOTES_EN' => ''
        )
        out_2, status_2 = Open3.capture2e(env_2, 'bash', '-c', run_script, chdir: repo)
        assert(status_2.success?, "#{job_name} legacy CLI fallback failed: #{out_2}")
        assert_equal 'Legacy zh-Hans: Manual legacy note', File.read(File.join(runner_temp, 'release-notes-zh-Hans.txt')).strip
        assert_equal 'Legacy en-US: Manual legacy note', File.read(File.join(runner_temp, 'release-notes-en-US.txt')).strip
      end
    end
  end
end

runner = AuditRegressionTest.new
tests = AuditRegressionTest.instance_methods(false).grep(/^test_/).sort
tests.each { |test| runner.public_send(test) }
puts "#{tests.length} tests, #{runner.assertions} assertions passed"
