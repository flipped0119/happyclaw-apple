import Foundation
import Observation
import HappyClawCore
import HappyClawKit

#if os(iOS)
import AVFoundation
import Speech
#elseif os(macOS)
import AVFoundation
#endif

/// Multi-engine speech-to-text dictation controller with live audio level metering
/// and 16kHz mono PCM resampling. Supports:
/// 1. HappyClaw Server ASR proxy (`POST /api/audio/transcribe`, e.g. local Qwen3-ASR 1.7B)
/// 2. Custom OpenAI-compatible `/v1/audio/transcriptions` (SiliconFlow SenseVoice, Groq, OpenAI)
/// 3. ByteDance Doubao Streaming ASR 2.0 (SAUC WebSocket v3 real-time partials)
/// 4. On-device offline open-source `sherpa-onnx` models (SenseVoice-Small / Paraformer-ZH, downloaded on demand)
/// 5. Native Apple `SFSpeechRecognizer` fallback
@MainActor
@Observable
final class ComposerVoiceDictation {
    enum State: Equatable {
        case idle
        case starting
        case recording
        case transcribing
    }

    private var operationID = UUID()
    private var identityGeneration: UUID?
    private var sessionKey: String?
    var state: State = .idle
    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }
    var errorMessage: String?
    var audioLevel: Float = 0
    var elapsedSeconds: Int = 0
    var activeEngineBadge: String = ""

    #if os(iOS) || os(macOS)
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private let sampleBuffer = ThreadSafeSampleBuffer()
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var activeEngineMode: HCVoiceEngine = .serverAuto
    @ObservationIgnored private var baseDraftPrefix: String = ""
    @ObservationIgnored private var doubaoClient: DoubaoStreamingASRClient?
    @ObservationIgnored private var doubaoChunkTask: Task<Void, Never>?
    @ObservationIgnored private var latestDoubaoTranscript: String = ""
    @ObservationIgnored private weak var activeStore: AppStore?
    @ObservationIgnored private var onTextUpdateHandler: (@MainActor (String) -> Void)?
    #endif

    #if os(iOS)
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    #endif

    func toggle(
        store: AppStore,
        currentText: String,
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) {
        switch state {
        case .recording:
            Task { @MainActor in
                await finishRecordingAndTranscribe()
            }
        case .transcribing, .starting:
            cancel()
        case .idle:
            state = .starting
            let operation = operationID
            Task { @MainActor in
                guard operationID == operation else { return }
                await start(store: store, currentText: currentText, onTextUpdate: onTextUpdate)
            }
        }
    }

    func cancel() {
        operationID = UUID()
        #if os(iOS) || os(macOS)
        stopAudioCaptureHardware()
        timerTask?.cancel()
        timerTask = nil
        doubaoChunkTask?.cancel()
        doubaoChunkTask = nil
        if let client = doubaoClient {
            doubaoClient = nil
            Task { _ = await client.finishAndClose() }
        }
        #if os(iOS)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        #endif
        activeStore = nil
        onTextUpdateHandler = nil
        sampleBuffer.clear()
        audioLevel = 0
        elapsedSeconds = 0
        state = .idle
        activeEngineBadge = ""
        #endif
    }

    private func start(
        store: AppStore,
        currentText: String,
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) async {
        #if os(iOS) || os(macOS)
        let operation = operationID
        identityGeneration = store.loginGeneration
        sessionKey = store.activeSessionKey
        errorMessage = nil
        activeStore = store
        onTextUpdateHandler = onTextUpdate

        let granted = await requestMicrophonePermission()
        guard isCurrentOperation(operation) else { return }
        guard granted else {
            state = .idle
            errorMessage = "请在系统设置中允许 HappyClaw 访问麦克风。"
            return
        }

        let resolvedMode = await resolveEffectiveEngine(store: store)
        guard isCurrentOperation(operation) else { return }
        activeEngineMode = resolvedMode
        activeEngineBadge = badgeLabel(for: resolvedMode, store: store)
        baseDraftPrefix = currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : "\(currentText) "
        latestDoubaoTranscript = ""

        switch resolvedMode {
        case .appleSystem:
            #if os(iOS)
            await startAppleSystemDictation(onTextUpdate: onTextUpdate)
            #else
            errorMessage = "macOS 端请选择服务端、OpenAI 兼容、豆包 2.0 或端侧离线模型进行语音识别。"
            #endif

        case .doubaoSAUC:
            await startDoubaoStreaming(store: store, onTextUpdate: onTextUpdate)

        case .serverAuto, .openAICompatible, .onDeviceOffline:
            await startPCM16Recording()
        }
        if isCurrentOperation(operation), state == .starting { state = .idle }
        #endif
    }

    private func isCurrentOperation(_ operation: UUID) -> Bool {
        #if os(iOS) || os(macOS)
        return operationID == operation && activeStore?.loginGeneration == identityGeneration
            && activeStore?.activeSessionKey == sessionKey
        #else
        return false
        #endif
    }

    private func resolveEffectiveEngine(store: AppStore) async -> HCVoiceEngine {
        let preferred = store.voicePreferences.engine
        if preferred != .serverAuto {
            return preferred
        }
        // Smart auto routing:
        // 1. HappyClaw Server ASR proxy (e.g. local Qwen3-ASR 1.7B) when configured
        if !store.isDemoMode {
            if !store.serverAudioTranscribeStatus.configured {
                await store.refreshServerAudioTranscribeStatus()
            }
            if store.serverAudioTranscribeStatus.configured {
                return .serverAuto
            }
        }
        // 2. Downloaded on-device open-source model if installed
        let offlineModel = store.voicePreferences.onDeviceModel
        if OnDeviceASRRecognizer.isRuntimeAvailable,
           await OnDeviceASRModelStore.shared.isInstalled(modelId: offlineModel.id, requiredFiles: offlineModel.requiredFiles) {
            return .onDeviceOffline
        }
        // 3. Fallback to Apple system dictation
        return .appleSystem
    }

    private func badgeLabel(for mode: HCVoiceEngine, store: AppStore) -> String {
        switch mode {
        case .serverAuto:
            let model = store.serverAudioTranscribeStatus.model ?? "Qwen3-ASR"
            return "服务端 · \(model)"
        case .openAICompatible:
            let tail = store.voicePreferences.openAIModel.split(separator: "/").last.map(String.init) ?? "ASR"
            return tail
        case .doubaoSAUC:
            return "豆包 2.0 流式"
        case .onDeviceOffline:
            switch store.voicePreferences.onDeviceModel {
            case .senseVoiceSmallInt8: return "端侧 SenseVoice"
            case .paraformerZhSmallInt8: return "端侧 Paraformer"
            }
        case .appleSystem:
            return "系统听写"
        }
    }

    #if os(iOS) || os(macOS)
    private func requestMicrophonePermission() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #elseif os(macOS)
        return await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                cont.resume(returning: granted)
            }
        }
        #endif
    }

    private func startPCM16Recording() async {
        sampleBuffer.clear()
        do {
            try configureAudioSessionForRecording()
            try beginAudioEngineTap { [weak self] samples16k, level in
                self?.sampleBuffer.append(samples16k)
                Task { @MainActor [weak self] in
                    self?.audioLevel = level
                }
            }
            state = .recording
            startElapsedTimer()
        } catch {
            errorMessage = "启动录音失败：\(error.localizedDescription)"
            cancel()
        }
    }

    private func startDoubaoStreaming(
        store: AppStore,
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) async {
        let operation = operationID
        let prefs = store.voicePreferences
        let accessKey = store.doubaoASRAccessKey
        guard let url = URL(string: prefs.doubaoEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              !prefs.doubaoAppKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !accessKey.isEmpty else {
            errorMessage = DoubaoASRError.missingCredentials.errorDescription
            return
        }

        let client = DoubaoStreamingASRClient(
            endpointURL: url,
            appKey: prefs.doubaoAppKey.trimmingCharacters(in: .whitespacesAndNewlines),
            accessKey: accessKey,
            resourceId: prefs.doubaoResourceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "volc.seedasr.sauc.duration"
                : prefs.doubaoResourceId.trimmingCharacters(in: .whitespacesAndNewlines),
            language: prefs.language == "auto" ? Locale.current.identifier.replacingOccurrences(of: "_", with: "-") : (prefs.language == "en" ? "en-US" : (prefs.language == "zh" ? "zh-CN" : prefs.language))
        )
        doubaoClient = client
        sampleBuffer.clear()

        do {
            try await client.connect(
                onPartialText: { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentOperation(operation), self.state == .recording else { return }
                        self.latestDoubaoTranscript = text
                        onTextUpdate(self.baseDraftPrefix + text)
                    }
                },
                onError: { [weak self] errMsg in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentOperation(operation), self.state == .recording else { return }
                        self.errorMessage = errMsg
                        self.cancel()
                    }
                }
            )

            guard isCurrentOperation(operation) else { _ = await client.finishAndClose(); return }
            try configureAudioSessionForRecording()
            try beginAudioEngineTap { [weak self] samples16k, level in
                self?.sampleBuffer.append(samples16k)
                Task { @MainActor [weak self] in
                    self?.audioLevel = level
                }
            }

            state = .recording
            startElapsedTimer()

            doubaoChunkTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, let activeClient = await MainActor.run(body: { self.doubaoClient }) else { break }
                    let chunk = self.sampleBuffer.drain()
                    if !chunk.isEmpty {
                        let pcm = PCM16WAVEncoder.encodePCM16(samples: chunk)
                        await activeClient.sendPCM16Chunk(pcm)
                    }
                }
            }
        } catch {
            guard isCurrentOperation(operation) else { return }
            errorMessage = "连接豆包 2.0 失败：\(error.localizedDescription)"
            cancel()
        }
    }

    private func finishRecordingAndTranscribe() async {
        guard state == .recording else { return }
        let operation = operationID
        stopAudioCaptureHardware()
        timerTask?.cancel()
        timerTask = nil
        audioLevel = 0

        switch activeEngineMode {
        case .appleSystem:
            #if os(iOS)
            recognitionRequest?.endAudio()
            recognitionRequest = nil
            recognitionTask?.finish()
            #endif
            state = .transcribing
            return

        case .doubaoSAUC:
            state = .transcribing
            doubaoChunkTask?.cancel()
            doubaoChunkTask = nil
            if let client = doubaoClient {
                let remaining = sampleBuffer.drain()
                if !remaining.isEmpty {
                    await client.sendPCM16Chunk(PCM16WAVEncoder.encodePCM16(samples: remaining))
                }
                let finalText = await client.finishAndClose()
                guard isCurrentOperation(operation) else { return }
                doubaoClient = nil
                let resolved = finalText.isEmpty ? latestDoubaoTranscript : finalText
                if !resolved.isEmpty {
                    onTextUpdateHandler?(baseDraftPrefix + resolved)
                }
            }
            state = .idle
            return

        case .serverAuto, .openAICompatible, .onDeviceOffline:
            let samples = sampleBuffer.drain()
            guard samples.count >= 1600 else {
                // Less than 0.1s captured
                state = .idle
                return
            }
            state = .transcribing
            defer {
                if isCurrentOperation(operation) {
                    state = .idle
                    elapsedSeconds = 0
                }
            }
            guard let store = activeStore else { return }
            let prefs = store.voicePreferences
            let lang = prefs.language == "auto" ? nil : prefs.language
            let prompt = prefs.promptHotwords.trimmingCharacters(in: .whitespacesAndNewlines)

            do {
                let transcript: String
                switch activeEngineMode {
                case .serverAuto:
                    let wav = PCM16WAVEncoder.encodeWAV(samples: samples, sampleRate: 16_000)
                    let res = try await store.transcribeAudioOnServer(
                        wavData: wav,
                        language: lang,
                        prompt: prompt.isEmpty ? nil : prompt
                    )
                    transcript = res.text

                case .openAICompatible:
                    guard let endpoint = URL(string: prefs.openAIEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                        throw HappyClawAPIError.invalidBaseURL
                    }
                    let wav = PCM16WAVEncoder.encodeWAV(samples: samples, sampleRate: 16_000)
                    let res = try await HappyClawAPIClient.transcribeViaOpenAICompatible(
                        endpointURL: endpoint,
                        apiKey: store.openAIASRApiKey,
                        model: prefs.openAIModel,
                        wavData: wav,
                        language: lang,
                        prompt: prompt.isEmpty ? nil : prompt
                    )
                    transcript = res.text

                case .onDeviceOffline:
                    let model = prefs.onDeviceModel
                    let arch: OnDeviceASRRecognizer.Architecture = (model == .senseVoiceSmallInt8) ? .senseVoice : .paraformer
                    transcript = try await OnDeviceASRRecognizer.shared.transcribe(
                        samples16k: samples,
                        modelId: model.id,
                        architecture: arch,
                        language: prefs.language
                    )

                default:
                    transcript = ""
                }

                guard isCurrentOperation(operation) else { return }
                let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    onTextUpdateHandler?(baseDraftPrefix + cleaned)
                } else {
                    errorMessage = "未识别到清晰语音，请重试。"
                }
            } catch {
                guard isCurrentOperation(operation) else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func configureAudioSessionForRecording() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func beginAudioEngineTap(
        onSamples: @escaping @Sendable ([Float], Float) -> Void
    ) throws {
        stopAudioCaptureHardware()
        let engine = AVAudioEngine()
        audioEngine = engine
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 else {
            throw NSError(domain: "HappyClawVoice", code: -1, userInfo: [NSLocalizedDescriptionKey: "麦克风输入格式无效"])
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            throw NSError(domain: "HappyClawVoice", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法创建 16kHz 重采样器"])
        }

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { buffer, _ in
            let ratio = 16_000.0 / hwFormat.sampleRate
            let outCapacity = AVAudioFrameCount(max(256, ceil(Double(buffer.frameLength) * ratio) + 64))
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var error: NSError?
            var consumed = false
            converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard error == nil, outBuffer.frameLength > 0, let channelData = outBuffer.floatChannelData?[0] else { return }
            let count = Int(outBuffer.frameLength)
            var samples = [Float](repeating: 0, count: count)
            var sumSq: Float = 0
            for i in 0 ..< count {
                let v = channelData[i]
                samples[i] = v
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Float(max(1, count)))
            let db = 20 * log10(max(rms, 0.0001))
            let normalized = max(0, min(1, (db + 50) / 45))
            onSamples(samples, normalized)
        }
        engine.prepare()
        try engine.start()
    }

    private func stopAudioCaptureHardware() {
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func startElapsedTimer() {
        elapsedSeconds = 0
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.state == .recording else { break }
                self.elapsedSeconds += 1
            }
        }
    }
    #endif

    #if os(iOS)
    private func startAppleSystemDictation(onTextUpdate: @escaping @MainActor (String) -> Void) async {
        let operation = operationID
        let speechAuth = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard isCurrentOperation(operation) else { return }
        guard speechAuth == .authorized else {
            errorMessage = "请在系统设置中开启语音识别权限。"
            return
        }
        let language = activeStore?.voicePreferences.language ?? "auto"
        let locale = language == "auto" ? Locale.current : Locale(identifier: language)
        let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "当前系统听写服务暂不可用。"
            return
        }

        do {
            try configureAudioSessionForRecording()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            self.recognitionRequest = request

            let engine = AVAudioEngine()
            audioEngine = engine
            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request, weak self] buffer, _ in
                request?.append(buffer)
                if let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                    let count = Int(buffer.frameLength)
                    var sumSq: Float = 0
                    for i in 0 ..< count { sumSq += ch[i] * ch[i] }
                    let rms = sqrt(sumSq / Float(max(1, count)))
                    let db = 20 * log10(max(rms, 0.0001))
                    let level = max(0, min(1, (db + 50) / 45))
                    Task { @MainActor [weak self] in
                        self?.audioLevel = level
                    }
                }
            }
            engine.prepare()
            try engine.start()
            state = .recording
            startElapsedTimer()

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentOperation(operation), self.state == .recording || self.state == .transcribing else { return }
                    if let result {
                        let transcript = result.bestTranscription.formattedString
                        if !transcript.isEmpty {
                            onTextUpdate(self.baseDraftPrefix + transcript)
                        }
                        if result.isFinal {
                            self.cancel()
                            return
                        }
                    }
                    if let error {
                        self.errorMessage = "系统听写失败：\(error.localizedDescription)"
                        self.cancel()
                    }
                }
            }
        } catch {
            errorMessage = "启动系统听写失败：\(error.localizedDescription)"
            cancel()
        }
    }
    #endif
}

private final class ThreadSafeSampleBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func append(_ newSamples: [Float]) {
        lock.withLock {
            // Cap at 5 minutes of 16kHz audio (~4.8M floats, ~19 MB) to guard memory.
            if samples.count < 16_000 * 300 {
                samples.append(contentsOf: newSamples)
            }
        }
    }

    func drain() -> [Float] {
        lock.withLock {
            let copy = samples
            samples.removeAll(keepingCapacity: false)
            return copy
        }
    }

    func clear() {
        lock.withLock {
            samples.removeAll(keepingCapacity: false)
        }
    }
}
