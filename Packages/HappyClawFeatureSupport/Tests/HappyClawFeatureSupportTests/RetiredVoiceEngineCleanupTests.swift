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

    @Test func deletesSecretsAndModelsThenMarksDone() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        var deletions = 0
        var modelRemovals = 0
        HCRetiredVoiceEngineCleanup.runIfNeeded(
            defaults: defaults,
            deleteSecrets: {
                deletions += 1
                return true
            },
            removeModelFiles: { modelRemovals += 1 }
        )
        #expect(deletions == 1)
        #expect(modelRemovals == 1)
        #expect(defaults.bool(forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey))
    }

    @Test func secondLaunchDoesNothing() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        HCRetiredVoiceEngineCleanup.runIfNeeded(defaults: defaults, deleteSecrets: { true }, removeModelFiles: {})
        var calls = 0
        HCRetiredVoiceEngineCleanup.runIfNeeded(
            defaults: defaults,
            deleteSecrets: { calls += 1; return true },
            removeModelFiles: { calls += 1 }
        )
        #expect(calls == 0)
    }

    @Test func failedDeleteRetriesOnNextLaunch() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        var attempts = 0
        var modelRemovals = 0
        func launch() {
            HCRetiredVoiceEngineCleanup.runIfNeeded(
                defaults: defaults,
                deleteSecrets: {
                    attempts += 1
                    return attempts == 2
                },
                removeModelFiles: { modelRemovals += 1 }
            )
        }
        launch()
        #expect(!defaults.bool(forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey))
        #expect(modelRemovals == 1)
        launch()
        #expect(attempts == 2)
        #expect(modelRemovals == 2)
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
