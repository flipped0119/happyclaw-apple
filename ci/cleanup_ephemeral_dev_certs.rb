#!/usr/bin/env ruby
# frozen_string_literal: true

# Snapshot development certificate IDs before signing, then revoke only new IDs.
# No snapshot means no deletion. Never select certificates by their name.

require 'base64'
require 'json'
require 'net/http'
require 'openssl'
require 'open3'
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

def cleanup_candidates(certs, existing_ids, owned_fingerprints)
  certs.select do |cert|
    next false unless %w[DEVELOPMENT IOS_DEVELOPMENT].include?(cert.dig('attributes', 'certificateType'))
    next false if existing_ids.include?(cert.fetch('id'))
    content = cert.dig('attributes', 'certificateContent')
    next false unless content
    fingerprint = OpenSSL::Digest::SHA1.hexdigest(OpenSSL::X509::Certificate.new(Base64.decode64(content)).to_der).upcase
    owned_fingerprints.include?(fingerprint)
  end
end

# Inspection only: the name identifies candidates, never ownership or permission to revoke.
def api_created_certificates(certs)
  certs.select do |cert|
    attrs = cert['attributes'] || {}
    %w[DEVELOPMENT IOS_DEVELOPMENT].include?(attrs['certificateType']) &&
      [attrs['name'], attrs['displayName']].any? { |name| name.to_s.match?(/Created via API/i) }
  end
end

def run_cleanup_cli(args = ARGV)
  dry_run = args.include?('--dry-run')
  mode, snapshot_path = args.reject { |arg| arg == '--dry-run' }
  abort 'Usage: cleanup_ephemeral_dev_certs.rb (--snapshot|--cleanup) SNAPSHOT_PATH [--dry-run] | --list-api-created' unless
    (%w[--snapshot --cleanup].include?(mode) && snapshot_path) || (mode == '--list-api-created' && snapshot_path.nil?)
  # A failed/missing snapshot must never be interpreted as an empty team.
  abort 'Certificate snapshot missing; refusing cleanup' if mode == '--cleanup' && !File.file?(snapshot_path)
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

  if mode == '--list-api-created'
    api_created_certificates(certs).each do |cert|
      puts JSON.generate(id: cert['id'], attributes: (cert['attributes'] || {}).reject { |key, _| key == 'certificateContent' })
    end
    exit 0
  end

  if mode == '--snapshot'
    File.write(snapshot_path, JSON.generate(certs.map { |cert| cert.fetch('id') }))
    exit 0
  end
  existing_ids = JSON.parse(File.read(snapshot_path))
  abort 'Invalid certificate snapshot' unless existing_ids.is_a?(Array) && existing_ids.all? { |id| id.is_a?(String) }
  # A concurrent job may create a new team certificate after our snapshot. Require
  # its private key to exist on this runner as well as its ID being new.
  identities, status = Open3.capture2('security', 'find-identity', '-v', '-p', 'codesigning')
  abort 'Cannot inspect runner signing identities; refusing cleanup' unless status.success?
  owned_fingerprints = identities.scan(/\b[0-9A-F]{40}\b/)
  ephemeral = cleanup_candidates(certs, existing_ids, owned_fingerprints)
  puts "Found #{ephemeral.length} new development certificate(s) eligible for cleanup."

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
end

run_cleanup_cli if $PROGRAM_NAME == __FILE__
