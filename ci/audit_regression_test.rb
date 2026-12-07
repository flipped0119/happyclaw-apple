# frozen_string_literal: true
Encoding.default_external = Encoding::UTF_8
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

  def refute(condition)
    assert(!condition, 'Expected false')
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
    refute File.read(File.join(root, '.github/workflows/macos-release.yml')).include?('upload_testflight')
  end

  def test_testflight_trigger_and_capability_plist_wiring
    root = File.expand_path('..', __dir__)
    tf_workflow = YAML.load_file(File.join(root, '.github/workflows/ios-testflight.yml'))
    on_block = tf_workflow[true] || tf_workflow['on']
    push_block = on_block.fetch('push')
    # Releases from main wait for iOS CI (workflow_run) instead of running on push.
    refute push_block.key?('branches')
    run_block = on_block.fetch('workflow_run')
    assert_equal ['iOS CI'], run_block.fetch('workflows')
    assert_equal ['main'], run_block.fetch('branches')
    jobs = tf_workflow.fetch('jobs')
    batch_if = jobs.dig('batch', 'if')
    assert_includes batch_if, "github.event.workflow_run.event == 'push'"
    assert_includes batch_if, "github.event.workflow_run.conclusion == 'success'"
    %w[pick-runner testflight].each do |job|
      assert_includes jobs.dig(job, 'if'), "needs.batch.result == 'success'"
    end
    group = tf_workflow.dig('concurrency', 'group')
    assert_includes group, "github.event.workflow_run.conclusion == 'success'"
    assert_includes group, 'ios-testflight-noop-'
    tf_steps = jobs.dig('testflight', 'steps')
    checkout = tf_steps.find { |st| st['name'] == 'Checkout' }
    assert_includes checkout.dig('with', 'ref'), 'github.event.workflow_run.head_sha'
    tf_steps.select { |st| st['name'].to_s.start_with?('Run HappyClaw', 'Run iOS 27 Simulator') }.each do |st|
      assert_includes st['if'].to_s, "github.event_name != 'workflow_run'"
    end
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
    assert_includes ios_plist, '<string>$(TeamIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID)</string>'
    assert_includes ios_plist, '<key>HappyClawLiveActivitiesEnabled</key>'
    assert_includes ios_plist, '<key>HappyClawWatchEnabled</key>'

    widget_plist = File.read(File.join(root, 'Apps/Widgets/Info.plist'))
    assert_includes widget_plist, '<string>$(HAPPYCLAW_SHARED_APP_GROUP)</string>'

    sys_ext = YAML.load_file(File.join(root, 'Apps/iOS/system-extensions.yml'))
    assert_equal '$(HAPPYCLAW_APP_GROUP)', sys_ext.dig('targets', 'HappyClawWidgets', 'settings', 'base', 'HAPPYCLAW_SHARED_APP_GROUP')

    live_act = YAML.load_file(File.join(root, 'Apps/iOS/live-activities.yml'))
    assert_equal '', live_act.dig('targets', 'HappyClawWidgets', 'settings', 'base', 'HAPPYCLAW_SHARED_APP_GROUP')

    macos_plist = File.read(File.join(root, 'Apps/macOS/Info.plist'))
    refute macos_plist.include?('HappyClawICloudKVSEnabled')
    refute File.exist?(File.join(root, 'Apps/Widgets/HappyClawWidgets.entitlements'))
  end

end

runner = AuditRegressionTest.new
tests = AuditRegressionTest.instance_methods(false).grep(/^test_/).sort
tests.each { |test| runner.public_send(test) }
puts "#{tests.length} tests, #{runner.assertions} assertions passed"
