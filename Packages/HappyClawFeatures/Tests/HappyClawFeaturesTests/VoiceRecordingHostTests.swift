import Testing
@testable import HappyClawFeatures

@MainActor
struct VoiceRecordingHostTests {
    @Test("录音宿主可使用默认配置，或覆盖权限与录音会话策略")
    func voiceHostSupportsDefaultAndInjectedPolicy() async throws {
        let defaultHost = HCVoiceRecordingHost(requestMicrophonePermission: nil)
        #expect(!defaultHost.supportsSystemDictation)
        try defaultHost.activateAudioSession()
        defaultHost.deactivateAudioSession()

        var calls: [String] = []
        let injectedHost = HCVoiceRecordingHost(
            supportsSystemDictation: true,
            requestMicrophonePermission: {
                calls.append("permission")
                return true
            },
            activateAudioSession: { calls.append("activate") },
            deactivateAudioSession: { calls.append("deactivate") }
        )
        #expect(calls.isEmpty)
        #expect(injectedHost.supportsSystemDictation)
        #expect(await injectedHost.requestMicrophonePermission())
        try injectedHost.activateAudioSession()
        injectedHost.deactivateAudioSession()
        #expect(calls == ["permission", "activate", "deactivate"])
    }
}
