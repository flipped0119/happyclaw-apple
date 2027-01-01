import Foundation
import Observation
import HappyClawCore
import HappyClawVoice

/// 平台宿主可以保留自己的麦克风授权及录音会话策略；采集和转写不直接调用这些平台入口。
@MainActor
public struct HCVoiceRecordingHost {
    let supportsSystemDictation: Bool
    let requestMicrophonePermission: @MainActor () async -> Bool
    let activateAudioSession: @MainActor () throws -> Void
    let deactivateAudioSession: @MainActor () -> Void

    public init(
        supportsSystemDictation: Bool = false,
        requestMicrophonePermission: (@MainActor () async -> Bool)? = nil,
        activateAudioSession: @escaping @MainActor () throws -> Void = {},
        deactivateAudioSession: @escaping @MainActor () -> Void = {}
    ) {
        self.supportsSystemDictation = supportsSystemDictation
        // 在本模块内选择默认实现，避免调用方生成对 HappyClawVoice 的直接符号引用。
        self.requestMicrophonePermission = requestMicrophonePermission ?? { await VoiceCaptureSession.requestMicrophonePermission() }
        self.activateAudioSession = activateAudioSession
        self.deactivateAudioSession = deactivateAudioSession
    }
}

/// 窗口或试音屏幕的听写状态。平台采集由 HappyClawVoice 承担，过期结果不能写入新的草稿。
@MainActor
@Observable
final class ComposerVoiceDictation {
    enum State: Equatable {
        case idle
        case requestingPermission
        case recording
        case transcribing
    }

    static let defaultErrorAutoDismissDuration: Duration = .seconds(4)

