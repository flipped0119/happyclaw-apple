#!/usr/bin/env ruby
# Exercise the real XcodeGen graph, including the release-safe default and every capability combination.
require 'open3'
require 'json'
root = File.expand_path('..', __dir__)
Dir.chdir(root)
flags = %w[HAPPYCLAW_SYSTEM_EXTENSIONS HAPPYCLAW_ICLOUD_KVS HAPPYCLAW_APNS]
checks = 0
begin
  [false, true].repeated_permutation(3) do |extensions, icloud, apns|
    env = flags.zip([extensions, icloud, apns].map { |enabled| enabled ? 'YES' : '' }).to_h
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
    %w[HappyClawWidgets HappyClawShare].each do |target|
      raise "Incorrect target #{target} for #{env}" unless graph.include?("#{target}.appex in Embed Foundation Extensions") == extensions
      checks += 1
    end
    raise "Incorrect watch embedding for #{env}" unless graph.include?('HappyClawWatch.app in Embed Watch Content') == extensions
    raise "Incorrect watch target for #{env}" unless graph.include?('PBXNativeTarget "HappyClawWatch"') == extensions
    checks += 2
    raise 'macOS sandbox lost during project generation' unless File.read('Apps/macOS/HappyClawMac.entitlements').include?('com.apple.security.app-sandbox')
    checks += 1
  end
ensure
  # Leave the caller's selected graph ready for the following simulator/archive step.
  system('ruby', 'ci/generate_project.rb') || abort('Failed to restore project graph')
end
puts "System capability graph: #{checks} assertions passed (8 combinations)"
