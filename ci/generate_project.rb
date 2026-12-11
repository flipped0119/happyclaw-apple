#!/usr/bin/env ruby
# frozen_string_literal: true

Encoding.default_external = Encoding::UTF_8

require 'yaml'
require 'tmpdir'

# Explicit YES only. Unset/NO preserves the App-only signing path.
flags = {
  'icloud' => ENV['HAPPYCLAW_ICLOUD_KVS'] == 'YES',
  'apns' => ENV['HAPPYCLAW_APNS'] == 'YES',
  'extensions' => ENV['HAPPYCLAW_SYSTEM_EXTENSIONS'] == 'YES'
}

root = File.expand_path('..', __dir__)
project_out_dir = ENV['HAPPYCLAW_XCODEPROJ_DIR'].to_s.strip
ephemeral_out = !project_out_dir.empty? && File.expand_path(project_out_dir) != root
properties = {}
properties['com.apple.developer.ubiquity-kvstore-identifier'] = '$(TeamIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID)' if flags['icloud']
properties['aps-environment'] = 'production' if flags['apns']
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
base_settings['HAPPYCLAW_ICLOUD_KVS_ENABLED'] = flags['icloud'] ? 'YES' : 'NO'
base_settings['HAPPYCLAW_APNS_ENABLED'] = flags['apns'] ? 'YES' : 'NO'
if flags['extensions']
  base_settings['HAPPYCLAW_EXTENSIONS_ENABLED'] = 'YES'
  base_settings['HAPPYCLAW_SHARED_APP_GROUP'] = '$(HAPPYCLAW_APP_GROUP)'
  base_settings['HAPPYCLAW_SHARED_KEYCHAIN_GROUP'] = '$(DEVELOPMENT_TEAM).$(HAPPYCLAW_BUNDLE_ID).shared'
else
  base_settings['HAPPYCLAW_EXTENSIONS_ENABLED'] = 'NO'
end

Dir.mktmpdir('happyclaw-project-') do |dir|
  if ephemeral_out
    # Redirect synthesized entitlements (both root targets and targets introduced via `include`)
    # into the scratch directory so ephemeral verification leaves the git working tree untouched.
    entitlement_targets = spec.fetch('targets').select { |_, t| t.is_a?(Hash) && t['entitlements'].is_a?(Hash) }.keys
    Array(spec['include']).each do |inc|
      inc_path = inc.is_a?(Hash) ? inc['path'] : inc.to_s
      inc_spec = YAML.load_file(inc_path)
      next unless inc_spec.is_a?(Hash) && inc_spec['targets'].is_a?(Hash)

      inc_spec['targets'].each do |target_name, target_spec|
        entitlement_targets << target_name if target_spec.is_a?(Hash) && target_spec['entitlements'].is_a?(Hash)
      end
    end
    entitlement_targets.uniq.each do |target_name|
      target_spec = (spec['targets'][target_name] ||= {})
      existing = target_spec['entitlements'].is_a?(Hash) ? target_spec['entitlements'] : {}
      target_spec['entitlements'] = existing.merge('path' => File.join(dir, "#{target_name}.generated.entitlements"))
    end
  end
  target_project_dir = ephemeral_out ? File.expand_path(project_out_dir) : root
  path = File.join(dir, 'project.yml')
  File.write(path, YAML.dump(spec))
  abort 'XcodeGen generation failed' unless system('xcodegen', 'generate', '--spec', path, '--project', target_project_dir, '--project-root', root)
end
