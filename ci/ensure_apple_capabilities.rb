#!/usr/bin/env ruby
# frozen_string_literal: true

Encoding.default_external = Encoding::UTF_8

# Idempotently provisions Apple Developer Bundle IDs and App ID capabilities via the
# App Store Connect API v1 before `ci/generate_project.rb` and `xcodebuild archive`:
#
# - Main App (`IOS_BUNDLE_ID`, default `io.happyclaw.ios`):
#   * `PUSH_NOTIFICATIONS` when `HAPPYCLAW_APNS=YES`
#   * `ICLOUD` (`ICLOUD_VERSION = XCODE_6`, sufficient for `NSUbiquitousKeyValueStore`
#     without CloudKit containers) when `HAPPYCLAW_ICLOUD_KVS=YES`
#   * `APP_GROUPS` when `HAPPYCLAW_SYSTEM_EXTENSIONS=YES`
# - Live Activity / Widget Extension (`<IOS_BUNDLE_ID>.widgets`):
#   * Registers explicit Bundle ID (`platform: "IOS"`) when `HAPPYCLAW_LIVE_ACTIVITIES=YES`
#     or `HAPPYCLAW_SYSTEM_EXTENSIONS=YES`
#   * Enables `APP_GROUPS` when `HAPPYCLAW_SYSTEM_EXTENSIONS=YES`
# - Share Extension (`<IOS_BUNDLE_ID>.share`):
#   * Registers explicit Bundle ID (`platform: "IOS"`) + `APP_GROUPS` when
#     `HAPPYCLAW_SYSTEM_EXTENSIONS=YES`
# - Watch Companion (`<IOS_BUNDLE_ID>.watchkitapp`):
#   * Registers explicit Bundle ID (`platform: "IOS"`) when `HAPPYCLAW_WATCH_APP=YES`
#
# Note: Apple's `POST /v1/bundleIds` endpoint only accepts `IOS` or `MAC_OS` (passing
# `UNIVERSAL` returns HTTP 409 `ENTITY_ERROR.ATTRIBUTE.TYPE`).

require 'base64'
require 'json'
require 'net/http'
require 'openssl'
require 'tmpdir'
require 'uri'

