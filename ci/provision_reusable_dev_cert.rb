#!/usr/bin/env ruby
# frozen_string_literal: true

# One-time provisioning helper that mints a single reusable "Apple Development"
# certificate via App Store Connect API (`POST /v1/certificates`), packages it
# with its private key into a password-protected PKCS#12 (.p12), and optionally
# uploads `APPLE_DEV_CERT_P12_BASE64` + `APPLE_DEV_CERT_PASSWORD` to a GitHub
# Actions Environment (default: `ios-testflight`) via `gh secret set`.
#
# Once configured, `.github/workflows/ios-testflight.yml` reuses this fixed
# certificate for every TestFlight archive and NEVER creates or revokes
# ephemeral API development certificates (eliminating Apple's
# "Your Certificate Has Been Revoked" email spam).
#
# Usage:
#   APP_STORE_CONNECT_KEY_ID=... \
#   APP_STORE_CONNECT_ISSUER_ID=... \
#   APP_STORE_CONNECT_KEY_PATH=~/.apple-keys/AuthKey_XXX.p8 \
#   ruby ci/provision_reusable_dev_cert.rb --upload-gh-env ios-testflight --repo owner/repo
#
# Self-test (offline, no Apple/GitHub API calls):
#   ruby ci/provision_reusable_dev_cert.rb --self-test

require 'base64'
require 'json'
require 'net/http'
require 'open3'
require 'openssl'
require 'optparse'
require 'securerandom'
require 'tmpdir'
require 'uri'

