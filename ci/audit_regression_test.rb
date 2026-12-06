# frozen_string_literal: true
require 'yaml'
require_relative 'cleanup_ephemeral_dev_certs'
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
  def certificate(id, fingerprint_owned: true, type: 'DEVELOPMENT')
    key = OpenSSL::PKey::RSA.new(1024)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = id.bytes.sum
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=Created via API')
    cert.public_key = key.public_key
    cert.not_before = Time.now
    cert.not_after = Time.now + 60
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    fingerprint = OpenSSL::Digest::SHA1.hexdigest(cert.to_der).upcase
    [{ 'id' => id, 'attributes' => { 'certificateType' => type, 'certificateContent' => Base64.strict_encode64(cert.to_der) } }, fingerprint_owned ? fingerprint : nil]
  end

  def test_certificate_cleanup_requires_new_id_and_runner_private_key
    old, old_key = certificate('old')
    fresh, fresh_key = certificate('new')
    concurrent, = certificate('other-runner', fingerprint_owned: false)
    distribution, distribution_key = certificate('distribution', type: 'DISTRIBUTION')
    candidates = cleanup_candidates([old, fresh, concurrent, distribution], ['old'], [old_key, fresh_key, distribution_key])
    assert_equal ['new'], candidates.map { |c| c['id'] }
  end

  def test_api_created_listing_only_selects_development_candidates
    development = { 'id' => 'api-dev', 'attributes' => { 'certificateType' => 'DEVELOPMENT', 'name' => 'Created via API' } }
    distribution = { 'id' => 'api-dist', 'attributes' => { 'certificateType' => 'DISTRIBUTION', 'name' => 'Created via API' } }
    manual = { 'id' => 'manual', 'attributes' => { 'certificateType' => 'DEVELOPMENT', 'name' => 'Alice' } }
    assert_equal [development], api_created_certificates([development, distribution, manual])
    # Exercise the actual command in a subprocess with a fake ASC transport. Any
    # request other than GET fails, so a revoke would fail this regression.
    require 'tempfile'
    Tempfile.create(['hc-list-only', '.rb']) do |stub|
      stub.write(<<~RUBY)
        require #{File.expand_path('cleanup_ephemeral_dev_certs.rb', __dir__).inspect}
        def make_jwt(*)
          'test-token'
        end
        def asc_request(method, *)
          abort 'Read-only listing attempted a mutation' unless method == :get
          response = Net::HTTPOK.new('1.1', '200', 'OK')
          response.instance_variable_set(:@read, true)
          response.body = #{JSON.generate('data' => [development, distribution, manual]).inspect}
          response
        end
        run_cleanup_cli
      RUBY
      stub.flush
      env = { 'APP_STORE_CONNECT_KEY_ID' => 'test', 'APP_STORE_CONNECT_ISSUER_ID' => 'test', 'APP_STORE_CONNECT_KEY_PATH' => stub.path }
      output, error, status = Open3.capture3(env, RbConfig.ruby, stub.path, '--list-api-created')
      assert status.success?, error
      assert_equal ['api-dev'], output.lines.map { |line| JSON.parse(line).fetch('id') }
    end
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
  def test_missing_certificate_snapshot_fails_closed_before_accessing_credentials
    _, error, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'cleanup_ephemeral_dev_certs.rb'), '--cleanup', "/tmp/hc-missing-#{Process.pid}.json")
    refute status.success?
    assert_includes error, 'snapshot missing'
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
