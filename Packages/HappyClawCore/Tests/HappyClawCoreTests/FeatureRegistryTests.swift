import Foundation
import Testing
@testable import HappyClawCore

@Suite("FeatureRegistry")
struct FeatureRegistryTests {
    @Test("All primary workflow tabs have registered Web mapping descriptors")
    func allTabsHaveRegisteredDescriptors() {
        for tab in AppTab.allCases where tab != .platform {
            #expect(FeatureRegistry.descriptor(for: tab) != nil)
        }
    }

    @Test("All platform destinations have unique registered descriptors")
    func allPlatformDestinationsHaveUniqueRegisteredDescriptors() {
        for destination in PlatformDestination.allCases {
            #expect(FeatureRegistry.descriptor(for: destination) != nil)
        }
        let ids = FeatureRegistry.allFeatures.map(\.id)
        #expect(ids.count == Set(ids).count)
    }

    @Test("Default appearance matches HappyClaw Web Claude terracotta theme")
    func defaultAppearanceMatchesHappyClawWebDefault() {
        let prefs = AppearancePreferences()
        #expect(prefs.colorScheme == .orange)
        #expect(prefs.appearanceMode == .system)
        #expect(prefs.useAnthropicSerif == false)
    }

    @Test("Demo fixtures cover every HappyClaw platform domain")
    func demoFixturesCoverAllCoreDomains() {
        #expect(!HappyClawFixtures.workspaces.isEmpty)
        #expect(!HappyClawFixtures.agentProfiles.isEmpty)
        #expect(!HappyClawFixtures.automations.isEmpty)
        #expect(!HappyClawFixtures.workItems.isEmpty)
        #expect(!HappyClawFixtures.memories.isEmpty)
        #expect(!HappyClawFixtures.skills.isEmpty)
        #expect(!HappyClawFixtures.mcpServers.isEmpty)
        #expect(!HappyClawFixtures.plugins.isEmpty)
        #expect(!HappyClawFixtures.channels.isEmpty)
    }

    @Test("Independent light/dark theme preferences resolve correctly and preserve backwards compatibility")
    func separateLightDarkThemesAndCodePreferences() throws {
        var prefs = AppearancePreferences(
            colorScheme: .orange,
            separateLightDarkThemes: true,
            lightColorScheme: .paper,
            darkColorScheme: .midnight,
            wrapsCodeLines: true,
            codeFontSize: 15,
            brandAccentPreset: .cobalt
        )
        #expect(prefs.resolvedScheme(isDark: false) == .paper)
        #expect(prefs.resolvedScheme(isDark: true) == .midnight)

        prefs.separateLightDarkThemes = false
        #expect(prefs.resolvedScheme(isDark: false) == .orange)
        #expect(prefs.resolvedScheme(isDark: true) == .orange)

        // Legacy payload without new keys decodes safely with defaults
        let legacyJSON = #"{"colorScheme":"teal","appearanceMode":"dark","useAnthropicSerif":true}"#
        let decoded = try JSONDecoder().decode(AppearancePreferences.self, from: Data(legacyJSON.utf8))
        #expect(decoded.colorScheme == .teal)
        #expect(decoded.lightColorScheme == .teal)
        #expect(decoded.darkColorScheme == .teal)
        #expect(decoded.separateLightDarkThemes == false)
        #expect(decoded.wrapsCodeLines == false)
        #expect(decoded.codeFontSize == 13)
        #expect(decoded.brandAccentPreset == .themeDefault)
    }

    @Test("HCUserBubbleFoldPolicy folds long messages and keeps concise messages unfolded")
    func userBubbleFoldPolicy() {
        #expect(HCUserBubbleFoldPolicy.shouldFold("帮我看看这个报错") == false)
        #expect(HCUserBubbleFoldPolicy.shouldFold(String(repeating: "a", count: 321)) == true)
        #expect(HCUserBubbleFoldPolicy.shouldFold((1 ... 9).map { "line \($0)" }.joined(separator: "\n")) == true)
        #expect(HCUserBubbleFoldPolicy.shouldFold((1 ... 6).map { "line \($0)" }.joined(separator: "\n")) == false)
    }

    @Test("HCVoicePreferences and on-device ASR catalog build valid direct download URLs")
    func voicePreferencesAndCatalog() throws {
        let prefs = HCVoicePreferences()
        #expect(prefs.engine == .serverAuto)
        #expect(prefs.onDeviceModel == .senseVoiceSmallInt8)

        let mirrorURL = HCOnDeviceASRModel.senseVoiceSmallInt8.downloadURL(for: "model.int8.onnx", useMirror: true)
        let originURL = HCOnDeviceASRModel.paraformerZhSmallInt8.downloadURL(for: "tokens.txt", useMirror: false)
        #expect(mirrorURL?.host == "hf-mirror.com")
        #expect(originURL?.host == "huggingface.co")
    }
}
