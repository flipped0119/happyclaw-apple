import Foundation
import HappyClawCore
@testable import HappyClawFeatureSupport
import Testing

/// #116: the OpenAI-compatible, Doubao and on-device dictation engines were removed. Their Keychain
/// keys and downloaded models are cleaned up once at launch, and a stored retired engine loads as serverAuto.
@Suite("Retired voice engine cleanup")
struct RetiredVoiceEngineCleanupTests {
    private func makeDefaults() throws -> (UserDefaults, () -> Void) {
        let suite = "io.happyclaw.tests.voice-cleanup.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        return (defaults, { defaults.removePersistentDomain(forName: suite) })
    }

    @Test func deletesBothKeysAndModelsThenMarksDone() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        var deleted: [String] = []
        var modelRemovals = 0
        HCRetiredVoiceEngineCleanup.runIfNeeded(
            defaults: defaults,
            deleteSecret: { service, account in
                #expect(service == "io.happyclaw.apple.voice-secrets")
                deleted.append(account)
                return true
            },
            removeModelFiles: { modelRemovals += 1 }
        )
        #expect(deleted == ["openai_compatible_asr_api_key", "doubao_sauc_access_key"])
        #expect(modelRemovals == 1)
        #expect(defaults.bool(forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey))
    }

    @Test func secondLaunchDoesNothing() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        HCRetiredVoiceEngineCleanup.runIfNeeded(defaults: defaults, deleteSecret: { _, _ in true }, removeModelFiles: {})
        var calls = 0
        HCRetiredVoiceEngineCleanup.runIfNeeded(
            defaults: defaults,
            deleteSecret: { _, _ in calls += 1; return true },
            removeModelFiles: { calls += 1 }
        )
        #expect(calls == 0)
    }

    @Test func failedDeleteRetriesOnNextLaunch() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        HCRetiredVoiceEngineCleanup.runIfNeeded(
            defaults: defaults,
            deleteSecret: { _, account in account != "doubao_sauc_access_key" },
            removeModelFiles: {}
        )
        #expect(!defaults.bool(forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey))
        var retried: [String] = []
        HCRetiredVoiceEngineCleanup.runIfNeeded(
            defaults: defaults,
            deleteSecret: { _, account in retried.append(account); return true },
            removeModelFiles: {}
        )
        #expect(retried.count == 2)
        #expect(defaults.bool(forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey))
    }

    @MainActor
    @Test(arguments: ["openAICompatible", "doubaoSAUC", "onDeviceOffline"])
    func storedRetiredEngineLoadsAsServerAuto(raw: String) throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        // Skip the real Keychain in tests; the cleanup itself is covered above.
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let json = #"{"engine":"\#(raw)","language":"zh","promptHotwords":"HappyClaw"}"#
        defaults.set(Data(json.utf8), forKey: VoicePreferencesPersistence.defaultsKey)
        let prefs = VoicePreferencesPersistence.load(from: defaults)
        #expect(prefs.engine == .serverAuto)
        #expect(prefs.promptHotwords == "HappyClaw")
    }
}
