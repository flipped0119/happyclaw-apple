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

dry_run = ARGV.include?('--dry-run')
key_id = ENV.fetch('APP_STORE_CONNECT_KEY_ID')
issuer_id = ENV.fetch('APP_STORE_CONNECT_ISSUER_ID')
key_path = ENV.fetch('APP_STORE_CONNECT_KEY_PATH')

unless File.exist?(key_path)
  warn "ASC key file not found at #{key_path}; skipping ephemeral development certificate cleanup."
  exit 0
end

token = make_jwt(issuer_id, key_id, key_path)

dev_types = %w[DEVELOPMENT IOS_DEVELOPMENT]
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

ephemeral = certs.select do |cert|
  attrs = cert['attributes'] || {}
  type = attrs['certificateType'].to_s
  display_name = attrs['displayName'].to_s
  name = attrs['name'].to_s
  dev_types.include?(type) && (display_name.match?(/created via api/i) || name.match?(/created via api/i))
end

puts "Found #{certs.length} development certificate(s); #{ephemeral.length} ephemeral API certificate(s) eligible for cleanup."

if ephemeral.empty?
  exit 0
end

failures = 0
ephemeral.each do |cert|
  id = cert['id']
  attrs = cert['attributes'] || {}
  summary = "id=#{id} type=#{attrs['certificateType']} displayName=#{attrs['displayName'].inspect} name=#{attrs['name'].inspect} expires=#{attrs['expirationDate']}"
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
