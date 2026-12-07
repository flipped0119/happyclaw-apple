#!/usr/bin/env ruby
# frozen_string_literal: true

Encoding.default_external = Encoding::UTF_8

require 'yaml'
require 'tmpdir'

# Explicit YES only. Unset/NO preserves the App-only signing path.
flags = {
  'icloud' => ENV['HAPPYCLAW_ICLOUD_KVS'] == 'YES',
  'apns' => ENV['HAPPYCLAW_APNS'] == 'YES',
  'extensions' => ENV['HAPPYCLAW_SYSTEM_EXTENSIONS'] == 'YES',
  'live_activities' => ENV['HAPPYCLAW_SYSTEM_EXTENSIONS'] == 'YES' || ENV['HAPPYCLAW_LIVE_ACTIVITIES'] == 'YES',
  'watch' => ENV['HAPPYCLAW_WATCH_APP'] == 'YES'
}

root = File.expand_path('..', __dir__)
properties = {}
properties['com.apple.developer.ubiquity-kvstore-identifier'] = '$(TeamIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID)' if flags['icloud']
properties['aps-environment'] = 'production' if flags['apns']
# When `flags['extensions']` is enabled, `Apps/iOS/system-extensions.yml` is included below
# and declares `com.apple.security.application-groups` and `keychain-access-groups`.
# Do not re-declare those array properties here: XcodeGen concatenates arrays across
# included specs and the root spec, which would duplicate entries in the generated plist.

# XcodeGen merges target dependencies across `include` entries; keep `system-extensions.yml`
# and `live-activities.yml` mutually exclusive so `HappyClawWidgets` is defined exactly once.
spec = YAML.load_file(File.join(root, 'project.yml'))
includes = [{ 'path' => File.join(root, 'Apps/iOS/default-entitlements.yml') }]
if flags['extensions']
  includes << { 'path' => File.join(root, 'Apps/iOS/system-extensions.yml') }
elsif flags['live_activities']
  includes << { 'path' => File.join(root, 'Apps/iOS/live-activities.yml') }
end
includes << { 'path' => File.join(root, 'Apps/iOS/watch-companion.yml') } if flags['watch']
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
base_settings['HAPPYCLAW_LIVE_ACTIVITIES_ENABLED'] = flags['live_activities'] ? 'YES' : 'NO'
base_settings['HAPPYCLAW_WATCH_ENABLED'] = flags['watch'] ? 'YES' : 'NO'
if flags['extensions']
  base_settings['HAPPYCLAW_EXTENSIONS_ENABLED'] = 'YES'
  base_settings['HAPPYCLAW_SHARED_APP_GROUP'] = '$(HAPPYCLAW_APP_GROUP)'
  base_settings['HAPPYCLAW_SHARED_KEYCHAIN_GROUP'] = '$(DEVELOPMENT_TEAM).$(HAPPYCLAW_BUNDLE_ID).shared'
else
  base_settings['HAPPYCLAW_EXTENSIONS_ENABLED'] = 'NO'
end

Dir.mktmpdir('happyclaw-project-') do |dir|
  path = File.join(dir, 'project.yml')
  File.write(path, YAML.dump(spec))
  abort 'XcodeGen generation failed' unless system('xcodegen', 'generate', '--spec', path, '--project', root, '--project-root', root)
end
