#!/usr/bin/env ruby
# frozen_string_literal: true

# Revokes orphaned ephemeral "Apple Development: Created via API (...)" certificates
# left behind by prior ephemeral CI runners using `xcodebuild -allowProvisioningUpdates`.
#
# Safety guarantees:
# - Only targets certificateType in DEVELOPMENT / IOS_DEVELOPMENT.
# - Only targets certificates whose `displayName` or `name` contains "Created via API"
#   (case-insensitive). Human-owned development certificates and all Distribution /
#   Cloud-Managed Distribution certificates are never touched.
# - Supports `--dry-run` to inspect matching certificates without revoking them.

require 'base64'
require 'json'
require 'net/http'
require 'openssl'
require 'rbconfig'
require 'uri'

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

def asc_request(method, url_or_path, token)
  uri = url_or_path.start_with?('http') ? URI(url_or_path) : URI("https://api.appstoreconnect.apple.com#{url_or_path}")
  klass = { get: Net::HTTP::Get, delete: Net::HTTP::Delete }.fetch(method)
  req = klass.new(uri)
  req['Authorization'] = "Bearer #{token}"
  req['Accept'] = 'application/json'
  Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
end

def normalize_serial(serial)
  serial.to_s.gsub(/[^0-9a-fA-F]/, '').upcase.sub(/\A0+/, '')
end

def select_ephemeral_certs(certs, preserve_ids: [], preserve_serials: [])
  dev_types = %w[DEVELOPMENT IOS_DEVELOPMENT]
  protected_ids = preserve_ids.map(&:to_s).reject(&:empty?)
  protected_serials = preserve_serials.map { |s| normalize_serial(s) }.reject(&:empty?)

  certs.select do |cert|
    id = cert['id'].to_s
    attrs = cert['attributes'] || {}
    type = attrs['certificateType'].to_s
    display_name = attrs['displayName'].to_s
    name = attrs['name'].to_s
    serial = normalize_serial(attrs['serialNumber'])

    next false if protected_ids.include?(id)
    next false if !serial.empty? && protected_serials.include?(serial)

    dev_types.include?(type) && (display_name.match?(/created via api/i) || name.match?(/created via api/i))
  end
end

def format_cert_summary(cert)
  id = cert['id']
  attrs = cert['attributes'] || {}
  "id=#{id} type=#{attrs['certificateType']} serial=#{attrs['serialNumber']} displayName=#{attrs['displayName'].inspect} name=#{attrs['name'].inspect} expires=#{attrs['expirationDate']}"
end

def fixed_dev_cert_configured?(env = ENV)
  !env['APPLE_DEV_CERT_P12_BASE64'].to_s.strip.empty? || env['USING_FIXED_DEV_CERT'].to_s.strip.downcase == 'true'
end