module AppleCapabilityProvisioner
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

  def build_http_client(token)
    lambda do |method, url_or_path, body = nil|
      uri = url_or_path.start_with?('http') ? URI(url_or_path) : URI("https://api.appstoreconnect.apple.com#{url_or_path}")
      klass = {
        get: Net::HTTP::Get,
        post: Net::HTTP::Post
      }.fetch(method)
      req = klass.new(uri)
      req['Authorization'] = "Bearer #{token}"
      req['Accept'] = 'application/json'
      if body
        req['Content-Type'] = 'application/json'
        req.body = JSON.generate(body)
      end
      res = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
      parsed = begin
        res.body && !res.body.empty? ? JSON.parse(res.body) : {}
      rescue JSON::ParserError
        { 'raw' => res.body.to_s }
      end
      { status: res.code.to_i, body: parsed, raw_body: res.body.to_s }
    end
  end

  def sanitize_bundle_name(name)
    cleaned = name.to_s.gsub(/[^A-Za-z0-9 ]/, ' ').squeeze(' ').strip
    cleaned.empty? ? 'HappyClaw App' : cleaned
  end

  def find_exact_bundle_id(identifier, request:)
    next_url = "/v1/bundleIds?filter[identifier]=#{URI.encode_www_form_component(identifier)}&limit=50"
    while next_url
      res = request.call(:get, next_url, nil)
      unless (200..299).cover?(res[:status])
        raise "GET #{next_url} failed (#{res[:status]}): #{res[:raw_body]}"
      end
      items = res.dig(:body, 'data') || []
      exact = items.find { |item| item.dig('attributes', 'identifier') == identifier }
      return exact if exact

      next_url = res.dig(:body, 'links', 'next')
    end
    nil
  end

  def ensure_bundle_id(identifier, name:, platform: 'IOS', request:, log: $stdout)
    existing = find_exact_bundle_id(identifier, request: request)
    if existing
      log.puts "Found registered Bundle ID #{identifier} (id=#{existing['id']})"
      return existing
    end

    payload = {
      'data' => {
        'type' => 'bundleIds',
        'attributes' => {
          'identifier' => identifier,
          'name' => sanitize_bundle_name(name),
          'platform' => platform
        }
      }
    }
    res = request.call(:post, '/v1/bundleIds', payload)
    if (200..299).cover?(res[:status])
      created = res.dig(:body, 'data')
      log.puts "Registered new Bundle ID #{identifier} (id=#{created['id']}, platform=#{platform})"
      return created
    end

    if res[:status] == 409
      rechecked = find_exact_bundle_id(identifier, request: request)
      return rechecked if rechecked
    end

    raise "POST /v1/bundleIds for #{identifier} failed (#{res[:status]}): #{res[:raw_body]}"
  end

  def list_capabilities(bundle_resource_id, request:)
    path = "/v1/bundleIds/#{URI.encode_www_form_component(bundle_resource_id)}/bundleIdCapabilities"
    res = request.call(:get, path, nil)
    unless (200..299).cover?(res[:status])
      raise "GET #{path} failed (#{res[:status]}): #{res[:raw_body]}"
    end
    (res.dig(:body, 'data') || []).map { |item| item.dig('attributes', 'capabilityType').to_s }.reject(&:empty?)
  end

  def capability_payload(bundle_resource_id, capability_type)
    attributes = { 'capabilityType' => capability_type }
    if capability_type == 'ICLOUD'
      attributes['settings'] = [
        {
          'key' => 'ICLOUD_VERSION',
          'options' => [
            { 'key' => 'XCODE_6', 'enabled' => true }
          ]
        }
      ]
    end
    {
      'data' => {
        'type' => 'bundleIdCapabilities',
        'attributes' => attributes,
        'relationships' => {
          'bundleId' => {
            'data' => {
              'type' => 'bundleIds',
              'id' => bundle_resource_id
            }
          }
        }
      }
    }
  end

  def ensure_capability(bundle_resource_id, identifier:, capability_type:, existing_types:, request:, log: $stdout)
    if existing_types.include?(capability_type)
      log.puts "Capability #{capability_type} already enabled on #{identifier}"
      return :already_enabled
    end

    payload = capability_payload(bundle_resource_id, capability_type)
    res = request.call(:post, '/v1/bundleIdCapabilities', payload)
    if (200..299).cover?(res[:status])
      log.puts "Enabled capability #{capability_type} on #{identifier}"
      existing_types << capability_type unless existing_types.include?(capability_type)
      return :enabled
    end

    # Recheck actual capabilities on HTTP 409: only treat 409 as idempotent success when
    # `list_capabilities` confirms `capability_type` is genuinely present on the Bundle ID.
    if res[:status] == 409 && list_capabilities(bundle_resource_id, request: request).include?(capability_type)
      log.puts "Capability #{capability_type} confirmed enabled on #{identifier}"
      existing_types << capability_type unless existing_types.include?(capability_type)
      return :already_enabled
    end

    raise "POST /v1/bundleIdCapabilities (#{capability_type} on #{identifier}) failed (#{res[:status]}): #{res[:raw_body]}"
  end

  def reconcile(env:, request:, log: $stdout)
    bundle_id = env.fetch('BUNDLE_ID', env.fetch('IOS_BUNDLE_ID', 'io.happyclaw.ios')).strip
    bundle_id = 'io.happyclaw.ios' if bundle_id.empty?

    resolved = {
      'HAPPYCLAW_APNS' => env['HAPPYCLAW_APNS'] == 'YES' ? 'YES' : 'NO',
      'HAPPYCLAW_ICLOUD_KVS' => env['HAPPYCLAW_ICLOUD_KVS'] == 'YES' ? 'YES' : 'NO',
      'HAPPYCLAW_LIVE_ACTIVITIES' => env['HAPPYCLAW_LIVE_ACTIVITIES'] == 'YES' ? 'YES' : 'NO',
      'HAPPYCLAW_SYSTEM_EXTENSIONS' => env['HAPPYCLAW_SYSTEM_EXTENSIONS'] == 'YES' ? 'YES' : '',
      'HAPPYCLAW_WATCH_APP' => env['HAPPYCLAW_WATCH_APP'] == 'YES' ? 'YES' : ''
    }

    strict_apns = env['STRICT_APNS'] == '1'
    strict_icloud = env['STRICT_ICLOUD_KVS'] == '1'
    strict_live = env['STRICT_LIVE_ACTIVITIES'] == '1'

    # Main App Bundle ID lookup/registration and initial capability listing intentionally fail fast:
    # if the ASC API key cannot read or register the primary App ID, signed archive cannot proceed.
    # Only optional per-capability mutations below downgrade to NO in non-strict mode.
    main_bundle = ensure_bundle_id(bundle_id, name: 'HappyClaw', platform: 'IOS', request: request, log: log)
    main_caps = list_capabilities(main_bundle.fetch('id'), request: request)

    if resolved['HAPPYCLAW_APNS'] == 'YES'
      begin
        ensure_capability(
          main_bundle.fetch('id'),
          identifier: bundle_id,
          capability_type: 'PUSH_NOTIFICATIONS',
          existing_types: main_caps,
          request: request,
          log: log
        )
      rescue StandardError => e
        raise if strict_apns

        log.puts "::warning::Downgrading HAPPYCLAW_APNS=NO because Push Notifications could not be provisioned automatically: #{e.message}"
        resolved['HAPPYCLAW_APNS'] = 'NO'
      end
    end

    if resolved['HAPPYCLAW_ICLOUD_KVS'] == 'YES'
      begin
        ensure_capability(
          main_bundle.fetch('id'),
          identifier: bundle_id,
          capability_type: 'ICLOUD',
          existing_types: main_caps,
          request: request,
          log: log
        )
      rescue StandardError => e
        raise if strict_icloud

        log.puts "::warning::Downgrading HAPPYCLAW_ICLOUD_KVS=NO because iCloud capability could not be provisioned automatically: #{e.message}"
        resolved['HAPPYCLAW_ICLOUD_KVS'] = 'NO'
      end
    end

    if resolved['HAPPYCLAW_SYSTEM_EXTENSIONS'] == 'YES'
      ensure_capability(
        main_bundle.fetch('id'),
        identifier: bundle_id,
        capability_type: 'APP_GROUPS',
        existing_types: main_caps,
        request: request,
        log: log
      )
      widgets_id = "#{bundle_id}.widgets"
      widgets_bundle = ensure_bundle_id(widgets_id, name: 'HappyClaw Widgets', platform: 'IOS', request: request, log: log)
      widgets_caps = list_capabilities(widgets_bundle.fetch('id'), request: request)
      ensure_capability(
        widgets_bundle.fetch('id'),
        identifier: widgets_id,
        capability_type: 'APP_GROUPS',
        existing_types: widgets_caps,
        request: request,
        log: log
      )

      share_id = "#{bundle_id}.share"
      share_bundle = ensure_bundle_id(share_id, name: 'HappyClaw Share', platform: 'IOS', request: request, log: log)
      share_caps = list_capabilities(share_bundle.fetch('id'), request: request)
      ensure_capability(
        share_bundle.fetch('id'),
        identifier: share_id,
        capability_type: 'APP_GROUPS',
        existing_types: share_caps,
        request: request,
        log: log
      )
      resolved['HAPPYCLAW_LIVE_ACTIVITIES'] = 'YES'
    elsif resolved['HAPPYCLAW_LIVE_ACTIVITIES'] == 'YES'
      begin
        ensure_bundle_id("#{bundle_id}.widgets", name: 'HappyClaw Widgets', platform: 'IOS', request: request, log: log)
      rescue StandardError => e
        raise if strict_live

        log.puts "::warning::Downgrading HAPPYCLAW_LIVE_ACTIVITIES=NO because Widgets Bundle ID could not be registered automatically: #{e.message}"
        resolved['HAPPYCLAW_LIVE_ACTIVITIES'] = 'NO'
      end
    end

    if resolved['HAPPYCLAW_WATCH_APP'] == 'YES'
      ensure_bundle_id("#{bundle_id}.watchkitapp", name: 'HappyClaw Watch', platform: 'IOS', request: request, log: log)
    end

    resolved
  end

  def write_github_env(path, resolved)
    File.open(path, 'a') do |f|
      resolved.each do |key, value|
        f.puts("#{key}=#{value}")
      end
    end
  end

  def run_self_test!
    require 'stringio'

    calls = []
    bundles = {
      'io.happyclaw.ios.other' => { 'id' => 'bid-other', 'attributes' => { 'identifier' => 'io.happyclaw.ios.other' } },
      'io.happyclaw.ios' => { 'id' => 'bid-main', 'attributes' => { 'identifier' => 'io.happyclaw.ios' } }
    }
    caps_by_bundle = { 'bid-main' => [] }

    mock_request = lambda do |method, path, body|
      calls << [method, path, body]
      if method == :get && path.start_with?('/v1/bundleIds?')
        { status: 200, body: { 'data' => bundles.values }, raw_body: '' }
      elsif method == :post && path == '/v1/bundleIds'
        ident = body.dig('data', 'attributes', 'identifier')
        plat = body.dig('data', 'attributes', 'platform')
        raise "Expected IOS platform, got #{plat}" unless plat == 'IOS'
        created = { 'id' => "bid-#{ident}", 'attributes' => { 'identifier' => ident } }
        bundles[ident] = created
        caps_by_bundle[created['id']] = []
        { status: 201, body: { 'data' => created }, raw_body: '' }
      elsif method == :get && path =~ %r{\A/v1/bundleIds/([^/]+)/bundleIdCapabilities\z}
        bid = URI.decode_www_form_component(Regexp.last_match(1))
        data = (caps_by_bundle[bid] || []).map { |c| { 'attributes' => { 'capabilityType' => c } } }
        { status: 200, body: { 'data' => data }, raw_body: '' }
      elsif method == :post && path == '/v1/bundleIdCapabilities'
        bid = body.dig('data', 'relationships', 'bundleId', 'data', 'id')
        cap = body.dig('data', 'attributes', 'capabilityType')
        if cap == 'ICLOUD'
          opt = body.dig('data', 'attributes', 'settings', 0, 'options', 0, 'key')
          raise "Expected XCODE_6 for ICLOUD, got #{opt.inspect}" unless opt == 'XCODE_6'
        end
        caps_by_bundle[bid] << cap
        { status: 201, body: { 'data' => { 'id' => "cap-#{cap}" } }, raw_body: '' }
      else
        raise "Unexpected request: #{method} #{path}"
      end
    end

    log = StringIO.new
    resolved = reconcile(
      env: {
        'BUNDLE_ID' => 'io.happyclaw.ios',
        'HAPPYCLAW_APNS' => 'YES',
        'HAPPYCLAW_ICLOUD_KVS' => 'YES',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES'
      },
      request: mock_request,
      log: log
    )
    raise "Unexpected resolved flags: #{resolved.inspect}" unless resolved['HAPPYCLAW_APNS'] == 'YES' &&
      resolved['HAPPYCLAW_ICLOUD_KVS'] == 'YES' &&
      resolved['HAPPYCLAW_LIVE_ACTIVITIES'] == 'YES'
    raise 'Expected widgets bundle ID to be registered' unless bundles.key?('io.happyclaw.ios.widgets')
    raise "Expected main caps PUSH_NOTIFICATIONS & ICLOUD, got #{caps_by_bundle['bid-main'].inspect}" unless caps_by_bundle['bid-main'].sort == %w[ICLOUD PUSH_NOTIFICATIONS]

    # Second run must be idempotent (0 new POSTs)
    post_count_before = calls.count { |m, _, _| m == :post }
    reconcile(
      env: {
        'BUNDLE_ID' => 'io.happyclaw.ios',
        'HAPPYCLAW_APNS' => 'YES',
        'HAPPYCLAW_ICLOUD_KVS' => 'YES',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES'
      },
      request: mock_request,
      log: log
    )
    post_count_after = calls.count { |m, _, _| m == :post }
    raise 'Expected second reconcile run to make 0 POST calls' unless post_count_before == post_count_after

    # Graceful fallback when non-strict capability provisioning fails with 403
    failing_icloud = lambda do |method, path, body|
      if method == :post && path == '/v1/bundleIdCapabilities' && body.dig('data', 'attributes', 'capabilityType') == 'ICLOUD'
        { status: 403, body: {}, raw_body: 'FORBIDDEN' }
      else
        mock_request.call(method, path, body)
      end
    end
    caps_by_bundle['bid-main'] = ['PUSH_NOTIFICATIONS']
    downgraded = reconcile(
      env: {
        'BUNDLE_ID' => 'io.happyclaw.ios',
        'HAPPYCLAW_APNS' => 'YES',
        'HAPPYCLAW_ICLOUD_KVS' => 'YES',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES',
        'STRICT_ICLOUD_KVS' => '0'
      },
      request: failing_icloud,
      log: log
    )
    raise "Expected HAPPYCLAW_ICLOUD_KVS downgrade to NO, got #{downgraded.inspect}" unless downgraded['HAPPYCLAW_ICLOUD_KVS'] == 'NO' && downgraded['HAPPYCLAW_APNS'] == 'YES'

    # HTTP 409 whose error message mentions "enabled" (e.g. "cannot be enabled for this bundle")
    # must NOT falsely succeed when list_capabilities shows the capability is still absent.
    conflict_not_enabled = lambda do |method, path, body|
      if method == :post && path == '/v1/bundleIdCapabilities' && body.dig('data', 'attributes', 'capabilityType') == 'ICLOUD'
        {
          status: 409,
          body: { 'errors' => [{ 'detail' => 'This capability cannot be enabled for this bundle' }] },
          raw_body: '{"errors":[{"detail":"This capability cannot be enabled for this bundle"}]}'
        }
      else
        mock_request.call(method, path, body)
      end
    end
    caps_by_bundle['bid-main'] = ['PUSH_NOTIFICATIONS']
    downgraded_on_409 = reconcile(
      env: {
        'BUNDLE_ID' => 'io.happyclaw.ios',
        'HAPPYCLAW_APNS' => 'YES',
        'HAPPYCLAW_ICLOUD_KVS' => 'YES',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES'
      },
      request: conflict_not_enabled,
      log: log
    )
    raise "Expected 409 non-enabled conflict to downgrade HAPPYCLAW_ICLOUD_KVS=NO, got #{downgraded_on_409.inspect}" unless downgraded_on_409['HAPPYCLAW_ICLOUD_KVS'] == 'NO'

    # HTTP 409 race where capability actually appeared on recheck must succeed
    initial_get = true
    race_enabled_409 = lambda do |method, path, body|
      if method == :get && path == '/v1/bundleIds/bid-main/bundleIdCapabilities'
        if initial_get
          initial_get = false
          { status: 200, body: { 'data' => [{ 'attributes' => { 'capabilityType' => 'PUSH_NOTIFICATIONS' } }] }, raw_body: '' }
        else
          { status: 200, body: { 'data' => [{ 'attributes' => { 'capabilityType' => 'PUSH_NOTIFICATIONS' } }, { 'attributes' => { 'capabilityType' => 'ICLOUD' } }] }, raw_body: '' }
        end
      elsif method == :post && path == '/v1/bundleIdCapabilities' && body.dig('data', 'attributes', 'capabilityType') == 'ICLOUD'
        { status: 409, body: {}, raw_body: '{"errors":[{"code":"ENTITY_ERROR.RELATIONSHIP.INVALID"}]}' }
      else
        mock_request.call(method, path, body)
      end
    end
    recovered_on_409 = reconcile(
      env: {
        'BUNDLE_ID' => 'io.happyclaw.ios',
        'HAPPYCLAW_APNS' => 'YES',
        'HAPPYCLAW_ICLOUD_KVS' => 'YES',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES'
      },
      request: race_enabled_409,
      log: log
    )
    raise "Expected 409 race confirmed via GET to keep HAPPYCLAW_ICLOUD_KVS=YES, got #{recovered_on_409.inspect}" unless recovered_on_409['HAPPYCLAW_ICLOUD_KVS'] == 'YES'

    # Strict mode raises instead of downgrading
    strict_raised = false
    begin
      reconcile(
        env: {
          'BUNDLE_ID' => 'io.happyclaw.ios',
          'HAPPYCLAW_ICLOUD_KVS' => 'YES',
          'STRICT_ICLOUD_KVS' => '1'
        },
        request: conflict_not_enabled,
        log: log
      )
    rescue StandardError
      strict_raised = true
    end
    raise 'Expected STRICT_ICLOUD_KVS=1 to raise on provisioning error' unless strict_raised

    Dir.mktmpdir('hc-cap-env-') do |dir|
      env_file = File.join(dir, 'github_env')
      write_github_env(env_file, downgraded)
      written = File.read(env_file)
      raise 'Missing HAPPYCLAW_ICLOUD_KVS=NO in github_env' unless written.include?("HAPPYCLAW_ICLOUD_KVS=NO\n")
      raise 'Missing HAPPYCLAW_APNS=YES in github_env' unless written.include?("HAPPYCLAW_APNS=YES\n")
    end

    puts 'ci/ensure_apple_capabilities.rb self-test passed.'
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.include?('--self-test')
    AppleCapabilityProvisioner.run_self_test!
    exit 0
  end

  key_id = ENV.fetch('APP_STORE_CONNECT_KEY_ID')
  issuer_id = ENV.fetch('APP_STORE_CONNECT_ISSUER_ID')
  key_path = ENV.fetch('APP_STORE_CONNECT_KEY_PATH')
  raise "ASC key file not found at #{key_path}" unless File.exist?(key_path)

  token = AppleCapabilityProvisioner.make_jwt(issuer_id, key_id, key_path)
  resolved = AppleCapabilityProvisioner.reconcile(
    env: ENV,
    request: AppleCapabilityProvisioner.build_http_client(token)
  )

  if ARGV.include?('--github-env') && ENV['GITHUB_ENV'] && !ENV['GITHUB_ENV'].empty?
    AppleCapabilityProvisioner.write_github_env(ENV['GITHUB_ENV'], resolved)
  end
end
