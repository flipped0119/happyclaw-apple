import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

private struct MultiplatformFixTestCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Multiplatform UI & Extension Fixes", .serialized)
@MainActor
struct MultiplatformUIFixTests {
    private func makeStore(suiteName: String) throws -> (store: AppStore, defaults: UserDefaults) {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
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

    @Test func sharedPreferencesPropagateBetweenRootAndWindowStores() throws {
        let suite = "multiplatform-prefs-\(UUID().uuidString)"
        let (owner, defaults) = try makeStore(suiteName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(owner.preferredWindowStore == nil)

        let window1 = owner.makeWindowStore()
        #expect(owner.preferredWindowStore === window1)

        // Mutating preferences on the root store (e.g. macOS Settings ⌘,) immediately updates live windows.
        owner.appearance.colorScheme = .teal
        owner.appearance.appearanceMode = .dark
        owner.voicePreferences.engine = .appleSystem
        owner.voicePreferences.language = "en"
        owner.hapticsEnabled = false

        #expect(window1.appearance.colorScheme == .teal)
        #expect(window1.appearance.appearanceMode == .dark)
        #expect(window1.voicePreferences.engine == .appleSystem)
        #expect(window1.voicePreferences.language == "en")
        #expect(window1.hapticsEnabled == false)

        // Mutating preferences on a child window propagates back to root and to newly created windows
        // without `makeWindowStore()` clobbering shared preferences during init even if defaults are reset.
        window1.appearance.colorScheme = .porcelain
        window1.voicePreferences.language = "auto"
        window1.hapticsEnabled = true
        defaults.removeObject(forKey: AppStore.appearanceDefaultsKey)
        defaults.removeObject(forKey: AppStore.hapticsEnabledKey)
        defaults.removeObject(forKey: AppStore.voicePreferencesDefaultsKey)

        let window2 = owner.makeWindowStore()
        #expect(owner.preferredWindowStore === window2)
        #expect(owner.appearance.colorScheme == .porcelain)
        #expect(owner.voicePreferences.engine == .appleSystem)
        #expect(owner.voicePreferences.language == "auto")
        #expect(owner.hapticsEnabled == true)
        #expect(window2.appearance.colorScheme == .porcelain)
        #expect(window2.voicePreferences.engine == .appleSystem)
        #expect(window2.voicePreferences.language == "auto")
        #expect(window2.hapticsEnabled == true)
    }

    @Test func pendingSystemRouteIsSharedBetweenRootAndWindowStores() throws {
        let suite = "multiplatform-route-\(UUID().uuidString)"
        let (owner, defaults) = try makeStore(suiteName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let route = HCSystemRoute.session(workspace: "web:home", id: "session-42")
        owner.pendingSystemRoute = route

        let window = owner.makeWindowStore()
        #expect(window.pendingSystemRoute == route)

        window.pendingSystemRoute = nil
        #expect(owner.pendingSystemRoute == nil)
    }

    @Test func apnsPushCenterBuffersDeepLinkUntilHandlerAttaches() throws {
        let suite = "multiplatform-apns-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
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

    @Test func automationEditorParsesFractionalAndStandardISO8601RunAt() throws {
        let fractionalUTC = try #require(AutomationEditorView.parseRunAt("2026-12-08T09:30:00.000Z"))
        let standardUTC = try #require(AutomationEditorView.parseRunAt("2026-12-08T09:30:00Z"))
        #expect(abs(fractionalUTC.timeIntervalSince(standardUTC)) < 0.001)

        let fractionalOffset = try #require(AutomationEditorView.parseRunAt("2026-12-08T17:30:00.500+08:00"))
        #expect(abs(fractionalOffset.timeIntervalSince(standardUTC) - 0.5) < 0.001)

        #expect(AutomationEditorView.parseRunAt(nil) == nil)
        #expect(AutomationEditorView.parseRunAt("") == nil)
        #expect(AutomationEditorView.parseRunAt("not-a-timestamp") == nil)
    }
}
