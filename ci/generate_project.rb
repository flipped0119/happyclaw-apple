#!/usr/bin/env ruby
require 'yaml'
require 'tmpdir'
# Explicit YES only. Unset/NO must preserve the existing App-only signing path.
flags = { 'icloud' => ENV['HAPPYCLAW_ICLOUD_KVS'] == 'YES', 'apns' => ENV['HAPPYCLAW_APNS'] == 'YES', 'extensions' => ENV['HAPPYCLAW_SYSTEM_EXTENSIONS'] == 'YES' }
root = File.expand_path('..', __dir__)
properties = {}
properties['com.apple.developer.ubiquity-kvstore-identifier'] = '$(TeamIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID)' if flags['icloud']
properties['aps-environment'] = 'production' if flags['apns']
if flags['extensions']
  properties['com.apple.security.application-groups'] = ['$(HAPPYCLAW_APP_GROUP)']
  properties['keychain-access-groups'] = ['$(AppIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID).shared']
end
# XcodeGen can emit entitlements from YAML properties, including any combination of flags.
spec = YAML.load_file(File.join(root, 'project.yml'))
spec['include'] = [{ 'path' => File.join(root, 'Apps/iOS/default-entitlements.yml') }]
spec['include'] << { 'path' => File.join(root, 'Apps/iOS/system-extensions.yml') } if flags['extensions']
# The temporary spec uses --project-root so all paths remain relative to the repository.
spec['targets']['HappyClaw']['entitlements'] = { 'path' => 'Apps/iOS/HappyClaw.generated.entitlements', 'properties' => properties }
spec['targets']['HappyClaw']['settings']['base']['CODE_SIGN_ENTITLEMENTS'] = 'Apps/iOS/HappyClaw.generated.entitlements'
if flags['extensions']
  spec['targets']['HappyClaw']['settings']['base']['HAPPYCLAW_EXTENSIONS_ENABLED'] = 'YES'
  spec['targets']['HappyClaw']['settings']['base']['HAPPYCLAW_SHARED_APP_GROUP'] = '$(HAPPYCLAW_APP_GROUP)'
  spec['targets']['HappyClaw']['settings']['base']['HAPPYCLAW_SHARED_KEYCHAIN_GROUP'] = '$(AppIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID).shared'
end
Dir.mktmpdir('happyclaw-project-') do |dir|
  path = File.join(dir, 'project.yml')
  File.write(path, YAML.dump(spec))
  abort 'XcodeGen generation failed' unless system('xcodegen', 'generate', '--spec', path, '--project', root, '--project-root', root)
end
