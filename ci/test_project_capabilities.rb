#!/usr/bin/env ruby
# frozen_string_literal: true

Encoding.default_external = Encoding::UTF_8

# Exercise the real XcodeGen graph across the release-safe default and every capability combination.
require 'open3'
require 'json'

root = File.expand_path('..', __dir__)
Dir.chdir(root)
flags = %w[HAPPYCLAW_SYSTEM_EXTENSIONS HAPPYCLAW_LIVE_ACTIVITIES HAPPYCLAW_WATCH_APP HAPPYCLAW_ICLOUD_KVS HAPPYCLAW_APNS]
checks = 0

begin
  [false, true].repeated_permutation(flags.length) do |extensions, live_activities, watch, icloud, apns|
    env = flags.zip([extensions, live_activities, watch, icloud, apns].map { |enabled| enabled ? 'YES' : '' }).to_h
    output, status = Open3.capture2e(env, 'ruby', 'ci/generate_project.rb')
    raise output unless status.success?

    graph = File.read('HappyClaw.xcodeproj/project.pbxproj')
    pbx_json, pbx_status = Open3.capture2e('plutil', '-convert', 'json', '-o', '-', 'HappyClaw.xcodeproj/project.pbxproj')
    raise pbx_json unless pbx_status.success?
    pbx_objects = JSON.parse(pbx_json).fetch('objects')

    target_settings_for = lambda do |target_name|
      target_obj = pbx_objects.values.find { |o| o['isa'] == 'PBXNativeTarget' && o['name'] == target_name }
      return nil unless target_obj

      config_list = pbx_objects.fetch(target_obj.fetch('buildConfigurationList'))
      config_list.fetch('buildConfigurations').map { |cid| pbx_objects.fetch(cid).fetch('buildSettings') }
    end

    json, status = Open3.capture2e('plutil', '-convert', 'json', '-o', '-', 'Apps/iOS/HappyClaw.generated.entitlements')
    raise json unless status.success?
    entitlements = JSON.parse(json)

    {
      'com.apple.security.application-groups' => extensions,
      'keychain-access-groups' => extensions,
      'com.apple.developer.ubiquity-kvstore-identifier' => icloud,
      'aps-environment' => apns
    }.each do |key, expected|
      raise "Incorrect capability #{key} for #{env}" unless entitlements.key?(key) == expected
      checks += 1
    end

    expect_widgets = extensions || live_activities
    raise "Incorrect target HappyClawWidgets for #{env}" unless graph.include?('HappyClawWidgets.appex in Embed Foundation Extensions') == expect_widgets
    raise "Incorrect target HappyClawShare for #{env}" unless graph.include?('HappyClawShare.appex in Embed Foundation Extensions') == extensions
    raise "Incorrect watch embedding for #{env}" unless graph.include?('HappyClawWatch.app in Embed Watch Content') == watch
    raise "Incorrect watch target for #{env}" unless graph.include?('PBXNativeTarget "HappyClawWatch"') == watch
    checks += 4

    if expect_widgets
      widget_json, widget_status = Open3.capture2e('plutil', '-convert', 'json', '-o', '-', 'Apps/Widgets/HappyClawWidgets.generated.entitlements')
      raise widget_json unless widget_status.success?
      widget_entitlements = JSON.parse(widget_json)
      raise "Incorrect widget App Group entitlement for #{env}" unless widget_entitlements.key?('com.apple.security.application-groups') == extensions

      widget_configs = target_settings_for.call('HappyClawWidgets')
      raise "Missing HappyClawWidgets target configs for #{env}" unless widget_configs && !widget_configs.empty?
      widget_configs.each do |ws|
        expected_group = extensions ? '$(HAPPYCLAW_APP_GROUP)' : ''
        raise "Incorrect HappyClawWidgets HAPPYCLAW_SHARED_APP_GROUP=#{ws['HAPPYCLAW_SHARED_APP_GROUP'].inspect} for #{env}" unless ws['HAPPYCLAW_SHARED_APP_GROUP'].to_s == expected_group
        has_flag = ws['SWIFT_ACTIVE_COMPILATION_CONDITIONS'].to_s.include?('HAPPYCLAW_APP_GROUP_WIDGETS')
        raise "Incorrect HappyClawWidgets compilation flag for #{env}" unless has_flag == extensions
      end
      checks += 3
    end

    if icloud
      raise "Incorrect iCloud KVS identifier entitlement for #{env}" unless entitlements['com.apple.developer.ubiquity-kvstore-identifier'] == '$(TeamIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID)'
      checks += 1
    end

    if extensions
      expected_app_groups = ['$(HAPPYCLAW_APP_GROUP)']
      raise "Incorrect application-groups entitlement for #{env}: got #{entitlements['com.apple.security.application-groups'].inspect}" unless entitlements['com.apple.security.application-groups'] == expected_app_groups
      expected_keychain_groups = [
        '$(AppIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID)',
        '$(AppIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID).shared'
      ]
      raise "Incorrect keychain-access-groups entitlement for #{env}: got #{entitlements['keychain-access-groups'].inspect}" unless entitlements['keychain-access-groups'] == expected_keychain_groups
      checks += 2
    end

    app_configs = target_settings_for.call('HappyClaw')
    raise "Missing HappyClaw target configs for #{env}" unless app_configs && !app_configs.empty?
    app_configs.each do |as|
      raise "Mismatched HappyClaw PRODUCT_BUNDLE_IDENTIFIER for #{env}" unless as['PRODUCT_BUNDLE_IDENTIFIER'] == '$(HAPPYCLAW_BUNDLE_ID)'
      raise "Missing HAPPYCLAW_ICLOUD_KVS_ENABLED for #{env}" unless as['HAPPYCLAW_ICLOUD_KVS_ENABLED'] == (icloud ? 'YES' : 'NO')
      raise "Missing HAPPYCLAW_APNS_ENABLED for #{env}" unless as['HAPPYCLAW_APNS_ENABLED'] == (apns ? 'YES' : 'NO')
      raise "Missing HAPPYCLAW_LIVE_ACTIVITIES_ENABLED for #{env}" unless as['HAPPYCLAW_LIVE_ACTIVITIES_ENABLED'] == (expect_widgets ? 'YES' : 'NO')
      raise "Missing HAPPYCLAW_WATCH_ENABLED for #{env}" unless as['HAPPYCLAW_WATCH_ENABLED'] == (watch ? 'YES' : 'NO')
      raise "Missing HAPPYCLAW_EXTENSIONS_ENABLED for #{env}" unless as['HAPPYCLAW_EXTENSIONS_ENABLED'] == (extensions ? 'YES' : 'NO')
      expected_app_group = extensions ? '$(HAPPYCLAW_APP_GROUP)' : ''
      raise "Incorrect HappyClaw HAPPYCLAW_SHARED_APP_GROUP for #{env}" unless as['HAPPYCLAW_SHARED_APP_GROUP'].to_s == expected_app_group
      expected_keychain_group = extensions ? '$(DEVELOPMENT_TEAM).$(HAPPYCLAW_BUNDLE_ID).shared' : ''
      raise "Incorrect HappyClaw HAPPYCLAW_SHARED_KEYCHAIN_GROUP for #{env}" unless as['HAPPYCLAW_SHARED_KEYCHAIN_GROUP'].to_s == expected_keychain_group
    end
    checks += 7

    macos_entitlements = File.read('Apps/macOS/HappyClawMac.entitlements')
    raise 'macOS sandbox lost during project generation' unless macos_entitlements.include?('com.apple.security.app-sandbox')
    raise 'macOS audio-input entitlement lost during project generation' unless macos_entitlements.include?('com.apple.security.device.audio-input')
    checks += 2
  end
ensure
  # Leave the caller's selected graph ready for the following simulator/archive step.
  system('ruby', 'ci/generate_project.rb') || abort('Failed to restore project graph')
end

puts "System capability graph: #{checks} assertions passed (32 combinations)"
