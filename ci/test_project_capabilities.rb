#!/usr/bin/env ruby
# frozen_string_literal: true

Encoding.default_external = Encoding::UTF_8

# Exercise the real XcodeGen graph across the release-safe default and every 5-dimensional
# capability combination (extensions, iCloud KVS, iOS APNs, Time Sensitive, macOS APNs),
# verifying target entitlements, PBXSourcesBuildPhase ownership, Info.plist bindings,
# and ephemeral-output cleanliness.
require 'json'
require 'open3'
require 'tmpdir'

root = File.expand_path('..', __dir__)
Dir.chdir(root)
flags = %w[
  HAPPYCLAW_SYSTEM_EXTENSIONS
  HAPPYCLAW_ICLOUD_KVS
  HAPPYCLAW_APNS
  HAPPYCLAW_TIME_SENSITIVE
  HAPPYCLAW_MAC_APNS
]
checks = 0

ios_plist_json, ios_plist_status = Open3.capture2e('plutil', '-convert', 'json', '-o', '-', 'Apps/iOS/Info.plist')
raise ios_plist_json unless ios_plist_status.success?
ios_info_plist = JSON.parse(ios_plist_json)

macos_plist_json, macos_plist_status = Open3.capture2e('plutil', '-convert', 'json', '-o', '-', 'Apps/macOS/Info.plist')
raise macos_plist_json unless macos_plist_status.success?
macos_info_plist = JSON.parse(macos_plist_json)

raise 'Apps/iOS/Info.plist must NOT hardcode string NSSupportsLiveActivities (synthesized as Boolean via INFOPLIST_KEY_*)' if ios_info_plist.key?('NSSupportsLiveActivities')
raise 'Apps/iOS/Info.plist must NOT hardcode string NSSupportsLiveActivitiesFrequentUpdates (synthesized as Boolean via INFOPLIST_KEY_*)' if ios_info_plist.key?('NSSupportsLiveActivitiesFrequentUpdates')
raise 'Apps/iOS/Info.plist must bind HappyClawLiveActivitiesEnabled to $(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)' unless ios_info_plist['HappyClawLiveActivitiesEnabled'] == '$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)'
raise 'Apps/iOS/Info.plist must bind HappyClawTimeSensitiveEnabled to $(HAPPYCLAW_TIME_SENSITIVE_ENABLED)' unless ios_info_plist['HappyClawTimeSensitiveEnabled'] == '$(HAPPYCLAW_TIME_SENSITIVE_ENABLED)'
raise 'Apps/iOS/Info.plist must declare remote-notification background mode' unless Array(ios_info_plist['UIBackgroundModes']).include?('remote-notification')
raise 'Apps/macOS/Info.plist must bind HappyClawAPNsEnabled to $(HAPPYCLAW_MAC_APNS_ENABLED)' unless macos_info_plist['HappyClawAPNsEnabled'] == '$(HAPPYCLAW_MAC_APNS_ENABLED)'
checks += 6

