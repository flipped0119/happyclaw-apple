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
      raise "Incorrect widget compilation flag for #{env}" unless graph.include?('HAPPYCLAW_APP_GROUP_WIDGETS') == extensions
      checks += 2
    end

    raise "Missing HAPPYCLAW_ICLOUD_KVS_ENABLED=#{icloud ? 'YES' : 'NO'} for #{env}" unless graph.include?("HAPPYCLAW_ICLOUD_KVS_ENABLED = #{icloud ? 'YES' : 'NO'};")
    raise "Missing HAPPYCLAW_APNS_ENABLED=#{apns ? 'YES' : 'NO'} for #{env}" unless graph.include?("HAPPYCLAW_APNS_ENABLED = #{apns ? 'YES' : 'NO'};")
    raise "Missing HAPPYCLAW_LIVE_ACTIVITIES_ENABLED=#{expect_widgets ? 'YES' : 'NO'} for #{env}" unless graph.include?("HAPPYCLAW_LIVE_ACTIVITIES_ENABLED = #{expect_widgets ? 'YES' : 'NO'};")
    raise "Missing HAPPYCLAW_WATCH_ENABLED=#{watch ? 'YES' : 'NO'} for #{env}" unless graph.include?("HAPPYCLAW_WATCH_ENABLED = #{watch ? 'YES' : 'NO'};")
    checks += 4

    raise 'macOS sandbox lost during project generation' unless File.read('Apps/macOS/HappyClawMac.entitlements').include?('com.apple.security.app-sandbox')
    checks += 1
  end
ensure
  # Leave the caller's selected graph ready for the following simulator/archive step.
  system('ruby', 'ci/generate_project.rb') || abort('Failed to restore project graph')
end

puts "System capability graph: #{checks} assertions passed (32 combinations)"
