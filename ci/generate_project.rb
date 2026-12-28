#!/usr/bin/env ruby
# frozen_string_literal: true

Encoding.default_external = Encoding::UTF_8

require 'fileutils'
require 'yaml'
require 'tmpdir'

# Explicit YES only. Unset/NO preserves the minimal signing path.
flags = {
  'icloud' => ENV['HAPPYCLAW_ICLOUD_KVS'] == 'YES',
  'apns' => ENV['HAPPYCLAW_APNS'] == 'YES',
  'extensions' => ENV['HAPPYCLAW_SYSTEM_EXTENSIONS'] == 'YES',
  'time_sensitive' => ENV['HAPPYCLAW_TIME_SENSITIVE'] == 'YES',
  'mac_apns' => ENV['HAPPYCLAW_MAC_APNS'] == 'YES'
}
# Live Activities depend on the embedded HappyClawWidgets extension; force NO when extensions are off.
flags['live_activities'] = flags['extensions']

root = File.expand_path('..', __dir__)
project_out_dir = ENV['HAPPYCLAW_XCODEPROJ_DIR'].to_s.strip
ephemeral_out = !project_out_dir.empty? && File.expand_path(project_out_dir) != root

properties = {}
properties['com.apple.developer.ubiquity-kvstore-identifier'] = '$(TeamIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID)' if flags['icloud']
properties['aps-environment'] = 'production' if flags['apns']
properties['com.apple.developer.usernotifications.time-sensitive'] = true if flags['time_sensitive']
# When `flags['extensions']` is enabled, `Apps/iOS/system-extensions.yml` is included below
# and declares `com.apple.security.application-groups` and `keychain-access-groups`.
# Do not re-declare those array properties here: XcodeGen concatenates arrays across
# included specs and the root spec, which would duplicate entries in the generated plist.

spec = YAML.load_file(File.join(root, 'project.yml'))
includes = [{ 'path' => File.join(root, 'Apps/iOS/default-entitlements.yml') }]
includes << { 'path' => File.join(root, 'Apps/iOS/system-extensions.yml') } if flags['extensions']
spec['include'] = includes

app_target = spec.fetch('targets').fetch('HappyClaw')
app_target['entitlements'] = {
  'path' => 'Apps/iOS/HappyClaw.generated.entitlements',
  'properties' => properties
}

base_settings = app_target.fetch('settings').fetch('base')
base_settings['CODE_SIGN_ENTITLEMENTS'] = 'Apps/iOS/HappyClaw.generated.entitlements'
base_settings['GENERATE_INFOPLIST_FILE'] = 'YES'
base_settings['INFOPLIST_KEY_NSSupportsLiveActivities'] = '$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)'
base_settings['INFOPLIST_KEY_NSSupportsLiveActivitiesFrequentUpdates'] = '$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)'
base_settings['HAPPYCLAW_ICLOUD_KVS_ENABLED'] = flags['icloud'] ? 'YES' : 'NO'
base_settings['HAPPYCLAW_APNS_ENABLED'] = flags['apns'] ? 'YES' : 'NO'
base_settings['HAPPYCLAW_TIME_SENSITIVE_ENABLED'] = flags['time_sensitive'] ? 'YES' : 'NO'
base_settings['HAPPYCLAW_LIVE_ACTIVITIES_ENABLED'] = flags['live_activities'] ? 'YES' : 'NO'
if flags['extensions']
  base_settings['HAPPYCLAW_EXTENSIONS_ENABLED'] = 'YES'
  base_settings['HAPPYCLAW_SHARED_APP_GROUP'] = '$(HAPPYCLAW_APP_GROUP)'
  base_settings['HAPPYCLAW_SHARED_KEYCHAIN_GROUP'] = '$(DEVELOPMENT_TEAM).$(HAPPYCLAW_BUNDLE_ID).shared'
else
  base_settings['HAPPYCLAW_EXTENSIONS_ENABLED'] = 'NO'
end