module ReusableDevCertProvisioner
  module_function

  def base64url(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  def der_to_raw_ecdsa(der_sig)
    asn1 = OpenSSL::ASN1.decode(der_sig)
    r = asn1.value[0].value.to_s(2).rjust(32, "\x00")[-32, 32]
    s = asn1.value[1].value.to_s(2).rjust(32, "\x00")[-32, 32]
    r + s
  end

  def make_jwt(issuer_id, key_id, key_path)
    now = Time.now.to_i
    header = { alg: 'ES256', kid: key_id, typ: 'JWT' }
    payload = {
      iss: issuer_id,
      iat: now,
      exp: now + 600,
      aud: 'appstoreconnect-v1'
    }
    signing_input = "#{base64url(JSON.generate(header))}.#{base64url(JSON.generate(payload))}"
    pkey = OpenSSL::PKey.read(File.read(key_path))
    der = pkey.sign(OpenSSL::Digest.new('SHA256'), signing_input)
    "#{signing_input}.#{base64url(der_to_raw_ecdsa(der))}"
  end

  def generate_key_and_csr(common_name: 'HappyClaw CI Reusable Dev Cert')
    key = OpenSSL::PKey::RSA.new(2048)
    req = OpenSSL::X509::Request.new
    req.version = 0
    req.subject = OpenSSL::X509::Name.new([['CN', common_name]])
    req.public_key = key.public_key
    req.sign(key, OpenSSL::Digest.new('SHA256'))
    [key, req]
  end

  # Builds a macOS `security import`-compatible PKCS#12 binary using OpenSSL CLI
  # (using `-legacy` on OpenSSL 3 so macOS Keychain accepts the PBE cipher).
  def build_p12_bytes(key_pem:, cert_der:, password:)
    Dir.mktmpdir('hc-p12-') do |dir|
      File.chmod(0o700, dir)
      key_path = File.join(dir, 'key.pem')
      cert_pem_path = File.join(dir, 'cert.pem')
      p12_path = File.join(dir, 'cert.p12')

      File.write(key_path, key_pem, perm: 0o600)
      cert = OpenSSL::X509::Certificate.new(cert_der)
      File.write(cert_pem_path, cert.to_pem, perm: 0o600)

      legacy_cmd = [
        'openssl', 'pkcs12', '-export', '-legacy',
        '-inkey', key_path,
        '-in', cert_pem_path,
        '-out', p12_path,
        '-passout', 'stdin'
      ]
      _out, err, status = Open3.capture3(*legacy_cmd, stdin_data: "#{password}\n")
      unless status.success?
        compat_cmd = [
          'openssl', 'pkcs12', '-export',
          '-keypbe', 'PBE-SHA1-3DES',
          '-certpbe', 'PBE-SHA1-3DES',
          '-macalg', 'sha1',
          '-inkey', key_path,
          '-in', cert_pem_path,
          '-out', p12_path,
          '-passout', 'stdin'
        ]
        _out, err, status = Open3.capture3(*compat_cmd, stdin_data: "#{password}\n")
        raise "openssl pkcs12 export failed: #{err}" unless status.success?
      end

      File.binread(p12_path)
    end
  end

  def request_development_certificate(token:, csr_pem:)
    uri = URI('https://api.appstoreconnect.apple.com/v1/certificates')
    req = Net::HTTP::Post.new(uri)
    req['Authorization'] = "Bearer #{token}"
    req['Content-Type'] = 'application/json'
    req['Accept'] = 'application/json'
    req.body = JSON.generate({
      data: {
        type: 'certificates',
        attributes: {
          certificateType: 'DEVELOPMENT',
          csrContent: csr_pem
        }
      }
    })
    res = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
    unless res.is_a?(Net::HTTPSuccess)
      raise "ASC API POST /v1/certificates failed (#{res.code}): #{res.body}"
    end
    JSON.parse(res.body)
  end

  def upload_gh_secret(name:, value:, env_name:, repo:)
    cmd = ['gh', 'secret', 'set', name, '--env', env_name]
    cmd += ['--repo', repo] if repo && !repo.empty?
    _out, err, status = Open3.capture3(*cmd, stdin_data: value)
    raise "gh secret set #{name} failed: #{err}" unless status.success?
  end

  def validate_out_p12_path!(path, repo_root: File.expand_path('..', __dir__))
    resolved = File.expand_path(path)
    root = File.expand_path(repo_root)
    if resolved == root || resolved.start_with?("#{root}#{File::SEPARATOR}")
      raise ArgumentError, "Refusing to write PKCS#12 inside repository directory (#{resolved}). Use an external path such as $TMPDIR or $RUNNER_TEMP."
    end
    resolved
  end

  def run_self_test
    puts 'Running ci/provision_reusable_dev_cert.rb self-test...'
    begin
      validate_out_p12_path!(File.expand_path('../leaked.p12', __dir__))
      raise 'Expected repo-internal --out-p12 path to be rejected'
    rescue ArgumentError
      # expected
    end
    validate_out_p12_path!(File.join(Dir.tmpdir, 'safe-dev-cert.p12'))

    key, csr = generate_key_and_csr(common_name: 'HappyClaw Provisioner SelfTest')
    raise 'CSR signature verification failed' unless csr.verify(key.public_key)

    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 42
    cert.subject = csr.subject
    cert.issuer = csr.subject
    cert.public_key = csr.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(key, OpenSSL::Digest.new('SHA256'))

    password = "selftest-#{SecureRandom.hex(12)}"
    p12_bytes = build_p12_bytes(key_pem: key.to_pem, cert_der: cert.to_der, password: password)
    raise 'Generated PKCS#12 is empty' if p12_bytes.nil? || p12_bytes.empty?

    # Verify the exported PKCS#12 can be parsed back with the password via openssl.
    Dir.mktmpdir('hc-p12-verify-') do |dir|
      p12_path = File.join(dir, 'verify.p12')
      File.binwrite(p12_path, p12_bytes)
      help_out, _ = Open3.capture2e('openssl', 'pkcs12', '-help')
      cmd = ['openssl', 'pkcs12', '-in', p12_path, '-nokeys', '-passin', 'stdin']
      cmd.insert(2, '-legacy') if help_out.include?('-legacy')
      out, err, status = Open3.capture3(*cmd, stdin_data: "#{password}\n")
      raise "PKCS#12 verification failed: #{err}" unless status.success?
      raise 'Subject missing from verified PKCS#12' unless out.include?('HappyClaw Provisioner SelfTest')
    end

    puts 'ci/provision_reusable_dev_cert.rb self-test passed.'
  end
end

if $PROGRAM_NAME == __FILE__
  options = {
    upload_gh_env: nil,
    repo: nil,
    out_p12: nil,
    self_test: false
  }

  OptionParser.new do |opts|
    opts.banner = 'Usage: ruby ci/provision_reusable_dev_cert.rb [options]'
    opts.on('--upload-gh-env ENV', 'Upload APPLE_DEV_CERT_P12_BASE64 & APPLE_DEV_CERT_PASSWORD to GitHub Environment') { |v| options[:upload_gh_env] = v }
    opts.on('--repo OWNER/REPO', 'Target GitHub repository for gh secret set') { |v| options[:repo] = v }
    opts.on('--out-p12 PATH', 'Optional local output path for the .p12 file (never inside a git repo)') { |v| options[:out_p12] = v }
    opts.on('--self-test', 'Run offline self-test') { options[:self_test] = true }
  end.parse!

  if options[:self_test]
    ReusableDevCertProvisioner.run_self_test
    exit 0
  end

  if options[:upload_gh_env].nil? && options[:out_p12].nil?
    warn 'Specify --upload-gh-env <env> and/or --out-p12 <path> (or --self-test).'
    exit 2
  end

  safe_out_path = options[:out_p12] ? ReusableDevCertProvisioner.validate_out_p12_path!(options[:out_p12]) : nil

  key_id = ENV.fetch('APP_STORE_CONNECT_KEY_ID')
  issuer_id = ENV.fetch('APP_STORE_CONNECT_ISSUER_ID')
  key_path = ENV.fetch('APP_STORE_CONNECT_KEY_PATH')
  raise "ASC private key not found at #{key_path}" unless File.exist?(key_path)

  token = ReusableDevCertProvisioner.make_jwt(issuer_id, key_id, key_path)
  key, csr = ReusableDevCertProvisioner.generate_key_and_csr
  response = ReusableDevCertProvisioner.request_development_certificate(token: token, csr_pem: csr.to_pem)

  cert_id = response.dig('data', 'id')
  attrs = response.dig('data', 'attributes') || {}
  cert_content_b64 = attrs['certificateContent']
  raise 'ASC API response missing certificateContent' if cert_content_b64.nil? || cert_content_b64.empty?

  cert_der = Base64.decode64(cert_content_b64)
  password = SecureRandom.base64(24)
  p12_bytes = ReusableDevCertProvisioner.build_p12_bytes(key_pem: key.to_pem, cert_der: cert_der, password: password)
  p12_b64 = Base64.strict_encode64(p12_bytes)

  if safe_out_path
    File.binwrite(safe_out_path, p12_bytes)
    File.chmod(0o600, safe_out_path)
    puts "Wrote PKCS#12 certificate to #{safe_out_path} (chmod 600)."
  end

  if options[:upload_gh_env]
    ReusableDevCertProvisioner.upload_gh_secret(
      name: 'APPLE_DEV_CERT_P12_BASE64',
      value: p12_b64,
      env_name: options[:upload_gh_env],
      repo: options[:repo]
    )
    ReusableDevCertProvisioner.upload_gh_secret(
      name: 'APPLE_DEV_CERT_PASSWORD',
      value: password,
      env_name: options[:upload_gh_env],
      repo: options[:repo]
    )
    puts "Uploaded APPLE_DEV_CERT_P12_BASE64 and APPLE_DEV_CERT_PASSWORD to GitHub Environment '#{options[:upload_gh_env]}'."
  end

  puts "Provisioned reusable Apple Development certificate: id=#{cert_id} serial=#{attrs['serialNumber']} expires=#{attrs['expirationDate']}"
end
