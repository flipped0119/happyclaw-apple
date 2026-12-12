#!/usr/bin/env ruby
# frozen_string_literal: true

# Upserts per-locale TestFlight "What to Test" (`betaBuildLocalizations`) in App Store Connect
# so Chinese-locale testers receive `zh-Hans` release notes and English-locale testers receive
# `en-US` release notes automatically based on their device language.
#
# Runs as a best-effort non-blocking step after upload succeeds.

require 'json'
require 'net/http'
require 'uri'
require_relative 'asc_jwt'

def make_jwt(issuer_id, key_id, key_path)
  AppStoreConnectJWT.generate(issuer_id: issuer_id, key_id: key_id, key_path: key_path)
end

def asc_request(method, path, token, body: nil)
  uri = URI("https://api.appstoreconnect.apple.com#{path}")
  klass = { get: Net::HTTP::Get, post: Net::HTTP::Post, patch: Net::HTTP::Patch }[method]
  req = klass.new(uri)
  req['Authorization'] = "Bearer #{token}"
  req['Accept'] = 'application/json'
  if body
    req['Content-Type'] = 'application/json'
    req.body = JSON.generate(body)
  end
  Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
end

key_id = ENV.fetch('APP_STORE_CONNECT_KEY_ID')
issuer_id = ENV.fetch('APP_STORE_CONNECT_ISSUER_ID')
key_path = ENV.fetch('APP_STORE_CONNECT_KEY_PATH')
bundle_id = ENV.fetch('BUNDLE_ID')
marketing_version = ENV.fetch('MARKETING_VERSION')
build_number = ENV.fetch('BUILD_NUMBER')

# TestFlight platform of the build (ASC_PLATFORM=IOS | MAC_OS). One app record carries both
# platforms (universal purchase), and the iOS and macOS jobs may pick the same build number.
ASC_PLATFORMS = %w[IOS MAC_OS].freeze
asc_platform = ENV.fetch('ASC_PLATFORM', 'IOS').strip
asc_platform = 'IOS' if asc_platform.empty?
unless ASC_PLATFORMS.include?(asc_platform)
  warn "Invalid ASC_PLATFORM: #{asc_platform} (expected one of #{ASC_PLATFORMS.join(', ')})"
  exit 1
end

locales = {}
if (zh_file = ENV['RELEASE_NOTES_ZH_FILE']) && File.exist?(zh_file)
  text = File.read(zh_file).strip
  locales['zh-Hans'] = text unless text.empty?
end
if (en_file = ENV['RELEASE_NOTES_EN_FILE']) && File.exist?(en_file)
  text = File.read(en_file).strip
  locales['en-US'] = text unless text.empty?
end

if locales.empty?
  puts 'No localized release notes files found; skipping betaBuildLocalizations sync.'
  exit 0
end

token = make_jwt(issuer_id, key_id, key_path)

apps_res = asc_request(:get, "/v1/apps?filter[bundleId]=#{URI.encode_www_form_component(bundle_id)}", token)
unless apps_res.is_a?(Net::HTTPSuccess)
  puts "::warning::ASC app lookup failed (#{apps_res.code}): #{apps_res.body}"
  exit 0
end
app_id = (JSON.parse(apps_res.body)['data'] || []).first&.dig('id')
exit 0 unless app_id

builds_res = asc_request(
  :get,
  "/v1/builds?filter[app]=#{app_id}&filter[preReleaseVersion.platform]=#{asc_platform}&filter[preReleaseVersion.version]=#{URI.encode_www_form_component(marketing_version)}&filter[version]=#{URI.encode_www_form_component(build_number)}&limit=5",
  token
)
unless builds_res.is_a?(Net::HTTPSuccess)
  puts "::warning::ASC build lookup failed (#{builds_res.code}): #{builds_res.body}"
  exit 0
end
build_id = (JSON.parse(builds_res.body)['data'] || []).first&.dig('id')
unless build_id
  puts "::warning::Build #{marketing_version} (#{build_number}) not yet queryable for localization sync."
  exit 0
end

existing_res = asc_request(:get, "/v1/builds/#{build_id}/betaBuildLocalizations?limit=50", token)
existing_by_locale = {}
if existing_res.is_a?(Net::HTTPSuccess)
  (JSON.parse(existing_res.body)['data'] || []).each do |row|
    loc = row.dig('attributes', 'locale')
    existing_by_locale[loc] = row['id'] if loc
  end
end

locales.each do |locale, text|
  if (loc_id = existing_by_locale[locale])
    res = asc_request(
      :patch,
      "/v1/betaBuildLocalizations/#{loc_id}",
      token,
      body: {
        data: {
          type: 'betaBuildLocalizations',
          id: loc_id,
          attributes: { whatsNew: text }
        }
      }
    )
    if res.is_a?(Net::HTTPSuccess)
      puts "Updated TestFlight localization [#{locale}] for build #{marketing_version} (#{build_number})."
    else
      puts "::warning::Failed updating [#{locale}] localization (#{res.code}): #{res.body}"
    end
  else
    res = asc_request(
      :post,
      '/v1/betaBuildLocalizations',
      token,
      body: {
        data: {
          type: 'betaBuildLocalizations',
          attributes: { locale: locale, whatsNew: text },
          relationships: {
            build: { data: { type: 'builds', id: build_id } }
          }
        }
      }
    )
    if res.is_a?(Net::HTTPSuccess)
      puts "Created TestFlight localization [#{locale}] for build #{marketing_version} (#{build_number})."
    else
      puts "::warning::Failed creating [#{locale}] localization (#{res.code}): #{res.body}"
    end
  end
end