mac_target = spec.fetch('targets').fetch('HappyClawMac')
mac_base_settings = mac_target.fetch('settings').fetch('base')
mac_base_settings['HAPPYCLAW_MAC_APNS_ENABLED'] = flags['mac_apns'] ? 'YES' : 'NO'
if flags['mac_apns']
  mac_properties = (mac_target.dig('entitlements', 'properties') || {}).dup
  mac_properties['com.apple.developer.aps-environment'] = 'production'
  mac_target['entitlements'] = {
    'path' => 'Apps/macOS/HappyClawMac.generated.entitlements',
    'properties' => mac_properties
  }
  mac_base_settings['CODE_SIGN_ENTITLEMENTS'] = 'Apps/macOS/HappyClawMac.generated.entitlements'
else
  mac_base_settings['CODE_SIGN_ENTITLEMENTS'] = 'Apps/macOS/HappyClawMac.entitlements'
end

Dir.mktmpdir('happyclaw-project-') do |dir|
  target_project_dir = ephemeral_out ? File.expand_path(project_out_dir) : root
  if ephemeral_out
    # Redirect synthesized entitlements (both root targets and targets introduced via `include`)
    # into target_project_dir and anchor relative configFiles / INFOPLIST_FILE to `root` so
    # ephemeral builds leave the git working tree untouched and compile cleanly from any directory.
    ephemeral_entitlements_dir = File.join(target_project_dir, 'generated-entitlements')
    FileUtils.mkdir_p(ephemeral_entitlements_dir)

    if spec['configFiles'].is_a?(Hash)
      spec['configFiles'].values.uniq.each do |cfg_rel|
        src_cfg = File.expand_path(cfg_rel, root)
        dst_cfg = File.join(target_project_dir, File.basename(cfg_rel))
        FileUtils.ln_sf(src_cfg, dst_cfg) if File.exist?(src_cfg) && src_cfg != dst_cfg
      end
      spec['configFiles'] = spec['configFiles'].transform_values { |p| File.basename(p) }
    end

    entitlement_targets = spec.fetch('targets').select { |_, t| t.is_a?(Hash) && t['entitlements'].is_a?(Hash) }.keys
    infoplist_by_target = {}
    spec.fetch('targets').each do |target_name, target_spec|
      plist = target_spec.is_a?(Hash) ? target_spec.dig('settings', 'base', 'INFOPLIST_FILE') : nil
      infoplist_by_target[target_name] = plist if plist.is_a?(String) && !plist.empty?
    end
    Array(spec['include']).each do |inc|
      inc_path = inc.is_a?(Hash) ? inc['path'] : inc.to_s
      inc_spec = YAML.load_file(inc_path)
      next unless inc_spec.is_a?(Hash) && inc_spec['targets'].is_a?(Hash)

      inc_spec['targets'].each do |target_name, target_spec|
        next unless target_spec.is_a?(Hash)

        entitlement_targets << target_name if target_spec['entitlements'].is_a?(Hash)
        plist = target_spec.dig('settings', 'base', 'INFOPLIST_FILE')
        infoplist_by_target[target_name] = plist if plist.is_a?(String) && !plist.empty?
      end
    end
    infoplist_by_target.each do |target_name, plist_rel|
      target_spec = (spec['targets'][target_name] ||= {})
      target_spec['settings'] ||= {}
      target_spec['settings']['base'] ||= {}
      target_spec['settings']['base']['INFOPLIST_FILE'] = File.expand_path(plist_rel, root)
    end
    entitlement_targets.uniq.each do |target_name|
      target_spec = (spec['targets'][target_name] ||= {})
      existing = target_spec['entitlements'].is_a?(Hash) ? target_spec['entitlements'] : {}
      entitlements_path = File.join(ephemeral_entitlements_dir, "#{target_name}.generated.entitlements")
      target_spec['entitlements'] = existing.merge('path' => entitlements_path)
      target_spec['settings'] ||= {}
      target_spec['settings']['base'] ||= {}
      target_spec['settings']['base']['CODE_SIGN_ENTITLEMENTS'] = entitlements_path
    end
  end
  path = File.join(dir, 'project.yml')
  File.write(path, YAML.dump(spec))
  abort 'XcodeGen generation failed' unless system('xcodegen', 'generate', '--spec', path, '--project', target_project_dir, '--project-root', root)
end