    var state: State = .idle
    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }
    var isBusyOrActive: Bool { state != .idle }
    var errorMessage: String?
    var audioLevel: Float = 0
    var elapsedSeconds: Int = 0
    var activeEngineBadge = ""

    @ObservationIgnored private let errorAutoDismissDuration: Duration
    @ObservationIgnored private let errorDismissSleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var errorDismissTask: Task<Void, Never>?
    @ObservationIgnored private var errorGeneration: UInt64 = 0
    @ObservationIgnored private var lastDictatedText: String?

    @ObservationIgnored private var capture: VoiceCaptureSession?
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var activeTranscriptionTask: Task<Void, Never>?
    @ObservationIgnored private var activeEngineMode: HCVoiceEngine = .serverAuto
    @ObservationIgnored private var baseDraftPrefix = ""
    @ObservationIgnored private weak var activeEnvironment: AppEnvironment?
    @ObservationIgnored private weak var activeAccount: AccountSession?
    @ObservationIgnored private weak var activeScene: SceneSession?
    @ObservationIgnored private var cancellationHook: UUID?
    @ObservationIgnored private var sessionKey: String?
    @ObservationIgnored private var onTextUpdateHandler: (@MainActor (String) -> Void)?
    @ObservationIgnored private(set) var sessionGeneration: UInt64 = 0

    init(
        errorAutoDismissDuration: Duration = ComposerVoiceDictation.defaultErrorAutoDismissDuration,
        errorDismissSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.errorAutoDismissDuration = errorAutoDismissDuration
        self.errorDismissSleep = errorDismissSleep
    }

    func presentError(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { dismissError(); return }
        errorGeneration &+= 1
        let token = errorGeneration
        errorDismissTask?.cancel()
        errorMessage = trimmed
        let duration = errorAutoDismissDuration
        let sleep = errorDismissSleep
        errorDismissTask = Task { @MainActor [weak self] in
            do { try await sleep(duration) } catch { return }
            guard !Task.isCancelled, let self, self.errorGeneration == token else { return }
            self.errorMessage = nil
            self.errorDismissTask = nil
        }
    }

    func dismissError() {
        errorGeneration &+= 1
        errorDismissTask?.cancel()
        errorDismissTask = nil
        errorMessage = nil
        lastDictatedText = nil
    }

    func waitForPendingErrorDismiss() async {
        await errorDismissTask?.value
    }

    func emitDictatedText(_ text: String, via handler: (@MainActor (String) -> Void)?) {
        lastDictatedText = text
        handler?(text)
    }

    /// 听写回填也会触发 onChange；只在真正编辑草稿时关闭错误提示。
    func handleComposerTextChanged(from oldValue: String, to newValue: String) {
        guard oldValue != newValue else { return }
        if let dictated = lastDictatedText, newValue == dictated {
            lastDictatedText = nil
            return
        }
        lastDictatedText = nil
        if errorMessage != nil { dismissError() }
    }

    func failAndCancel(_ message: String) {
        cancel(clearError: false)
        presentError(message)
    }

    nonisolated static func isValidInputFormat(sampleRate: Double, channelCount: UInt32) -> Bool {
        VoiceInputFormat.isUsable(sampleRate: sampleRate, channelCount: channelCount)
    }

    /// Stops an active recording and submits audio for transcription (server engine)
    /// or cleanly finishes live system dictation while keeping already-dictated text.
    func stopAndTranscribe() {
        guard state == .recording else { return }
        let generation = sessionGeneration
        activeTranscriptionTask?.cancel()
        activeTranscriptionTask = Task { @MainActor [weak self] in
            await self?.finishRecording(expectedGeneration: generation)
        }
    }

    func toggle(
        environment: AppEnvironment,
        scene: SceneSession? = nil,
        currentText: String,
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) {
        switch state {
        case .requestingPermission:
            return
        case .recording:
            stopAndTranscribe()
        case .transcribing:
            cancel()
        case .idle:
            if let scene, HCShellChromePolicy.section(for: scene.selectedTab) != .chat || scene.settingsSheetPresented {
                return
            }
            let candidate = scene == nil ? environment.currentSession : scene?.accountSession
            guard let account = candidate, account === environment.currentSession,
                  account.taskScope.isActive, !account.isClosed else {
                presentError("请先登录，再使用语音输入。")
                return
            }
            dismissError()
            sessionGeneration &+= 1
            let generation = sessionGeneration
            state = .requestingPermission
            activeEnvironment = environment
            activeAccount = account
            activeScene = scene
            sessionKey = scene?.activeSessionKey
            onTextUpdateHandler = onTextUpdate
            cancellationHook = account.taskScope.registerCancellationHook { [weak self] in self?.cancel() }
            activeTranscriptionTask?.cancel()
            activeTranscriptionTask = Task { @MainActor [weak self] in
                await self?.start(expectedGeneration: generation, currentText: currentText)
            }
        }
    }

    func cancel(clearError: Bool = true) {
        if clearError { dismissError() }
        sessionGeneration &+= 1
        activeTranscriptionTask?.cancel()
        activeTranscriptionTask = nil
        resetCapture()
    }

    func finishTranscription(generation: UInt64) {
        guard sessionGeneration == generation else { return }
        resetCapture()
    }

    private func resetCapture() {
        timerTask?.cancel()
        timerTask = nil
        capture?.cancel()
        capture = nil
        audioLevel = 0
        elapsedSeconds = 0
        state = .idle
        activeEngineBadge = ""
        onTextUpdateHandler = nil
        if let cancellationHook { activeAccount?.taskScope.removeCancellationHook(cancellationHook) }
        cancellationHook = nil
        activeEnvironment = nil
        activeAccount = nil
        activeScene = nil
        sessionKey = nil
    }

    private func isCurrentSession(_ generation: UInt64) -> Bool {
        guard let account = activeAccount, activeEnvironment?.currentSession === account else { return false }
        let isChatSectionActive = activeScene.map { HCShellChromePolicy.section(for: $0.selectedTab) == .chat } ?? true
        return sessionGeneration == generation && account.taskScope.isActive && !account.isClosed
            && activeScene?.activeSessionKey == sessionKey && isChatSectionActive
    }

    private func start(expectedGeneration: UInt64, currentText: String) async {
        guard isCurrentSession(expectedGeneration), let environment = activeEnvironment, let account = activeAccount else { return }
        let host = environment.voiceRecordingHost

        let microphoneAllowed = await host.requestMicrophonePermission()
        guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
        guard microphoneAllowed else { failAndCancel("请在系统设置中允许 HappyClaw 访问麦克风。"); return }

        if environment.voicePreferences.engine == .serverAuto, !account.voiceTranscriptionStatus.configured {
            await account.refreshVoiceTranscriptionStatus()
        }
        guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
        let usesServer = environment.voicePreferences.engine == .serverAuto && account.voiceTranscriptionStatus.configured
        activeEngineMode = usesServer ? .serverAuto : .appleSystem
        activeEngineBadge = usesServer ? "服务端 · \(account.voiceTranscriptionStatus.model ?? "Qwen3-ASR")" : "系统听写"
        baseDraftPrefix = currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "\(currentText) "

        if !usesServer {
            guard host.supportsSystemDictation else {
                failAndCancel("macOS 端需要服务端开启语音转写（HAPPYCLAW_ASR_URL）。")
                return
            }
            let speechAllowed = await VoiceCaptureSession.requestSystemDictationPermission()
            guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
            guard speechAllowed else { failAndCancel("请在系统设置中开启语音识别权限。"); return }
        }

        let capture = VoiceCaptureSession(activateAudioSession: host.activateAudioSession, deactivateAudioSession: host.deactivateAudioSession)
        self.capture = capture
        let onLevel: @Sendable (Float) -> Void = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentSession(expectedGeneration), self.isRecording else { return }
                self.audioLevel = level
            }
        }
        do {
            if usesServer {
                try capture.startPCM16Recording(onLevel: onLevel)
            } else {
                try capture.startSystemDictation(language: environment.voicePreferences.language, onLevel: onLevel) { [weak self] text, final, failed in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentSession(expectedGeneration), self.isRecording else { return }
                        if let text, !text.isEmpty { self.emitDictatedText(self.baseDraftPrefix + text, via: self.onTextUpdateHandler) }
                        if failed { self.failAndCancel("系统听写失败，请重试。") }
                        else if final { self.cancel() }
                    }
                }
            }
            state = .recording
            startElapsedTimer(expectedGeneration: expectedGeneration)
        } catch VoiceCaptureError.unavailableSystemDictation {
            failAndCancel("当前系统听写服务暂不可用。")
        } catch {
            failAndCancel("\(usesServer ? "启动录音失败" : "启动系统听写失败")：\(error.localizedDescription)")
        }
    }

    private func finishRecording(expectedGeneration: UInt64) async {
        guard isRecording, isCurrentSession(expectedGeneration) else { return }
        if activeEngineMode == .appleSystem {
            cancel() // 先使录音世代失效，再停止系统回调。
            return
        }
        timerTask?.cancel()
        timerTask = nil
        audioLevel = 0
        defer { finishTranscription(generation: expectedGeneration) }
        guard let wav = capture?.finishPCM16Recording(), let account = activeAccount,
              let preferences = activeEnvironment?.voicePreferences else { return }
        state = .transcribing
        let prompt = preferences.promptHotwords.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let result = try await account.transcribeVoiceAudio(
                wavData: wav, language: preferences.language == "auto" ? nil : preferences.language,
                prompt: prompt.isEmpty ? nil : prompt
            )
            guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
            let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty { presentError("未识别到清晰语音，请重试。") }
            else { emitDictatedText(baseDraftPrefix + cleaned, via: onTextUpdateHandler) }
        } catch {
            guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
            presentError(error.localizedDescription)
        }
    }

    private func startElapsedTimer(expectedGeneration: UInt64) {
        elapsedSeconds = 0
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.isCurrentSession(expectedGeneration), self.isRecording else { break }
                self.elapsedSeconds += 1
            }
        }
    }
}
