import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures
import HappyClawFeatureSupport

private struct MultiplatformFixTestCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Multiplatform UI & Extension Fixes", .serialized)
@MainActor
struct MultiplatformUIFixTests {
    private func makeStore(suiteName: String) throws -> (store: AppStore, defaults: UserDefaults) {
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: MultiplatformFixTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        return (store, defaults)
    }

    @Test func sharedPreferencesPropagateBetweenEnvironmentAndSceneSessions() throws {
        let suite = "multiplatform-prefs-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = AppEnvironment(
            keychain: MultiplatformFixTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let session = env.enterDemoSession()
        let window1 = env.makeSceneSession()
        #expect(window1.accountSession === session)
        #expect(window1.store === session.store)

        // Mutating preferences on the shared store (e.g. macOS Settings ⌘,) immediately updates live windows.
        session.store.sharedData.preferences.appearance.colorScheme = .teal
        session.store.sharedData.preferences.appearance.appearanceMode = .dark
        env.voicePreferences.engine = .appleSystem
        env.voicePreferences.language = "en"
        session.store.sharedData.preferences.hapticsEnabled = false

        #expect(window1.store.sharedData.preferences.appearance.colorScheme == .teal)
        #expect(window1.store.sharedData.preferences.appearance.appearanceMode == .dark)
        #expect(window1.environment.voicePreferences.engine == .appleSystem)
        #expect(window1.environment.voicePreferences.language == "en")
        #expect(window1.store.sharedData.preferences.hapticsEnabled == false)

        // Opening a second window shares the same AccountSession and never clobbers shared preferences.
        window1.store.sharedData.preferences.appearance.colorScheme = .porcelain
        window1.environment.voicePreferences.language = "auto"
        window1.store.sharedData.preferences.hapticsEnabled = true
        defaults.removeObject(forKey: PreferencesStore.appearanceDefaultsKey)
        defaults.removeObject(forKey: PreferencesStore.hapticsEnabledKey)
        defaults.removeObject(forKey: VoicePreferencesPersistence.defaultsKey)

        let window2 = env.makeSceneSession()
        #expect(window2 !== window1)
        #expect(window2.accountSession === session)
        #expect(window2.store === window1.store)
        #expect(window2.store.sharedData.preferences === env.preferences)
        #expect(env.appearance.colorScheme == .porcelain)
        #expect(window2.store.sharedData.preferences.appearance.colorScheme == .porcelain)
        #expect(window2.environment.voicePreferences.engine == .appleSystem)
        #expect(window2.environment.voicePreferences.language == "auto")
        #expect(window2.store.sharedData.preferences.hapticsEnabled == true)

        // Mutating environment-level appearance updates both live scenes and survives session close.
        env.appearance.colorScheme = .teal
        #expect(window1.store.sharedData.preferences.appearance.colorScheme == .teal)
        #expect(window2.store.sharedData.preferences.appearance.colorScheme == .teal)
        _ = env.closeCurrentSession(reason: .cancelled)
        #expect(env.activeStore.sharedData.preferences === env.preferences)
        #expect(env.activeStore.sharedData.preferences.appearance.colorScheme == .teal)
        #expect(env.voicePreferences.engine == .appleSystem)
        #expect(env.voicePreferences.language == "auto")
        env.voicePreferences.promptHotwords = "Swift"
        #expect(VoicePreferencesPersistence.load(from: defaults) == env.voicePreferences)
    }

    @Test func pendingSystemRouteIsSharedBetweenEnvironmentAndSceneSessions() throws {
        let suite = "multiplatform-route-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = AppEnvironment(
            keychain: MultiplatformFixTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let route = HCSystemRoute.session(workspace: "web:home", id: "session-42")
        env.sceneRegistry.enqueuePendingRoute(route, accountSessionID: nil)

        let window = env.makeSceneSession()
        #expect(window.environment.sceneRegistry.pendingRouteEntry?.route == route)
        #expect(window.environment.sceneRegistry.pendingRouteEntry?.accountSessionID == nil)

        _ = env.sceneRegistry.takePendingRoute()
        #expect(env.sceneRegistry.pendingRoute == nil)
    }

