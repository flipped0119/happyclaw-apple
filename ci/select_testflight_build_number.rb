#!/usr/bin/env ruby
# frozen_string_literal: true

# Resolves the optimal (MARKETING_VERSION, CFBundleVersion) pair against App Store Connect:
# 1. Checks whether the requested MARKETING_VERSION train is already closed by an approved
#    App Store release. When AUTO_ADVANCE_CLOSED_TRAIN=1 (default on `push` to main),
#    automatically bumps the PATCH component (e.g. 0.3.0 -> 0.3.1) until an open train is found
#    so continuous TestFlight builds from main never break after an App Store release.
# 2. Selects a globally monotonic integer CFBundleVersion across ALL versions of the app
#    (max(asc_max_build, floor_build) + 1), avoiding build number resets across version bumps
#    and staying compatible with iOS, iPadOS, macOS, and crash symbolication.
#
# Output:
#   Default: prints "<BUILD_NUMBER>" for backward compatibility.
#   With --github-env: appends MARKETING_VERSION=... and BUILD_NUMBER=... to $GITHUB_ENV.

require 'json'
require 'net/http'
require 'uri'
require_relative 'asc_jwt'

def make_jwt(issuer_id, key_id, key_path)
  AppStoreConnectJWT.generate(issuer_id: issuer_id, key_id: key_id, key_path: key_path)
end

def asc_get(path_or_url, token)
  uri = path_or_url.start_with?('https://') ? URI(path_or_url) : URI("https://api.appstoreconnect.apple.com#{path_or_url}")
  unless uri.scheme == 'https' && uri.hostname == 'api.appstoreconnect.apple.com'
    warn "Refusing unexpected ASC API URL: #{path_or_url}"
    exit 1
  end
  req = Net::HTTP::Get.new(uri)
  req['Authorization'] = "Bearer #{token}"
  req['Accept'] = 'application/json'
  res = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
  unless res.is_a?(Net::HTTPSuccess)
    warn "ASC API GET #{uri} failed (#{res.code}): #{res.body}"
    exit 1
  end
  JSON.parse(res.body)
end

def bump_patch(version)
  parts = version.split('.').map(&:to_i)
  parts << 0 while parts.length < 3
  parts[2] += 1
  parts.join('.')
end

def maximum_build_number(first_url, fetch:)
  maximum = 0
  next_url = first_url
  while next_url
    page = fetch.call(next_url)
    versions = (page['data'] || []).map { |b| b.dig('attributes', 'version').to_s }
    page_max = versions.select { |v| v.match?(/\A[0-9]+\z/) }.map(&:to_i).max || 0
    maximum = [maximum, page_max].max
    next_url = page.dig('links', 'next')
  end
  maximum
end

if $PROGRAM_NAME == __FILE__
write_github_env = ARGV.include?('--github-env')
marketing_version = ENV.fetch('MARKETING_VERSION').strip
requested = ENV['REQUESTED_BUILD_NUMBER'].to_s.strip

if !requested.empty?
  unless requested.match?(/\A[0-9]+\z/)
    warn "Invalid REQUESTED_BUILD_NUMBER: #{requested}"
    exit 1
  end
  if write_github_env && ENV['GITHUB_ENV']
    File.open(ENV['GITHUB_ENV'], 'a') do |f|
      f.puts "MARKETING_VERSION=#{marketing_version}"
      f.puts "BUILD_NUMBER=#{requested}"
    end
  end
  puts requested
  exit 0
end

key_id = ENV.fetch('APP_STORE_CONNECT_KEY_ID')
issuer_id = ENV.fetch('APP_STORE_CONNECT_ISSUER_ID')
key_path = ENV.fetch('APP_STORE_CONNECT_KEY_PATH')
bundle_id = ENV.fetch('BUNDLE_ID')
auto_advance = ENV['AUTO_ADVANCE_CLOSED_TRAIN'] == '1'
enforce_open = ENV['ENFORCE_OPEN_TRAIN'] == '1'
floor_build = ENV['MIN_BUILD_NUMBER'].to_s.strip.match?(/\A[0-9]+\z/) ? ENV['MIN_BUILD_NUMBER'].to_i : 0

# App Store version train to check (ASC_PLATFORM=IOS | MAC_OS). One app record carries both
# platforms (universal purchase), each platform has its own version trains.
ASC_PLATFORMS = %w[IOS MAC_OS].freeze
asc_platform = ENV.fetch('ASC_PLATFORM', 'IOS').strip
asc_platform = 'IOS' if asc_platform.empty?
unless ASC_PLATFORMS.include?(asc_platform)
  warn "Invalid ASC_PLATFORM: #{asc_platform} (expected one of #{ASC_PLATFORMS.join(', ')})"
  exit 1
end

token = make_jwt(issuer_id, key_id, key_path)

apps = asc_get("/v1/apps?filter[bundleId]=#{URI.encode_www_form_component(bundle_id)}", token)
app = (apps['data'] || []).first
unless app
  warn "No App Store Connect app found for bundleId=#{bundle_id}"
  exit 1
end
app_id = app['id']

closed_states = %w[READY_FOR_SALE PENDING_DEVELOPER_RELEASE PROCESSING_FOR_APP_STORE]
if enforce_open || auto_advance
  10.times do
    versions = asc_get(
      "/v1/apps/#{app_id}/appStoreVersions?filter[platform]=#{asc_platform}&filter[versionString]=#{URI.encode_www_form_component(marketing_version)}",
      token
    )
    closed = (versions['data'] || []).find { |v| closed_states.include?(v.dig('attributes', 'appStoreState')) }
    break unless closed

    if auto_advance
      next_ver = bump_patch(marketing_version)
      warn "Version train #{marketing_version} is closed (#{closed.dig('attributes', 'appStoreState')}); auto-advancing to #{next_ver}"
      marketing_version = next_ver
    else
      warn "Version train #{marketing_version} is already closed (#{closed.dig('attributes', 'appStoreState')}). Bump MARKETING_VERSION first."
      exit 1
    end
  end
end

# Query builds across ALL versions of the app so CFBundleVersion is globally monotonic.
asc_max = maximum_build_number("/v1/builds?filter[app]=#{app_id}&limit=200", fetch: ->(url) { asc_get(url, token) })

next_build = [asc_max, floor_build].max + 1

if write_github_env && ENV['GITHUB_ENV']
  File.open(ENV['GITHUB_ENV'], 'a') do |f|
    f.puts "MARKETING_VERSION=#{marketing_version}"
    f.puts "BUILD_NUMBER=#{next_build}"
  end
end

puts next_build

end
