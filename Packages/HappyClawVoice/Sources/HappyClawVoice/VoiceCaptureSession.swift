import AVFoundation
import Foundation
import Speech

public enum VoiceInputFormat {
    /// 无麦克风或输入设备切换时，Apple 可能暂时提供零声道或零采样率。
    public static func isUsable(sampleRate: Double, channelCount: UInt32) -> Bool {
        sampleRate.isFinite && sampleRate > 0 && channelCount > 0
    }
}

public enum VoiceCaptureError: LocalizedError, Sendable {
    case invalidInputFormat
    case unavailableResampler
    case unavailableSystemDictation

    public var errorDescription: String? {
        switch self {
        case .invalidInputFormat: "当前麦克风输入格式暂不可用，请重试。"
        case .unavailableResampler: "无法创建 16kHz 重采样器"
        case .unavailableSystemDictation: "当前系统听写服务暂不可用。"
        }
    }
}

/// 单次录音或系统听写使用的硬件会话。状态变更在主线程；Tap 和识别回调不依赖主执行器。
@MainActor
public final class VoiceCaptureSession {
    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private let buffer = VoicePCM16Buffer()
    private let activateAudioSession: @MainActor () throws -> Void
    private let deactivateAudioSession: @MainActor () -> Void
    private var audioSessionActive = false
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    /// 录音会话类别等系统策略由宿主注入，采集、重采样和回调不依赖 App。
    public init(
        activateAudioSession: @escaping @MainActor () throws -> Void = {},
        deactivateAudioSession: @escaping @MainActor () -> Void = {}
    ) {
        self.activateAudioSession = activateAudioSession
        self.deactivateAudioSession = deactivateAudioSession
    }

    public nonisolated static func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    public nonisolated static func requestSystemDictationPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    public func startPCM16Recording(onLevel: @escaping @Sendable (Float) -> Void) throws {
        cancel()
        try startEngine { engine in
            try Self.installResampledTap(on: engine, buffer: buffer, onLevel: onLevel)
        }
    }

    public func finishPCM16Recording() -> Data? {
        stopEngine()
        return buffer.finish()
    }

    public func startSystemDictation(
        language: String,
        onLevel: @escaping @Sendable (Float) -> Void,
        onResult: @escaping @Sendable (String?, Bool, Bool) -> Void
    ) throws {
        cancel()
        let locale = language == "auto" ? Locale.current : Locale(identifier: language)
        let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else { throw VoiceCaptureError.unavailableSystemDictation }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        try startEngine { engine in
            try Self.installSystemDictationTap(on: engine, request: request, onLevel: onLevel)
        }
        recognitionRequest = request
        recognitionTask = Self.startRecognitionTask(recognizer: recognizer, request: request, onResult: onResult)
    }

    public func cancel() {
        stopEngine()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        buffer.discard()
    }

    private func startEngine(installTap: (AVAudioEngine) throws -> Void) throws {
        do {
            try activateAudioSession()
            audioSessionActive = true
            let engine = AVAudioEngine()
            self.engine = engine
            try installTap(engine)
            tapInstalled = true
            engine.prepare()
            try engine.start()
        } catch {
            stopEngine()
            throw error
        }
    }

    private func stopEngine() {
        if let engine {
            if engine.isRunning { engine.stop() }
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
        }
        engine = nil
        tapInstalled = false
        if audioSessionActive {
            audioSessionActive = false
            deactivateAudioSession()
        }
    }

    private nonisolated static func installResampledTap(
        on engine: AVAudioEngine,
        buffer: VoicePCM16Buffer,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard VoiceInputFormat.isUsable(sampleRate: format.sampleRate, channelCount: format.channelCount) else {
            throw VoiceCaptureError.invalidInputFormat
        }
        let rate = Double(VoicePCM16Buffer.sampleRate)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw VoiceCaptureError.unavailableResampler
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { pcm, _ in
            let desiredFrames = max(256, ceil(Double(pcm.frameLength) * rate / format.sampleRate) + 64)
            guard desiredFrames <= Double(AVAudioFrameCount.max),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(desiredFrames)) else { return }
            var error: NSError?
            var consumed = false
            converter.convert(to: output, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return pcm
            }
            guard error == nil, output.frameLength > 0, let channel = output.floatChannelData?.pointee else { return }
            let samples = UnsafeBufferPointer(start: channel, count: Int(output.frameLength))
            buffer.append(Array(samples))
            onLevel(Self.level(of: samples))
        }
    }

    private nonisolated static func level(of samples: UnsafeBufferPointer<Float>) -> Float {
        let sumSquares = samples.reduce(Float.zero) { $0 + $1 * $1 }
        let rms = sqrt(sumSquares / Float(max(1, samples.count)))
        let decibels = 20 * log10(max(rms, 0.0001))
        return max(0, min(1, (decibels + 50) / 45))
    }

    private nonisolated static func installSystemDictationTap(
        on engine: AVAudioEngine,
        request: SFSpeechAudioBufferRecognitionRequest,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard VoiceInputFormat.isUsable(sampleRate: format.sampleRate, channelCount: format.channelCount) else {
            throw VoiceCaptureError.invalidInputFormat
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { pcm, _ in
            request.append(pcm)
            if let channel = pcm.floatChannelData?.pointee, pcm.frameLength > 0 {
                onLevel(Self.level(of: UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength))))
            }
        }
    }

    private nonisolated static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onResult: @escaping @Sendable (String?, Bool, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            if let result {
                onResult(result.bestTranscription.formattedString, result.isFinal, false)
            } else if error != nil {
                onResult(nil, true, true)
            }
        }
    }
}