if ARGV.include?('--self-test')
  sample = [
    { 'id' => 'c-ephem', 'attributes' => { 'certificateType' => 'DEVELOPMENT', 'displayName' => 'Apple Development: Created via API (AAA)', 'serialNumber' => '00AB12' } },
    { 'id' => 'c-keep-serial', 'attributes' => { 'certificateType' => 'DEVELOPMENT', 'displayName' => 'Apple Development: Created via API (BBB)', 'serialNumber' => '00FF99' } },
    { 'id' => 'c-keep-id', 'attributes' => { 'certificateType' => 'IOS_DEVELOPMENT', 'name' => 'Created via API', 'serialNumber' => '1234' } },
    { 'id' => 'c-human', 'attributes' => { 'certificateType' => 'DEVELOPMENT', 'displayName' => 'Apple Development: Jane Doe', 'serialNumber' => '5555' } },
    { 'id' => 'c-dist', 'attributes' => { 'certificateType' => 'DISTRIBUTION', 'displayName' => 'Apple Distribution: Created via API', 'serialNumber' => '7777' } }
  ]
  picked = select_ephemeral_certs(sample, preserve_ids: ['c-keep-id'], preserve_serials: ['ff99'])
  raise "Expected only ['c-ephem'], got #{picked.map { |c| c['id'] }.inspect}" unless picked.map { |c| c['id'] } == ['c-ephem']
  summary = format_cert_summary(picked.first)
  raise "Expected summary to include serial 00AB12, got #{summary}" unless summary.include?('serial=00AB12')

  raise 'Expected APPLE_DEV_CERT_P12_BASE64 to trigger fixed-cert safeguard' unless fixed_dev_cert_configured?({ 'APPLE_DEV_CERT_P12_BASE64' => 'dGVzdA==' })
  raise 'Expected USING_FIXED_DEV_CERT=true to trigger fixed-cert safeguard' unless fixed_dev_cert_configured?({ 'USING_FIXED_DEV_CERT' => 'true' })
  raise 'Expected empty env not to trigger fixed-cert safeguard' if fixed_dev_cert_configured?({ 'APPLE_DEV_CERT_P12_BASE64' => '', 'USING_FIXED_DEV_CERT' => 'false' })

  # Subprocess failure-path test: even if import_signing_cert.sh failed (no USING_FIXED_DEV_CERT,
  # no PRESERVE_DEV_CERT_SERIAL) and cleanup is invoked, presence of APPLE_DEV_CERT_P12_BASE64
  # must short-circuit cleanly with exit 0 before making any ASC API call.
  ok = system(
    { 'APPLE_DEV_CERT_P12_BASE64' => 'dGVzdA==', 'USING_FIXED_DEV_CERT' => '', 'APP_STORE_CONNECT_KEY_ID' => nil, 'APP_STORE_CONNECT_ISSUER_ID' => nil, 'APP_STORE_CONNECT_KEY_PATH' => nil },
    RbConfig.ruby, __FILE__,
    out: File::NULL
  )
  raise 'Expected cleanup_ephemeral_dev_certs.rb to exit 0 safely when APPLE_DEV_CERT_P12_BASE64 is configured' unless ok

  puts 'ci/cleanup_ephemeral_dev_certs.rb self-test passed.'
  exit 0
end

dry_run = ARGV.include?('--dry-run')
force = ARGV.include?('--force')

if fixed_dev_cert_configured?(ENV) && !force
  puts 'Fixed reusable Apple Development certificate is configured (APPLE_DEV_CERT_P12_BASE64 / USING_FIXED_DEV_CERT=true); skipping ephemeral API certificate revocation to protect the fixed certificate. Pass --force to override.'
  exit 0
end
key_id = ENV.fetch('APP_STORE_CONNECT_KEY_ID')
issuer_id = ENV.fetch('APP_STORE_CONNECT_ISSUER_ID')
key_path = ENV.fetch('APP_STORE_CONNECT_KEY_PATH')

unless File.exist?(key_path)
  warn "ASC key file not found at #{key_path}; skipping ephemeral development certificate cleanup."
  exit 0
end

token = make_jwt(issuer_id, key_id, key_path)

certs = []
next_url = '/v1/certificates?filter[certificateType]=DEVELOPMENT,IOS_DEVELOPMENT&limit=200'

while next_url
  res = asc_request(:get, next_url, token)
  unless res.is_a?(Net::HTTPSuccess)
    warn "ASC API GET certificates failed (#{res.code}): #{res.body}"
    exit 1
  end
  payload = JSON.parse(res.body)
  certs.concat(payload['data'] || [])
  next_url = payload.dig('links', 'next')
end

preserve_ids = ENV.fetch('PRESERVE_DEV_CERT_ID', '').split(',').map(&:strip)
preserve_serials = ENV.fetch('PRESERVE_DEV_CERT_SERIAL', '').split(',').map(&:strip)
ephemeral = select_ephemeral_certs(certs, preserve_ids: preserve_ids, preserve_serials: preserve_serials)

puts "Found #{certs.length} development certificate(s); #{ephemeral.length} ephemeral API certificate(s) eligible for cleanup."

if ephemeral.empty?
  exit 0
end

puts "Planned cleanup list (#{ephemeral.length}):"
ephemeral.each { |cert| puts "  - #{format_cert_summary(cert)}" }

failures = 0
ephemeral.each do |cert|
  id = cert['id']
  summary = format_cert_summary(cert)
  if dry_run
    puts "[dry-run] Would revoke ephemeral cert: #{summary}"
    next
  end

  res = asc_request(:delete, "/v1/certificates/#{URI.encode_www_form_component(id)}", token)
  if res.is_a?(Net::HTTPSuccess) || res.code == '404'
    puts "Revoked ephemeral cert (#{res.code}): #{summary}"
  else
    warn "Failed to revoke ephemeral cert (#{res.code}): #{summary} -> #{res.body}"
    failures += 1
  end
end

exit(failures.zero? ? 0 : 1)
