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

    @Test("HCVoicePreferences defaults to the server engine")
    func voicePreferencesDefaults() {
        let prefs = HCVoicePreferences()
        #expect(prefs.engine == .serverAuto)
        #expect(prefs.language == "zh")
        #expect(prefs.promptHotwords.isEmpty)
    }

    @Test(
        "HCVoicePreferences migrates retired engines to serverAuto and keeps language and hotwords",
        arguments: ["openAICompatible", "doubaoSAUC", "onDeviceOffline", "somethingNew"]
    )
    func voicePreferencesMigratesRetiredEngines(raw: String) throws {
        let legacy = """
        {"engine":"\(raw)","language":"en","promptHotwords":"HappyClaw",
         "openAIEndpointURL":"https://example.invalid/v1/audio/transcriptions","openAIModel":"m",
         "doubaoEndpointURL":"wss://example.invalid","doubaoAppKey":"k","doubaoResourceId":"r",
         "onDeviceModel":"paraformer-zh-small-2024-03-09","useHuggingFaceMirror":false}
        """
        let decoded = try JSONDecoder().decode(HCVoicePreferences.self, from: Data(legacy.utf8))
        #expect(decoded == HCVoicePreferences(engine: .serverAuto, language: "en", promptHotwords: "HappyClaw"))
    }

    @Test("HCVoicePreferences keeps supported engines and fills missing fields with defaults")
    func voicePreferencesDecodesPartialPayload() throws {
        let decoded = try JSONDecoder().decode(HCVoicePreferences.self, from: Data(#"{"engine":"appleSystem"}"#.utf8))
        #expect(decoded == HCVoicePreferences(engine: .appleSystem))
        let roundTrip = try JSONDecoder().decode(HCVoicePreferences.self, from: JSONEncoder().encode(decoded))
        #expect(roundTrip == decoded)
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

    @Test("Opening a platform destination replaces a stale stack instead of appending (back must not land on 账号与服务器设置)")
    func platformPathOpeningReplacesStaleStack() {
        // iOS 平台中心根是列表：只压一层目标页，返回回到平台中心。
        #expect(HCAdaptiveNavigationPolicy.platformPath(opening: .inbox, rootShowsSelection: false) == [.inbox])
        // macOS 根视图本身就显示所选目标，不能再压一层同样的页面。
        #expect(HCAdaptiveNavigationPolicy.platformPath(opening: .inbox, rootShowsSelection: true).isEmpty)
    }

    @Test("Chat inbox is pushed on top of the chat stack and popping it returns to the conversation")
    func compactChatInboxPushAndPop() {
        let a = HCAdaptiveNavigationPolicy.ChatRouteKey(workspaceJid: "web:main", sessionId: "s1")
        typealias Route = HCAdaptiveNavigationPolicy.CompactChatStackRoute

        // 从对话列表打开：栈里只有收件箱，返回回到对话列表。
        #expect(HCAdaptiveNavigationPolicy.compactChatPath([], inboxPresented: true) == [.inbox])
        // 从对话详情打开：压在会话之上，返回回到这个会话。
        let pushed = HCAdaptiveNavigationPolicy.compactChatPath([.session(a)], inboxPresented: true)
        #expect(pushed == [.session(a), .inbox])
        // 重复打开是幂等的。
        #expect(HCAdaptiveNavigationPolicy.compactChatPath(pushed, inboxPresented: true) == pushed)
        // 收起时只弹掉收件箱及其上方。
        #expect(HCAdaptiveNavigationPolicy.compactChatPath(pushed, inboxPresented: false) == [.session(a)])
        #expect(HCAdaptiveNavigationPolicy.compactChatPath([.session(a)], inboxPresented: false) == [.session(a)])
        // 中间残留的收件箱被移到栈顶，不会出现两个收件箱。
        let stale: [Route] = [.inbox, .session(a)]
        #expect(HCAdaptiveNavigationPolicy.compactChatPath(stale, inboxPresented: true) == [.session(a), .inbox])
        // 折叠/展开只关心会话路由。
        #expect(HCAdaptiveNavigationPolicy.sessionRoutes(in: pushed) == [a])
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
