import Foundation
import Observation

#if os(iOS)
import AVFoundation
import Speech

/// Native zero-dependency speech-to-text dictation controller for the chat composer
/// (modeled after Hermex `ComposerVoiceInputController`, MIT).
@MainActor
@Observable
final class ComposerVoiceDictation {
    var isRecording: Bool = false
    var errorMessage: String?

    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var baseDraftPrefix: String = ""

    func toggle(currentText: String, onTextUpdate: @escaping @MainActor (String) -> Void) {
        if isRecording {
            stop()
            return
        }
        Task { @MainActor in
            await start(currentText: currentText, onTextUpdate: onTextUpdate)
        }
    }

    func stop() {
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func start(currentText: String, onTextUpdate: @escaping @MainActor (String) -> Void) async {
        errorMessage = nil
        let speechAuth = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard speechAuth == .authorized else {
            errorMessage = "请在系统设置中开启语音识别权限"
            return
        }
        let micAllowed = await AVAudioApplication.requestRecordPermission()
        guard micAllowed else {
            errorMessage = "请在系统设置中开启麦克风权限"
            return
        }
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "当前语音识别服务暂不可用"
            return
        }

        stop()
        baseDraftPrefix = currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : "\(currentText) "

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            self.recognitionRequest = request

            let inputNode = audioEngine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
                request?.append(buffer)
            }
            audioEngine.prepare()
            try audioEngine.start()
            isRecording = true

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let result {
                        let transcript = result.bestTranscription.formattedString
                        if !transcript.isEmpty {
                            onTextUpdate(self.baseDraftPrefix + transcript)
                        }
                        if result.isFinal {
                            self.stop()
                        }
                    } else if error != nil {
                        self.stop()
                    }
                }
            }
        } catch {
            errorMessage = "启动语音输入失败：\(error.localizedDescription)"
            stop()
        }
    }
}
#else
@MainActor
@Observable
final class ComposerVoiceDictation {
    var isRecording: Bool = false
    var errorMessage: String?
    func toggle(currentText: String, onTextUpdate: @escaping @MainActor (String) -> Void) {}
    func stop() {}
}
#endif