    @Test func apnsPushCenterBuffersDeepLinkUntilHandlerAttaches() throws {
        let suite = "multiplatform-apns-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let center = APNsPushCenter(userDefaults: defaults, infoDictionaryProvider: { [:] })
        let coldTarget = PushDeepLinkTarget(workspaceJid: "web:ws-1", sessionId: "sess-1")

        // Received during cold launch before AppStore attaches onDeepLinkTapped.
        center.handleDeepLinkTarget(coldTarget)
        #expect(center.pendingDeepLinkTarget == coldTarget)

        var delivered: [PushDeepLinkTarget] = []
        center.onDeepLinkTapped = { target in
            delivered.append(target)
        }
        #expect(delivered == [coldTarget])
        #expect(center.pendingDeepLinkTarget == nil)

        // Re-assigning the callback must not replay an already-flushed target.
        var secondDeliveries: [PushDeepLinkTarget] = []
        center.onDeepLinkTapped = { target in
            secondDeliveries.append(target)
        }
        #expect(secondDeliveries.isEmpty)

        // Subsequent taps deliver immediately without buffering.
        let warmTarget = PushDeepLinkTarget(workspaceJid: "web:ws-2", sessionId: nil)
        center.handleDeepLinkTarget(warmTarget)
        #expect(secondDeliveries == [warmTarget])
        #expect(center.pendingDeepLinkTarget == nil)

        // Payload extraction supports both workspaceJid/sessionId and chatJid/agentId keys.
        #expect(
            APNsPushCenter.parseDeepLinkTarget(from: ["workspaceJid": "web:a", "sessionId": "s1"])
                == PushDeepLinkTarget(workspaceJid: "web:a", sessionId: "s1")
        )
        #expect(
            APNsPushCenter.parseDeepLinkTarget(from: ["chatJid": "web:b", "agentId": "s2"])
                == PushDeepLinkTarget(workspaceJid: "web:b", sessionId: "s2")
        )
        #expect(APNsPushCenter.parseDeepLinkTarget(from: ["workspaceJid": ""]) == nil)
        #expect(APNsPushCenter.parseDeepLinkTarget(from: [:]) == nil)
    }

    @Test func streamingMarkdownBypassesLRUCacheAndInlineMathMatchesAccurately() throws {
        ParsedTextCaches.removeAll()
        #expect(MarkdownReader.cachedEntryCount == 0)
        #expect(InlineMarkdown.cachedEntryCount == 0)

        let settledDoc = "# Settled Heading\n\nThis is a settled message with **bold**."
        let settledInline = "Settled inline **bold** and `code`"

        let settledBlocks = MarkdownReader.parse(settledDoc, cacheResult: true)
        let settledAttr = try #require(InlineMarkdown.attributed(settledInline, cacheResult: true))
        #expect(!settledBlocks.isEmpty)
        #expect(String(settledAttr.characters).contains("Settled inline"))
        #expect(MarkdownReader.cachedEntryCount == 1)
        #expect(InlineMarkdown.cachedEntryCount == 1)

        // Simulate 600 transient streaming prefixes exceeding the 512-entry LRU capacity.
        for step in 1...600 {
            let prefix = "Streaming token prefix #\(step) with **partial** content"
            let blocks = MarkdownReader.parse(prefix, cacheResult: false)
            #expect(blocks.count == 1)
            let attr = InlineMarkdown.attributed(prefix, cacheResult: false)
            #expect(attr != nil)
        }

        // Neither global LRU cache was polluted or evicted by uncached streaming parses.
        #expect(MarkdownReader.cachedEntryCount == 1)
        #expect(InlineMarkdown.cachedEntryCount == 1)

        // Inline math detection using precompiled regex.
        #expect(MarkdownReader.containsInlineMath("Euler's identity $e^{i\\pi} + 1 = 0$ holds"))
        #expect(MarkdownReader.containsInlineMath(#"Inline \(a^2 + b^2 = c^2\) formula"#))
        #expect(!MarkdownReader.containsInlineMath("Plain prose without any formulas"))
        #expect(!MarkdownReader.containsInlineMath(#"Escaped price \$5 and \$10"#))
        #expect(!MarkdownReader.containsInlineMath("Dollar across\n$new\nline$"))
    }

}
