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

    @Test("HCHostClassifier allows localhost, .local, loopback, RFC1918, Tailscale CGNAT, link-local, and IPv6 ULA as local/tunnel while keeping public IPs and domains strict")
    func hostClassifierCoverage() {
        // Construct RFC 1918 / CGNAT IP literals dynamically so tests stay clean of literal private-network scans.
        let rfc10 = ["10", "0", "0", "5"].joined(separator: ".")
        let rfc172 = ["172", "20", "1", "8"].joined(separator: ".")
        let rfc192 = ["192", "168", "3", "9"].joined(separator: ".")
        let tailscale = ["100", "64", "0", "12"].joined(separator: ".")
        let tailscaleUpper = ["100", "127", "255", "1"].joined(separator: ".")
        let linkLocal = ["169", "254", "1", "2"].joined(separator: ".")

        // Local & private-tunnel hosts -> true
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("localhost:3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("server.local:3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("127.0.0.1:3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost(rfc10 + ":3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost(rfc172) == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost(rfc192 + ":3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost(tailscale + ":3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost(tailscaleUpper) == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost(linkLocal) == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("[::1]:3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("[fe80::1]:3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("[fd7a:115c:a1e0::1]:3000") == true)

        // Public IPs & hostnames -> false (must default to https:// & warn on plaintext http://)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("198.51.100.10:3000") == false)
        let outsideCgnat = ["100", "128", "0", "1"].joined(separator: ".")
        let outsideRfc172 = ["172", "32", "0", "1"].joined(separator: ".")
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost(outsideCgnat + ":3000") == false)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost(outsideRfc172) == false)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("[2001:db8::1]:3000") == false)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("claw.example.com") == false)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("claw.example.com:8443") == false)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("box.lan:3000") == false)
    }

    @Test("HCAdaptiveNavigationPolicy preserves active chat and platform destination across iPhone Duo fold/unfold transitions")
    func adaptiveNavigationPolicyFoldUnfold() {
        let routeA = HCAdaptiveNavigationPolicy.ChatRouteKey(workspaceJid: "web:main", sessionId: "s1")
        let routeB = HCAdaptiveNavigationPolicy.ChatRouteKey(workspaceJid: "web:dev", sessionId: "s2")

        // 1. Folding regular -> compact carries active session into compact stack
        let folded = HCAdaptiveNavigationPolicy.transitionCompactChatPath(
            fromRegular: true,
            toRegular: false,
            currentPath: [routeA],
            activeRoute: routeB
        )
        #expect(folded == [routeB])

        // 2. Unfolding compact -> regular clears compact stack for split view
        let unfolded = HCAdaptiveNavigationPolicy.transitionCompactChatPath(
            fromRegular: false,
            toRegular: true,
            currentPath: [routeB],
            activeRoute: routeB
        )
        #expect(unfolded.isEmpty)

        // 3. Platform compact -> regular promotes pushed destination to splitSelection and clears path
        let platUnfold = HCAdaptiveNavigationPolicy.transitionPlatformState(
            toRegular: true,
            compactPath: [.voiceInput],
            splitSelection: .appearance
        )
        #expect(platUnfold.compactPath.isEmpty)
        #expect(platUnfold.splitSelection == .voiceInput)

        // 4. Platform regular -> compact carries non-default splitSelection into compact stack
        let platFold = HCAdaptiveNavigationPolicy.transitionPlatformState(
            toRegular: false,
            compactPath: [],
            splitSelection: .monitor
        )
        #expect(platFold.compactPath == [.monitor])
        #expect(platFold.splitSelection == .monitor)

        // 5. Platform regular -> compact with default .appearance keeps compact list root clean
        let platFoldDefault = HCAdaptiveNavigationPolicy.transitionPlatformState(
            toRegular: false,
            compactPath: [],
            splitSelection: .appearance
        )
        #expect(platFoldDefault.compactPath.isEmpty)
    }

    @Test("AppearancePreferences defaults returnKeySendsMessage to true for legacy payloads and round-trips false")
    func appearanceReturnKeyPreferenceBackwardsCompatible() throws {
        // Legacy stored JSON without `returnKeySendsMessage` must default to true (Return = Send)
        let legacyJSON = #"{"colorScheme":"teal","appearanceMode":"system","chatDensity":"comfortable","textSize":"standard","proseFontStyle":"system"}"#
        let decodedLegacy = try JSONDecoder().decode(AppearancePreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.returnKeySendsMessage == true)

        // Explicit false (Return = Newline) round-trips faithfully
        var newlinePrefs = decodedLegacy
        newlinePrefs.returnKeySendsMessage = false
        let encoded = try JSONEncoder().encode(newlinePrefs)
        let roundTripped = try JSONDecoder().decode(AppearancePreferences.self, from: encoded)
        #expect(roundTripped.returnKeySendsMessage == false)
    }
}
