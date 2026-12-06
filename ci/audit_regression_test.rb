# frozen_string_literal: true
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

end

runner = AuditRegressionTest.new
tests = AuditRegressionTest.instance_methods(false).grep(/^test_/).sort
tests.each { |test| runner.public_send(test) }
puts "#{tests.length} tests, #{runner.assertions} assertions passed"
