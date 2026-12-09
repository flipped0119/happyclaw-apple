import Foundation
import Testing
@testable import HappyClawVoice

@Suite("语音录音缓冲")
struct VoicePCM16BufferTests {
    @Test("音频 Tap 只接受非零声道和正的有限采样率")
    func invalidHardwareFormatsAreRejected() {
        #expect(VoiceInputFormat.isUsable(sampleRate: 48_000, channelCount: 2))
        #expect(!VoiceInputFormat.isUsable(sampleRate: 48_000, channelCount: 0))
        for invalid: Double in [0, -48_000, .nan, .infinity] {
            #expect(!VoiceInputFormat.isUsable(sampleRate: invalid, channelCount: 1))
        }
    }

    @Test("宿主未能激活录音会话时，不接触音频引擎；取消仍安全")
    @MainActor
    func activationFailureDoesNotCreateAudioEngine() {
        struct ActivationFailed: Error {}
        var activations = 0
        var deactivations = 0
        let capture = VoiceCaptureSession(activateAudioSession: {
            activations += 1
            throw ActivationFailed()
        }, deactivateAudioSession: {
            deactivations += 1
        })

        capture.cancel()
        #expect(activations == 0)
        #expect(throws: ActivationFailed.self) {
            try capture.startPCM16Recording(onLevel: { _ in })
        }
        capture.cancel()
        #expect(activations == 1)
        #expect(deactivations == 0)
    }

    @Test("保留顺序，跨过上限的 Tap 回调也不会超配额")
    func recordingProducesOneBoundedWAV() throws {
        let buffer = VoicePCM16Buffer(capacity: 1_600)
        buffer.append(Array(repeating: 0.25, count: 1_000))
        buffer.append(Array(repeating: -0.25, count: 800))

        let wav = try #require(buffer.finish())
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(wav.count == 44 + 1_600 * 2)
        #expect(wav.dropFirst(44).prefix(2).last == 31)
        #expect(wav.suffix(2).last == 224)
        #expect(buffer.finish() == nil)
    }

    @Test("过短或被取消的录音不会留下供下一次发送的音频")
    func shortAndDiscardedCapturesAreNotUploaded() {
        let buffer = VoicePCM16Buffer()
        buffer.append(Array(repeating: 0, count: 1_599))
        #expect(buffer.finish() == nil)
        buffer.append([0.5])
        #expect(buffer.finish() == nil)

        buffer.append(Array(repeating: 0.5, count: 1_600))
        buffer.discard()
        #expect(buffer.finish() == nil)
    }
}
