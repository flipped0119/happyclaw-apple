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

require 'json'
require 'net/http'
require 'rbconfig'
require 'socket'
require 'time'
require 'tmpdir'
require 'uri'
require_relative 'asc_jwt'

module AppleCapabilityProvisioner
  ASC_HOST = 'api.appstoreconnect.apple.com'
  RETRYABLE_STATUSES = [429, 500, 502, 503, 504].freeze
  RETRYABLE_ERRORS = [
    Net::OpenTimeout,
    Net::ReadTimeout,
    Errno::ECONNRESET,
    Errno::ETIMEDOUT,
    EOFError,
    SocketError
  ].freeze

  module_function

  def make_jwt(issuer_id, key_id, key_path)
    AppStoreConnectJWT.generate(issuer_id: issuer_id, key_id: key_id, key_path: key_path)
  end

  def resolve_asc_uri(url_or_path)
    uri = if url_or_path.start_with?('http://', 'https://')
            URI(url_or_path)
          else
            URI("https://#{ASC_HOST}#{url_or_path}")
          end
    unless uri.scheme == 'https' && uri.hostname == ASC_HOST
      raise "Refusing non-App-Store-Connect URL: #{url_or_path}"
    end

    uri
  end

  def parse_retry_after(header_value, now:)
    raw = header_value.to_s.strip
    return nil if raw.empty?
    return raw.to_f if raw.match?(/\A\d+(\.\d+)?\z/)

    [Time.httpdate(raw) - now, 0.0].max
  rescue ArgumentError
    nil
  end

  def build_http_client(
    token,
    open_timeout: 15,
    read_timeout: 30,
    max_attempts: 4,
    base_delay: 1.0,
    max_retry_delay: 15.0,
    sleep_fn: ->(seconds) { Kernel.sleep(seconds) },
    now_fn: -> { Time.now },
    transport: nil,
    log: $stderr
  )
    http_transport = transport || lambda do |uri, req|
      Net::HTTP.start(
        uri.hostname,
        uri.port,
        use_ssl: true,
        open_timeout: open_timeout,
        read_timeout: read_timeout
      ) { |http| http.request(req) }
    end

    lambda do |method, url_or_path, body = nil|
      uri = resolve_asc_uri(url_or_path)
      klass = {
        get: Net::HTTP::Get,
        post: Net::HTTP::Post
      }.fetch(method)

      attempt = 0
      loop do
        attempt += 1
        req = klass.new(uri)
        req['Authorization'] = "Bearer #{token}"
        req['Accept'] = 'application/json'
        if body
          req['Content-Type'] = 'application/json'
          req.body = JSON.generate(body)
        end

        begin
          res = http_transport.call(uri, req)
        rescue *RETRYABLE_ERRORS => e
          raise if attempt >= max_attempts

          delay = [base_delay * (2**(attempt - 1)), max_retry_delay].min
          log&.puts("Transient ASC network error on #{method.upcase} #{uri.path} (#{e.class}: #{e.message}); retrying in #{delay}s (#{attempt}/#{max_attempts})")
          sleep_fn.call(delay)
          next
        end

        status = res.code.to_i
        if RETRYABLE_STATUSES.include?(status) && attempt < max_attempts
          parsed_retry = parse_retry_after(res['Retry-After'], now: now_fn.call)
          delay = if parsed_retry
                    [parsed_retry, max_retry_delay].min
                  else
                    [base_delay * (2**(attempt - 1)), max_retry_delay].min
                  end
          log&.puts("ASC #{method.upcase} #{uri.path} returned HTTP #{status}; retrying in #{delay}s (#{attempt}/#{max_attempts})")
          sleep_fn.call(delay)
          next
        end

        raw = res.body.to_s
        parsed = begin
          !raw.empty? ? JSON.parse(raw) : {}
        rescue JSON::ParserError
          { 'raw' => raw }
        end
        return { status: status, body: parsed, raw_body: raw }
      end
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
    # This relationship endpoint rejects `limit` (400 PARAMETER_ERROR.ILLEGAL); follow
    # `links.next` only, in case Apple ever pages it.
    next_url = "/v1/bundleIds/#{URI.encode_www_form_component(bundle_resource_id)}/bundleIdCapabilities"
    capabilities = []
    while next_url
      res = request.call(:get, next_url, nil)
      unless (200..299).cover?(res[:status])
        raise "GET #{next_url} failed (#{res[:status]}): #{res[:raw_body]}"
      end
      (res.dig(:body, 'data') || []).each do |item|
        cap = item.dig('attributes', 'capabilityType').to_s
        capabilities << cap unless cap.empty? || capabilities.include?(cap)
      end
      next_url = res.dig(:body, 'links', 'next')
    end
    capabilities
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

  def requested_flags_from_env(env)
    {
      'HAPPYCLAW_APNS' => env['HAPPYCLAW_APNS'] == 'YES' ? 'YES' : 'NO',
      'HAPPYCLAW_ICLOUD_KVS' => env['HAPPYCLAW_ICLOUD_KVS'] == 'YES' ? 'YES' : 'NO',
      'HAPPYCLAW_LIVE_ACTIVITIES' => env['HAPPYCLAW_LIVE_ACTIVITIES'] == 'YES' ? 'YES' : 'NO',
      'HAPPYCLAW_SYSTEM_EXTENSIONS' => env['HAPPYCLAW_SYSTEM_EXTENSIONS'] == 'YES' ? 'YES' : '',
      'HAPPYCLAW_WATCH_APP' => env['HAPPYCLAW_WATCH_APP'] == 'YES' ? 'YES' : ''
    }
  end

  def reconcile(env:, request:, log: $stdout, downgrades: nil)
    bundle_id = env.fetch('BUNDLE_ID', env.fetch('IOS_BUNDLE_ID', 'io.happyclaw.ios')).strip
    bundle_id = 'io.happyclaw.ios' if bundle_id.empty?

    resolved = requested_flags_from_env(env)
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
        downgrades << { key: 'HAPPYCLAW_APNS', capability: 'PUSH_NOTIFICATIONS', reason: e.message } if downgrades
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
        downgrades << { key: 'HAPPYCLAW_ICLOUD_KVS', capability: 'ICLOUD (XCODE_6)', reason: e.message } if downgrades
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
        downgrades << { key: 'HAPPYCLAW_LIVE_ACTIVITIES', capability: "#{bundle_id}.widgets", reason: e.message } if downgrades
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

  def write_step_summary(path, requested:, resolved:, downgrades:)
    lines = []
    lines << '### Apple Signing Capabilities'
    lines << ''
    lines << '| Flag | Requested | Resolved |'
    lines << '| --- | --- | --- |'
    resolved.each do |key, final_val|
      req_val = requested[key].to_s.empty? ? '(off)' : requested[key]
      fin_val = final_val.to_s.empty? ? '(off)' : final_val
      lines << "| `#{key}` | `#{req_val}` | `#{fin_val}` |"
    end
    unless downgrades.empty?
      lines << ''
      lines << '#### ⚠️ Non-Strict Capability Downgrades'
      downgrades.each do |entry|
        lines << "- **`#{entry[:key]}`** (`#{entry[:capability]}`) downgraded to `NO`: #{entry[:reason]}"
      end
    end
    lines << ''
    File.open(path, 'a') { |f| f.write(lines.join("\n")) }
  end

  def run_cli(argv:, env:, request_factory: nil, log: $stdout)
    if argv.include?('--self-test')
      run_self_test!
      return 0
    end

    key_id = env.fetch('APP_STORE_CONNECT_KEY_ID')
    issuer_id = env.fetch('APP_STORE_CONNECT_ISSUER_ID')
    key_path = env.fetch('APP_STORE_CONNECT_KEY_PATH')
    raise "ASC key file not found at #{key_path}" unless File.exist?(key_path)

    token = make_jwt(issuer_id, key_id, key_path)
    request = request_factory ? request_factory.call(token) : build_http_client(token)
    requested = requested_flags_from_env(env)
    downgrades = []
    resolved = reconcile(env: env, request: request, log: log, downgrades: downgrades)

    if argv.include?('--github-env') && env['GITHUB_ENV'] && !env['GITHUB_ENV'].empty?
      write_github_env(env['GITHUB_ENV'], resolved)
    end
    if env['GITHUB_STEP_SUMMARY'] && !env['GITHUB_STEP_SUMMARY'].empty?
      write_step_summary(env['GITHUB_STEP_SUMMARY'], requested: requested, resolved: resolved, downgrades: downgrades)
    end
    0
  end

  def assert_env_file_matches!(env_file, expected_hash)
    parsed = File.readlines(env_file, chomp: true).each_with_object({}) do |line, acc|
      next if line.empty?

      k, v = line.split('=', 2)
      acc[k] = v.to_s
    end
    raise "Expected GITHUB_ENV #{expected_hash.inspect}, got #{parsed.inspect}" unless parsed == expected_hash
  end

  def run_self_test!
    require 'stringio'

    AppStoreConnectJWT.run_self_test!

    # 1. HTTP client unit tests: retries (429 numeric + HTTP-date Retry-After, 503, ReadTimeout), non-retry 403, and host allowlist
    sleeps = []
    fixed_now = Time.utc(2026, 12, 7, 0, 0, 0)
    fake_resp = Struct.new(:code, :body, :headers) do
      def [](header)
        headers && headers[header]
      end
    end
    seq = [
      fake_resp.new('429', '{"errors":[{"code":"RATE_LIMIT"}]}', { 'Retry-After' => '0.25' }),
      fake_resp.new('429', '{"errors":[{"code":"RATE_LIMIT"}]}', { 'Retry-After' => (fixed_now + 3).httpdate }),
      :timeout,
      fake_resp.new('200', '{"data":[{"id":"ok"}]}', {})
    ]
    seen_headers = []
    retry_client = build_http_client(
      'tok-test',
      base_delay: 0.5,
      max_attempts: 4,
      sleep_fn: ->(d) { sleeps << d },
      now_fn: -> { fixed_now },
      log: StringIO.new,
      transport: lambda do |_uri, req|
        seen_headers << req['Authorization']
        item = seq.shift
        raise Net::ReadTimeout, 'simulated read timeout' if item == :timeout

        item
      end
    )
    ok_res = retry_client.call(:get, '/v1/bundleIds?limit=1', nil)
    raise "Expected 200 after retries, got #{ok_res.inspect}" unless ok_res[:status] == 200 && ok_res.dig(:body, 'data', 0, 'id') == 'ok'
    raise "Expected sleep sequence [0.25, 3.0, 2.0], got #{sleeps.inspect}" unless sleeps == [0.25, 3.0, 2.0]
    raise 'Expected Bearer header on every attempt' unless seen_headers.all? { |h| h == 'Bearer tok-test' }

    # Non-retryable 403 must return immediately without sleeping
    forbidden_attempts = 0
    no_retry_client = build_http_client(
      'tok-test',
      sleep_fn: ->(_d) { raise 'Must not sleep on 403' },
      log: StringIO.new,
      transport: lambda do |_uri, _req|
        forbidden_attempts += 1
        fake_resp.new('403', '{"errors":[{"code":"FORBIDDEN"}]}', {})
      end
    )
    res_403 = no_retry_client.call(:post, '/v1/bundleIdCapabilities', { 'data' => {} })
    raise 'Expected single attempt on 403' unless forbidden_attempts == 1 && res_403[:status] == 403

    # Off-origin URL must be rejected before sending Bearer token
    off_origin_rejected = false
    begin
      no_retry_client.call(:get, 'https://evil.example.com/v1/bundleIds', nil)
    rescue StandardError => e
      off_origin_rejected = e.message.include?('Refusing non-App-Store-Connect URL')
    end
    raise 'Expected off-origin URL to be rejected' unless off_origin_rejected

    # 2. Pagination test across relative & absolute `links.next` URLs with prefix decoys
    paged_seen = []
    paged_request = lambda do |method, url, _body|
      paged_seen << [method, url]
      case url
      when '/v1/bundleIds?filter[identifier]=io.happyclaw.ios&limit=50'
        {
          status: 200,
          body: {
            'data' => [
              { 'id' => 'bid-beta', 'attributes' => { 'identifier' => 'io.happyclaw.ios.beta' } },
              { 'id' => 'bid-widgets', 'attributes' => { 'identifier' => 'io.happyclaw.ios.widgets' } }
            ],
            'links' => { 'next' => 'https://api.appstoreconnect.apple.com/v1/bundleIds?cursor=page2' }
          },
          raw_body: ''
        }
      when 'https://api.appstoreconnect.apple.com/v1/bundleIds?cursor=page2'
        {
          status: 200,
          body: {
            'data' => [{ 'id' => 'bid-share', 'attributes' => { 'identifier' => 'io.happyclaw.ios.share' } }],
            'links' => { 'next' => '/v1/bundleIds?cursor=page3' }
          },
          raw_body: ''
        }
      when '/v1/bundleIds?cursor=page3'
        {
          status: 200,
          body: {
            'data' => [{ 'id' => 'bid-exact', 'attributes' => { 'identifier' => 'io.happyclaw.ios' } }]
          },
          raw_body: ''
        }
      else
        raise "Unexpected pagination URL: #{url}"
      end
    end
    found_exact = find_exact_bundle_id('io.happyclaw.ios', request: paged_request)
    raise "Expected bid-exact after 3 pages, got #{found_exact.inspect}" unless found_exact && found_exact['id'] == 'bid-exact' && paged_seen.length == 3

    cap_pages_seen = []
    paged_caps = list_capabilities('bid-main', request: lambda do |method, url, _body|
      cap_pages_seen << [method, url]
      case url
      when '/v1/bundleIds/bid-main/bundleIdCapabilities'
        {
          status: 200,
          body: {
            'data' => [{ 'attributes' => { 'capabilityType' => 'ICLOUD' } }],
            'links' => { 'next' => 'https://api.appstoreconnect.apple.com/v1/bundleIds/bid-main/bundleIdCapabilities?cursor=p2' }
          },
          raw_body: ''
        }
      when 'https://api.appstoreconnect.apple.com/v1/bundleIds/bid-main/bundleIdCapabilities?cursor=p2'
        {
          status: 200,
          body: {
            'data' => [
              { 'attributes' => { 'capabilityType' => 'ICLOUD' } },
              { 'attributes' => { 'capabilityType' => 'PUSH_NOTIFICATIONS' } }
            ]
          },
          raw_body: ''
        }
      else
        raise "Unexpected capabilities pagination URL: #{url}"
      end
    end)
    raise "Expected deduplicated paged capabilities, got #{paged_caps.inspect}" unless paged_caps == %w[ICLOUD PUSH_NOTIFICATIONS] && cap_pages_seen.length == 2

    # 3. Full mock ASC store helper for scenario matrix
    build_mock_asc = lambda do |initial_bundles: {}, initial_caps: {}, fail_rule: nil|
      calls = []
      bundles = initial_bundles.transform_values(&:dup)
      caps_by_bundle = initial_caps.transform_values(&:dup)
      req = lambda do |method, path, body|
        calls << [method, path, body]
        overridden = fail_rule&.call(method, path, body, calls)
        return overridden if overridden

        if method == :get && path.start_with?('/v1/bundleIds?')
          { status: 200, body: { 'data' => bundles.values }, raw_body: '' }
        elsif method == :post && path == '/v1/bundleIds'
          ident = body.dig('data', 'attributes', 'identifier')
          plat = body.dig('data', 'attributes', 'platform')
          raise "Expected IOS platform, got #{plat}" unless plat == 'IOS'

          created = { 'id' => "bid-#{ident}", 'attributes' => { 'identifier' => ident } }
          bundles[ident] = created
          caps_by_bundle[created['id']] ||= []
          { status: 201, body: { 'data' => created }, raw_body: '' }
        elsif method == :get && path =~ %r{\A/v1/bundleIds/([^/?]+)/bundleIdCapabilities(?:\?.*)?\z}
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
          caps_by_bundle[bid] ||= []
          caps_by_bundle[bid] << cap unless caps_by_bundle[bid].include?(cap)
          { status: 201, body: { 'data' => { 'id' => "cap-#{cap}" } }, raw_body: '' }
        else
          raise "Unexpected request: #{method} #{path}"
        end
      end
      { calls: calls, bundles: bundles, caps: caps_by_bundle, request: req }
    end

    Dir.mktmpdir('hc-cap-selftest-') do |dir|
      ec = OpenSSL::PKey::EC.generate('prime256v1')
      key_path = File.join(dir, 'AuthKey_SELFTEST.p8')
      File.write(key_path, ec.to_pem, perm: 0o600)
      base_cli_env = {
        'APP_STORE_CONNECT_KEY_ID' => 'SELFTEST',
        'APP_STORE_CONNECT_ISSUER_ID' => '00000000-0000-0000-0000-000000000000',
        'APP_STORE_CONNECT_KEY_PATH' => key_path,
        'BUNDLE_ID' => 'io.happyclaw.ios'
      }

      # Scenario A: Default TestFlight stack (APNs + iCloud KVS + standalone Live Activities) + idempotency
      asc_a = build_mock_asc.call(
        initial_bundles: {
          'io.happyclaw.ios.other' => { 'id' => 'bid-other', 'attributes' => { 'identifier' => 'io.happyclaw.ios.other' } },
          'io.happyclaw.ios' => { 'id' => 'bid-main', 'attributes' => { 'identifier' => 'io.happyclaw.ios' } }
        },
        initial_caps: { 'bid-main' => [] }
      )
      env_a = File.join(dir, 'env_a')
      summary_a = File.join(dir, 'summary_a.md')
      run_cli(
        argv: ['--github-env'],
        env: base_cli_env.merge(
          'GITHUB_ENV' => env_a,
          'GITHUB_STEP_SUMMARY' => summary_a,
          'HAPPYCLAW_APNS' => 'YES',
          'HAPPYCLAW_ICLOUD_KVS' => 'YES',
          'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES'
        ),
        request_factory: ->(_tok) { asc_a[:request] },
        log: StringIO.new
      )
      assert_env_file_matches!(env_a, {
        'HAPPYCLAW_APNS' => 'YES',
        'HAPPYCLAW_ICLOUD_KVS' => 'YES',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES',
        'HAPPYCLAW_SYSTEM_EXTENSIONS' => '',
        'HAPPYCLAW_WATCH_APP' => ''
      })
      raise 'Expected widgets bundle ID registered' unless asc_a[:bundles].key?('io.happyclaw.ios.widgets')
      raise 'Standalone Live Activities must NOT register .share' if asc_a[:bundles].key?('io.happyclaw.ios.share')
      raise 'Standalone Live Activities must NOT add APP_GROUPS' if asc_a[:caps]['bid-io.happyclaw.ios.widgets']&.include?('APP_GROUPS')
      raise 'Expected ICLOUD & PUSH_NOTIFICATIONS on main' unless asc_a[:caps]['bid-main'].sort == %w[ICLOUD PUSH_NOTIFICATIONS]
      raise 'Summary missing table' unless File.read(summary_a).include?('| `HAPPYCLAW_LIVE_ACTIVITIES` | `YES` | `YES` |')

      # Second run must make 0 POST calls
      posts_before = asc_a[:calls].count { |m, _, _| m == :post }
      reconcile(
        env: { 'BUNDLE_ID' => 'io.happyclaw.ios', 'HAPPYCLAW_APNS' => 'YES', 'HAPPYCLAW_ICLOUD_KVS' => 'YES', 'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES' },
        request: asc_a[:request],
        log: StringIO.new
      )
      raise 'Expected 0 POST calls on idempotent rerun' unless asc_a[:calls].count { |m, _, _| m == :post } == posts_before

      # Scenario B: `HAPPYCLAW_SYSTEM_EXTENSIONS=YES` + `HAPPYCLAW_WATCH_APP=YES` happy path & unrescued failure path
      asc_b = build_mock_asc.call(
        initial_bundles: { 'io.happyclaw.ios' => { 'id' => 'bid-main', 'attributes' => { 'identifier' => 'io.happyclaw.ios' } } },
        initial_caps: { 'bid-main' => [] }
      )
      env_b = File.join(dir, 'env_b')
      run_cli(
        argv: ['--github-env'],
        env: base_cli_env.merge(
          'GITHUB_ENV' => env_b,
          'HAPPYCLAW_SYSTEM_EXTENSIONS' => 'YES',
          'HAPPYCLAW_WATCH_APP' => 'YES',
          'HAPPYCLAW_LIVE_ACTIVITIES' => 'NO'
        ),
        request_factory: ->(_tok) { asc_b[:request] },
        log: StringIO.new
      )
      assert_env_file_matches!(env_b, {
        'HAPPYCLAW_APNS' => 'NO',
        'HAPPYCLAW_ICLOUD_KVS' => 'NO',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES',
        'HAPPYCLAW_SYSTEM_EXTENSIONS' => 'YES',
        'HAPPYCLAW_WATCH_APP' => 'YES'
      })
      raise 'Expected APP_GROUPS on main' unless asc_b[:caps]['bid-main'] == ['APP_GROUPS']
      raise 'Expected APP_GROUPS on .widgets' unless asc_b[:caps]['bid-io.happyclaw.ios.widgets'] == ['APP_GROUPS']
      raise 'Expected APP_GROUPS on .share' unless asc_b[:caps]['bid-io.happyclaw.ios.share'] == ['APP_GROUPS']
      raise 'Expected .watchkitapp bundle registered' unless asc_b[:bundles].key?('io.happyclaw.ios.watchkitapp')

      # System extensions failure must raise (no silent downgrade when user explicitly opted into APP_GROUPS extensions)
      asc_b_fail = build_mock_asc.call(
        initial_bundles: { 'io.happyclaw.ios' => { 'id' => 'bid-main', 'attributes' => { 'identifier' => 'io.happyclaw.ios' } } },
        initial_caps: { 'bid-main' => [] },
        fail_rule: lambda do |method, path, body, _calls|
          if method == :post && path == '/v1/bundleIdCapabilities' && body.dig('data', 'attributes', 'capabilityType') == 'APP_GROUPS'
            { status: 403, body: {}, raw_body: 'APP_GROUPS_FORBIDDEN' }
          end
        end
      )
      sysext_raised = false
      begin
        reconcile(env: { 'BUNDLE_ID' => 'io.happyclaw.ios', 'HAPPYCLAW_SYSTEM_EXTENSIONS' => 'YES' }, request: asc_b_fail[:request], log: StringIO.new)
      rescue StandardError
        sysext_raised = true
      end
      raise 'Expected HAPPYCLAW_SYSTEM_EXTENSIONS=YES failure to raise' unless sysext_raised

      # Watch registration failure must raise
      asc_watch_fail = build_mock_asc.call(
        initial_bundles: { 'io.happyclaw.ios' => { 'id' => 'bid-main', 'attributes' => { 'identifier' => 'io.happyclaw.ios' } } },
        initial_caps: { 'bid-main' => [] },
        fail_rule: lambda do |method, path, body, _calls|
          if method == :post && path == '/v1/bundleIds' && body.dig('data', 'attributes', 'identifier') == 'io.happyclaw.ios.watchkitapp'
            { status: 403, body: {}, raw_body: 'WATCH_FORBIDDEN' }
          end
        end
      )
      watch_raised = false
      begin
        reconcile(env: { 'BUNDLE_ID' => 'io.happyclaw.ios', 'HAPPYCLAW_WATCH_APP' => 'YES' }, request: asc_watch_fail[:request], log: StringIO.new)
      rescue StandardError
        watch_raised = true
      end
      raise 'Expected HAPPYCLAW_WATCH_APP=YES registration failure to raise' unless watch_raised

      # Scenario C: Non-strict downgrades across APNs, iCloud KVS (403 & 409 non-enabled), and Live Activities + Step Summary
      asc_c = build_mock_asc.call(
        initial_bundles: { 'io.happyclaw.ios' => { 'id' => 'bid-main', 'attributes' => { 'identifier' => 'io.happyclaw.ios' } } },
        initial_caps: { 'bid-main' => [] },
        fail_rule: lambda do |method, path, body, _calls|
          if method == :post && path == '/v1/bundleIdCapabilities' && body.dig('data', 'attributes', 'capabilityType') == 'PUSH_NOTIFICATIONS'
            { status: 403, body: {}, raw_body: 'APNS_FORBIDDEN' }
          elsif method == :post && path == '/v1/bundleIdCapabilities' && body.dig('data', 'attributes', 'capabilityType') == 'ICLOUD'
            { status: 409, body: { 'errors' => [{ 'detail' => 'This capability cannot be enabled for this bundle' }] }, raw_body: 'cannot be enabled' }
          elsif method == :post && path == '/v1/bundleIds' && body.dig('data', 'attributes', 'identifier') == 'io.happyclaw.ios.widgets'
            { status: 403, body: {}, raw_body: 'WIDGETS_FORBIDDEN' }
          end
        end
      )
      env_c = File.join(dir, 'env_c')
      summary_c = File.join(dir, 'summary_c.md')
      run_cli(
        argv: ['--github-env'],
        env: base_cli_env.merge(
          'GITHUB_ENV' => env_c,
          'GITHUB_STEP_SUMMARY' => summary_c,
          'HAPPYCLAW_APNS' => 'YES',
          'HAPPYCLAW_ICLOUD_KVS' => 'YES',
          'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES'
        ),
        request_factory: ->(_tok) { asc_c[:request] },
        log: StringIO.new
      )
      assert_env_file_matches!(env_c, {
        'HAPPYCLAW_APNS' => 'NO',
        'HAPPYCLAW_ICLOUD_KVS' => 'NO',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'NO',
        'HAPPYCLAW_SYSTEM_EXTENSIONS' => '',
        'HAPPYCLAW_WATCH_APP' => ''
      })
      summary_c_text = File.read(summary_c)
      %w[HAPPYCLAW_APNS HAPPYCLAW_ICLOUD_KVS HAPPYCLAW_LIVE_ACTIVITIES].each do |flag|
        raise "Expected #{flag} in downgrade step summary" unless summary_c_text.include?("**`#{flag}`**")
      end

      # Scenario D: HTTP 409 race where capability actually appeared on recheck must succeed
      initial_get = true
      asc_d = build_mock_asc.call(
        initial_bundles: { 'io.happyclaw.ios' => { 'id' => 'bid-main', 'attributes' => { 'identifier' => 'io.happyclaw.ios' } } },
        initial_caps: { 'bid-main' => [] },
        fail_rule: lambda do |method, path, body, _calls|
          if method == :get && path.start_with?('/v1/bundleIds/bid-main/bundleIdCapabilities')
            if initial_get
              initial_get = false
              { status: 200, body: { 'data' => [] }, raw_body: '' }
            else
              { status: 200, body: { 'data' => [{ 'attributes' => { 'capabilityType' => 'ICLOUD' } }] }, raw_body: '' }
            end
          elsif method == :post && path == '/v1/bundleIdCapabilities' && body.dig('data', 'attributes', 'capabilityType') == 'ICLOUD'
            { status: 409, body: {}, raw_body: '{"errors":[{"code":"CONFLICT"}]}' }
          end
        end
      )
      env_d = File.join(dir, 'env_d')
      run_cli(
        argv: ['--github-env'],
        env: base_cli_env.merge('GITHUB_ENV' => env_d, 'HAPPYCLAW_ICLOUD_KVS' => 'YES'),
        request_factory: ->(_tok) { asc_d[:request] },
        log: StringIO.new
      )
      assert_env_file_matches!(env_d, {
        'HAPPYCLAW_APNS' => 'NO',
        'HAPPYCLAW_ICLOUD_KVS' => 'YES',
        'HAPPYCLAW_LIVE_ACTIVITIES' => 'NO',
        'HAPPYCLAW_SYSTEM_EXTENSIONS' => '',
        'HAPPYCLAW_WATCH_APP' => ''
      })

      # Scenario E: Strict modes (`STRICT_APNS=1`, `STRICT_ICLOUD_KVS=1`, `STRICT_LIVE_ACTIVITIES=1`) raise and leave GITHUB_ENV untouched
      [
        ['STRICT_APNS', { 'HAPPYCLAW_APNS' => 'YES', 'STRICT_APNS' => '1' }],
        ['STRICT_ICLOUD_KVS', { 'HAPPYCLAW_ICLOUD_KVS' => 'YES', 'STRICT_ICLOUD_KVS' => '1' }],
        ['STRICT_LIVE_ACTIVITIES', { 'HAPPYCLAW_LIVE_ACTIVITIES' => 'YES', 'STRICT_LIVE_ACTIVITIES' => '1' }]
      ].each do |label, strict_flags|
        strict_env_file = File.join(dir, "env_#{label}")
        raised = false
        begin
          run_cli(
            argv: ['--github-env'],
            env: base_cli_env.merge('GITHUB_ENV' => strict_env_file).merge(strict_flags),
            request_factory: ->(_tok) { asc_c[:request] },
            log: StringIO.new
          )
        rescue StandardError
          raised = true
        end
        raise "Expected #{label}=1 to raise on provisioning failure" unless raised
        raise "Expected #{label}=1 failure not to write partial GITHUB_ENV" if File.exist?(strict_env_file)
      end

      # Subprocess non-zero exit verification when invoked directly as a CLI without valid ASC credentials/key
      missing_key_ok = system(
        {
          'APP_STORE_CONNECT_KEY_ID' => 'SELFTEST',
          'APP_STORE_CONNECT_ISSUER_ID' => '00000000-0000-0000-0000-000000000000',
          'APP_STORE_CONNECT_KEY_PATH' => File.join(dir, 'nonexistent.p8')
        },
        RbConfig.ruby, __FILE__, '--github-env',
        out: File::NULL, err: File::NULL
      )
      raise 'Expected CLI subprocess to exit non-zero on error' if missing_key_ok
    end

    puts 'ci/ensure_apple_capabilities.rb self-test passed.'
  end
end

if $PROGRAM_NAME == __FILE__
  exit AppleCapabilityProvisioner.run_cli(argv: ARGV, env: ENV)
end