begin
  [false, true].repeated_permutation(flags.length) do |extensions, icloud, apns, time_sensitive, mac_apns|
    env = flags.zip([extensions, icloud, apns, time_sensitive, mac_apns].map { |enabled| enabled ? 'YES' : 'NO' }).to_h
    output, status = Open3.capture2e(env, 'ruby', 'ci/generate_project.rb')
    raise output unless status.success?

    plan_output, plan_status = Open3.capture2e('python3', '-I', 'ci/check_test_plans.py', '--xcodeproj', 'HappyClaw.xcodeproj')
    raise plan_output unless plan_status.success?
    checks += 1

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

    target_package_products_for = lambda do |target_name|
      target_obj = pbx_objects.values.find { |o| o['isa'] == 'PBXNativeTarget' && o['name'] == target_name }
      return [] unless target_obj

      Array(target_obj['packageProductDependencies']).map { |pid| pbx_objects.fetch(pid).fetch('productName') }.sort
    end

    target_source_basenames_for = lambda do |target_name|
      target_obj = pbx_objects.values.find { |o| o['isa'] == 'PBXNativeTarget' && o['name'] == target_name }
      return [] unless target_obj

      phases = Array(target_obj['buildPhases']).map { |pid| pbx_objects.fetch(pid) }
      sources_phase = phases.find { |p| p['isa'] == 'PBXSourcesBuildPhase' }
      return [] unless sources_phase

      Array(sources_phase['files']).map do |build_file_id|
        build_file = pbx_objects[build_file_id]
        next unless build_file

        file_ref = pbx_objects[build_file['fileRef']]
        next unless file_ref

        raw = file_ref['path'] || file_ref['name']
        raw ? File.basename(raw) : nil
      end.compact.sort
    end

    json, status = Open3.capture2e('plutil', '-convert', 'json', '-o', '-', 'Apps/iOS/HappyClaw.generated.entitlements')
    raise json unless status.success?
    entitlements = JSON.parse(json)

    {
      'com.apple.security.application-groups' => extensions,
      'keychain-access-groups' => extensions,
      'com.apple.developer.ubiquity-kvstore-identifier' => icloud,
      'aps-environment' => apns,
      'com.apple.developer.usernotifications.time-sensitive' => time_sensitive
    }.each do |key, expected|
      raise "Incorrect capability #{key} for #{env}" unless entitlements.key?(key) == expected
      checks += 1
    end
    if time_sensitive
      raise "Incorrect time-sensitive entitlement value for #{env}: #{entitlements['com.apple.developer.usernotifications.time-sensitive'].inspect}" unless entitlements['com.apple.developer.usernotifications.time-sensitive'] == true
      checks += 1
    end

    raise "Incorrect target HappyClawWidgets for #{env}" unless graph.include?('HappyClawWidgets.appex in Embed Foundation Extensions') == extensions
    raise "Incorrect target HappyClawShare for #{env}" unless graph.include?('HappyClawShare.appex in Embed Foundation Extensions') == extensions
    raise "Unexpected watch target for #{env}" if graph.include?('HappyClawWatch')
    checks += 3

    # Verify PBXSourcesBuildPhase membership for Apps/iOS/Shared across all targets
    ios_sources = target_source_basenames_for.call('HappyClaw')
    mac_sources = target_source_basenames_for.call('HappyClawMac')
    %w[HappyClawActivityAttributes.swift HappyClawControlIntents.swift].each do |shared_file|
      raise "HappyClaw missing #{shared_file} in PBXSourcesBuildPhase for #{env}" unless ios_sources.include?(shared_file)
      raise "HappyClawMac must NOT compile #{shared_file} (iOS-only ActivityKit/AppIntents) for #{env}" if mac_sources.include?(shared_file)
      checks += 2
    end

    if extensions
      widget_json, widget_status = Open3.capture2e('plutil', '-convert', 'json', '-o', '-', 'Apps/Widgets/HappyClawWidgets.generated.entitlements')
      raise widget_json unless widget_status.success?
      widget_entitlements = JSON.parse(widget_json)
      raise "Missing widget App Group entitlement for #{env}" unless widget_entitlements['com.apple.security.application-groups'] == ['$(HAPPYCLAW_APP_GROUP)']
      raise "HappyClawWidgets must NOT declare keychain-access-groups for #{env}" if widget_entitlements.key?('keychain-access-groups')

      widget_configs = target_settings_for.call('HappyClawWidgets')
      raise "Missing HappyClawWidgets target configs for #{env}" unless widget_configs && !widget_configs.empty?
      widget_configs.each do |ws|
        raise "Incorrect HappyClawWidgets HAPPYCLAW_SHARED_APP_GROUP=#{ws['HAPPYCLAW_SHARED_APP_GROUP'].inspect} for #{env}" unless ws['HAPPYCLAW_SHARED_APP_GROUP'].to_s == '$(HAPPYCLAW_APP_GROUP)'
      end

      widget_sources = target_source_basenames_for.call('HappyClawWidgets')
      share_sources = target_source_basenames_for.call('HappyClawShare')
      %w[
        HappyClawActivityAttributes.swift
        HappyClawControlIntents.swift
        FleetLiveActivity.swift
        HappyClawWidgets.swift
        HappyClawStatusWidget.swift
        HappyClawActivityWidget.swift
        HappyClawControls.swift
      ].each do |wf|
        raise "HappyClawWidgets missing #{wf} in PBXSourcesBuildPhase for #{env}" unless widget_sources.include?(wf)
      end
      %w[HappyClawActivityAttributes.swift HappyClawControlIntents.swift].each do |shared_file|
        raise "HappyClawShare must NOT compile #{shared_file} for #{env}" if share_sources.include?(shared_file)
      end

      widget_products = target_package_products_for.call('HappyClawWidgets')
      raise "Unexpected HappyClawWidgets products for #{env}: got #{widget_products.inspect}" unless widget_products == %w[HappyClawCore HappyClawKit]

      share_products = target_package_products_for.call('HappyClawShare')
      raise "Unexpected HappyClawShare products for #{env}: got #{share_products.inspect}" unless share_products == %w[HappyClawCore HappyClawKit]
      checks += 7
    end

    %w[HappyClaw HappyClawMac].each do |app_target|
      app_products = target_package_products_for.call(app_target)
      raise "Missing HappyClawDiagnostics on #{app_target} for #{env}: got #{app_products.inspect}" unless app_products.include?('HappyClawDiagnostics')
      raise "Missing HappyClawDemo on #{app_target} for #{env}: got #{app_products.inspect}" unless app_products.include?('HappyClawDemo')
      raise "Missing HappyClawFeatureSupport on #{app_target} for #{env}: got #{app_products.inspect}" unless app_products.include?('HappyClawFeatureSupport')
      raise "Missing HappyClawChatUI on #{app_target} for #{env}: got #{app_products.inspect}" unless app_products.include?('HappyClawChatUI')
      raise "Unexpected HappyClawDemoTesting on #{app_target} for #{env}: got #{app_products.inspect}" if app_products.include?('HappyClawDemoTesting')
    end
    checks += 10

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
    expected_la_flag = extensions ? 'YES' : 'NO'
    app_configs.each do |as|
      raise "Mismatched HappyClaw PRODUCT_BUNDLE_IDENTIFIER for #{env}" unless as['PRODUCT_BUNDLE_IDENTIFIER'] == '$(HAPPYCLAW_BUNDLE_ID)'
      raise "Missing HAPPYCLAW_ICLOUD_KVS_ENABLED for #{env}" unless as['HAPPYCLAW_ICLOUD_KVS_ENABLED'] == (icloud ? 'YES' : 'NO')
      raise "Missing HAPPYCLAW_APNS_ENABLED for #{env}" unless as['HAPPYCLAW_APNS_ENABLED'] == (apns ? 'YES' : 'NO')
      raise "Missing HAPPYCLAW_TIME_SENSITIVE_ENABLED for #{env}" unless as['HAPPYCLAW_TIME_SENSITIVE_ENABLED'] == (time_sensitive ? 'YES' : 'NO')
      raise "Incorrect HAPPYCLAW_LIVE_ACTIVITIES_ENABLED=#{as['HAPPYCLAW_LIVE_ACTIVITIES_ENABLED'].inspect} for #{env}" unless as['HAPPYCLAW_LIVE_ACTIVITIES_ENABLED'] == expected_la_flag
      raise "Missing HAPPYCLAW_EXTENSIONS_ENABLED for #{env}" unless as['HAPPYCLAW_EXTENSIONS_ENABLED'] == (extensions ? 'YES' : 'NO')
      raise "HappyClaw must enable GENERATE_INFOPLIST_FILE=YES for Boolean NSSupportsLiveActivities keys (#{env})" unless as['GENERATE_INFOPLIST_FILE'] == 'YES'
      raise "Missing INFOPLIST_KEY_NSSupportsLiveActivities for #{env}" unless as['INFOPLIST_KEY_NSSupportsLiveActivities'] == '$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)'
      raise "Missing INFOPLIST_KEY_NSSupportsLiveActivitiesFrequentUpdates for #{env}" unless as['INFOPLIST_KEY_NSSupportsLiveActivitiesFrequentUpdates'] == '$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)'
      expected_app_group = extensions ? '$(HAPPYCLAW_APP_GROUP)' : ''
      raise "Incorrect HappyClaw HAPPYCLAW_SHARED_APP_GROUP for #{env}" unless as['HAPPYCLAW_SHARED_APP_GROUP'].to_s == expected_app_group
      expected_keychain_group = extensions ? '$(DEVELOPMENT_TEAM).$(HAPPYCLAW_BUNDLE_ID).shared' : ''
      raise "Incorrect HappyClaw HAPPYCLAW_SHARED_KEYCHAIN_GROUP for #{env}" unless as['HAPPYCLAW_SHARED_KEYCHAIN_GROUP'].to_s == expected_keychain_group
    end
    checks += 11

    # Verify macOS APNs isolation: iOS APNs must never pollute unsigned macOS; macOS uses com.apple.developer.aps-environment
    mac_configs = target_settings_for.call('HappyClawMac')
    raise "Missing HappyClawMac target configs for #{env}" unless mac_configs && !mac_configs.empty?
    expected_mac_entitlements_path = mac_apns ? 'Apps/macOS/HappyClawMac.generated.entitlements' : 'Apps/macOS/HappyClawMac.entitlements'
    mac_configs.each do |ms|
      raise "Incorrect HAPPYCLAW_MAC_APNS_ENABLED for #{env}" unless ms['HAPPYCLAW_MAC_APNS_ENABLED'] == (mac_apns ? 'YES' : 'NO')
      raise "Incorrect HappyClawMac CODE_SIGN_ENTITLEMENTS=#{ms['CODE_SIGN_ENTITLEMENTS'].inspect} for #{env}" unless ms['CODE_SIGN_ENTITLEMENTS'] == expected_mac_entitlements_path
    end

    mac_ent_json, mac_ent_status = Open3.capture2e('plutil', '-convert', 'json', '-o', '-', expected_mac_entitlements_path)
    raise mac_ent_json unless mac_ent_status.success?
    mac_entitlements = JSON.parse(mac_ent_json)
    raise "macOS sandbox lost for #{env}" unless mac_entitlements['com.apple.security.app-sandbox'] == true
    raise "macOS audio-input entitlement lost for #{env}" unless mac_entitlements['com.apple.security.device.audio-input'] == true
    raise "macOS must NEVER carry iOS aps-environment key for #{env}" if mac_entitlements.key?('aps-environment')
    if mac_apns
      raise "Missing macOS com.apple.developer.aps-environment=production for #{env}" unless mac_entitlements['com.apple.developer.aps-environment'] == 'production'
    else
      raise "Unsigned macOS entitlements polluted with com.apple.developer.aps-environment for #{env}" if mac_entitlements.key?('com.apple.developer.aps-environment')
    end
    checks += 5
  end

  # Verify ephemeral output mode (`HAPPYCLAW_XCODEPROJ_DIR`) synthesizes all entitlements outside the repo root.
  Dir.mktmpdir('hc-ephemeral-graph-') do |tmp_dir|
    eph_env = {
      'HAPPYCLAW_XCODEPROJ_DIR' => tmp_dir,
      'HAPPYCLAW_SYSTEM_EXTENSIONS' => 'YES',
      'HAPPYCLAW_ICLOUD_KVS' => 'YES',
      'HAPPYCLAW_APNS' => 'YES',
      'HAPPYCLAW_TIME_SENSITIVE' => 'YES',
      'HAPPYCLAW_MAC_APNS' => 'YES'
    }
    eph_out, eph_status = Open3.capture2e(eph_env, 'ruby', 'ci/generate_project.rb')
    raise eph_out unless eph_status.success?
    %w[HappyClaw HappyClawWidgets HappyClawShare HappyClawMac].each do |tname|
      eph_ent = File.join(tmp_dir, 'generated-entitlements', "#{tname}.generated.entitlements")
      raise "Missing ephemeral entitlements file #{eph_ent}" unless File.exist?(eph_ent)
    end
    checks += 4
  end
ensure
  # Leave the caller's selected graph ready for the following simulator/archive step.
  system('ruby', 'ci/generate_project.rb') || abort('Failed to restore project graph')
end

puts "System capability graph: #{checks} assertions passed (#{2**flags.length} combinations)"
