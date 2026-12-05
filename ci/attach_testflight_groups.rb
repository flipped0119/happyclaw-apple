#!/usr/bin/env ruby
# frozen_string_literal: true

# Best-effort attachment of an uploaded TestFlight build to internal/external beta groups,
# plus automatic Beta App Review submission when external groups are included.
#
# Designed to run as a separate non-blocking step (`continue-on-error: true`) after
# `apple-actions/upload-testflight-build` succeeds so external beta review quirks never
# fail the primary TestFlight release or internal distribution.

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

def asc_request(method, path, token, body: nil)
  uri = URI("https://api.appstoreconnect.apple.com#{path}")
  klass = { get: Net::HTTP::Get, post: Net::HTTP::Post }[method]
  req = klass.new(uri)
  req['Authorization'] = "Bearer #{token}"
  req['Accept'] = 'application/json'
  if body
    req['Content-Type'] = 'application/json'
    req.body = JSON.generate(body)
  end
  Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
end

raw_groups = [
  ENV['TESTFLIGHT_GROUPS'].to_s,
  ENV['TESTFLIGHT_EXTERNAL_GROUPS'].to_s,
].join("\n")

group_names = raw_groups
  .split(/[\r\n,]+/)
  .map(&:strip)
  .reject(&:empty?)
  .uniq

if group_names.empty?
  puts 'No TESTFLIGHT_GROUPS / TESTFLIGHT_EXTERNAL_GROUPS configured; skipping group attachment.'
  exit 0
end

key_id = ENV.fetch('APP_STORE_CONNECT_KEY_ID')
issuer_id = ENV.fetch('APP_STORE_CONNECT_ISSUER_ID')
key_path = ENV.fetch('APP_STORE_CONNECT_KEY_PATH')
bundle_id = ENV.fetch('BUNDLE_ID')
marketing_version = ENV.fetch('MARKETING_VERSION')
build_number = ENV.fetch('BUILD_NUMBER')

token = make_jwt(issuer_id, key_id, key_path)

apps_res = asc_request(:get, "/v1/apps?filter[bundleId]=#{URI.encode_www_form_component(bundle_id)}", token)
unless apps_res.is_a?(Net::HTTPSuccess)
  puts "::warning::ASC app lookup failed (#{apps_res.code}): #{apps_res.body}"
  exit 0
end
app = (JSON.parse(apps_res.body)['data'] || []).first
unless app
  puts "::warning::No App Store Connect app found for #{bundle_id}"
  exit 0
end
app_id = app['id']

builds_res = asc_request(
  :get,
  "/v1/builds?filter[app]=#{app_id}&filter[preReleaseVersion.version]=#{URI.encode_www_form_component(marketing_version)}&filter[version]=#{URI.encode_www_form_component(build_number)}&limit=5",
  token
)
unless builds_res.is_a?(Net::HTTPSuccess)
  puts "::warning::ASC build lookup failed (#{builds_res.code}): #{builds_res.body}"
  exit 0
end
build = (JSON.parse(builds_res.body)['data'] || []).first
unless build
  puts "::warning::Build #{marketing_version} (#{build_number}) not yet queryable for group attachment."
  exit 0
end
build_id = build['id']

groups_res = asc_request(:get, "/v1/apps/#{app_id}/betaGroups?limit=200", token)
unless groups_res.is_a?(Net::HTTPSuccess)
  puts "::warning::ASC betaGroups lookup failed (#{groups_res.code}): #{groups_res.body}"
  exit 0
end
available_groups = JSON.parse(groups_res.body)['data'] || []
group_by_name = available_groups.each_with_object({}) do |g, acc|
  name = g.dig('attributes', 'name').to_s.strip
  acc[name] = g unless name.empty?
end

attached_external = false
group_names.each do |name|
  group = group_by_name[name]
  unless group
    puts "::warning::TestFlight beta group '#{name}' not found in App Store Connect (available: #{group_by_name.keys.join(', ')})"
    next
  end
  group_id = group['id']
  is_internal = group.dig('attributes', 'isInternalGroup') == true
  attach_res = asc_request(
    :post,
    "/v1/betaGroups/#{group_id}/relationships/builds",
    token,
    body: { data: [{ type: 'builds', id: build_id }] }
  )
  if attach_res.is_a?(Net::HTTPSuccess) || attach_res.code == '204' || attach_res.code == '409'
    puts "Attached build #{marketing_version} (#{build_number}) to #{is_internal ? 'internal' : 'external'} group '#{name}'."
    attached_external = true unless is_internal
  else
    puts "::warning::Failed attaching build to group '#{name}' (#{attach_res.code}): #{attach_res.body}"
  end
end

if attached_external
  submit_res = asc_request(
    :post,
    '/v1/betaAppReviewSubmissions',
    token,
    body: {
      data: {
        type: 'betaAppReviewSubmissions',
        relationships: {
          build: { data: { type: 'builds', id: build_id } }
        }
      }
    }
  )
  if submit_res.is_a?(Net::HTTPSuccess)
    puts "Submitted build #{marketing_version} (#{build_number}) for external Beta App Review."
  elsif submit_res.code == '409'
    puts "Build #{marketing_version} (#{build_number}) already submitted or approved for external Beta App Review."
  else
    puts "::warning::External Beta App Review submission returned #{submit_res.code}: #{submit_res.body}"
  end
end
