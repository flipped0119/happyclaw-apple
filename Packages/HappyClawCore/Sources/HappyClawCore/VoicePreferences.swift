import Foundation

/// Selectable speech-to-text dictation engine.
public enum HCVoiceEngine: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Prefer HappyClaw server proxy (`POST /api/audio/transcribe`, e.g., self-hosted Qwen3-ASR),
    /// automatically falling back to on-device downloaded model or Apple dictation if unavailable.
    case serverAuto
    /// Any OpenAI-compatible `/v1/audio/transcriptions` endpoint (SiliconFlow SenseVoice, Groq, OpenAI, custom).
    case openAICompatible
    /// ByteDance Volcano Engine Doubao Streaming ASR 2.0 (SAUC WebSocket v3).
    case doubaoSAUC
    /// On-device offline open-source sherpa-onnx model (SenseVoice-Small / Paraformer-ZH, downloaded on demand).
    case onDeviceOffline
    /// Native Apple SFSpeechRecognizer fallback.
    case appleSystem

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .serverAuto: return "HappyClaw 服务端（推荐）"
        case .openAICompatible: return "自定义 OpenAI 兼容 ASR"
        case .doubaoSAUC: return "火山引擎豆包流式 2.0"
        case .onDeviceOffline: return "端侧离线开源模型"
        case .appleSystem: return "Apple 系统听写"
        }
    }

    public var subtitle: String {
        switch self {
        case .serverAuto: return "直连服务端配置的转写引擎（如本机 Qwen3-ASR 1.7B），零手机端密钥"
        case .openAICompatible: return "支持硅基流动 SenseVoice、Groq Whisper、OpenAI 或自建服务"
        case .doubaoSAUC: return "字节豆包同源流式大模型识别，边说边出字（WebSocket 2.0）"
        case .onDeviceOffline: return "按需下载 SenseVoice / Paraformer int8 离线模型，断网极速识别"
        case .appleSystem: return "系统自带听写，无需额外配置（兜底方案）"
        }
    }

    public var systemImage: String {
        switch self {
        case .serverAuto: return "server.rack"
        case .openAICompatible: return "cloud"
        case .doubaoSAUC: return "waveform.badge.mic"
        case .onDeviceOffline: return "cpu"
        case .appleSystem: return "mic"
        }
    }
}

/// 所选语音引擎当前能否按原样工作。目前只有「HappyClaw 服务端」会在服务端未配置转写时自动降级。
public enum HCVoiceEngineAvailability: Equatable, Sendable {
    case ready
    /// `fallback` 为 nil 表示还不知道端侧模型是否已下载，只能说「离线模型或系统听写」。
    case degraded(fallback: HCVoiceEngine?)

    public static func evaluate(
        engine: HCVoiceEngine,
        serverConfigured: Bool,
        offlineModelInstalled: Bool?
    ) -> HCVoiceEngineAvailability {
        guard engine == .serverAuto, !serverConfigured else { return .ready }
        switch offlineModelInstalled {
        case .some(true): return .degraded(fallback: .onDeviceOffline)
        case .some(false): return .degraded(fallback: .appleSystem)
        case .none: return .degraded(fallback: nil)
        }
    }

    public var isDegraded: Bool { self != .ready }

    /// 入口处显示的简短状态，例如「已降级」。
    public var badgeText: String? { isDegraded ? "已降级" : nil }

    public var detail: String? {
        guard case let .degraded(fallback) = self else { return nil }
        let target: String
        switch fallback {
        case .onDeviceOffline?: target = "端侧离线模型"
        case .appleSystem?: target = "Apple 系统听写"
        default: target = "端侧离线模型或 Apple 系统听写"
        }
        return "服务端未配置语音转写，当前改用\(target)"
    }
}

/// Authoritative file descriptor with pinned SHA-256 and exact byte length for supply-chain verification.
public struct HCOnDeviceASRModelFileSpec: Sendable, Equatable {
    public let name: String
    public let expectedBytes: Int64
    public let sha256Hex: String

    public init(name: String, expectedBytes: Int64, sha256Hex: String) {
        self.name = name
        self.expectedBytes = expectedBytes
        self.sha256Hex = sha256Hex
    }
}

/// Downloadable on-device open-source ASR model catalog (downloaded on demand, 0 MB in initial IPA).
public enum HCOnDeviceASRModel: String, Codable, Sendable, CaseIterable, Identifiable {
    case senseVoiceSmallInt8 = "sense-voice-zh-en-ja-ko-yue-int8-2025-09-09"
    case paraformerZhSmallInt8 = "paraformer-zh-small-2024-03-09"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .senseVoiceSmallInt8: return "SenseVoice-Small（多语种标点）"
        case .paraformerZhSmallInt8: return "Paraformer-ZH-Small（极速轻量中文）"
        }
    }

    public var subtitle: String {
        switch self {
        case .senseVoiceSmallInt8: return "支持中 / 英 / 粤 / 日 / 韩 + 自动标点（ITN），约 226 MB（SHA-256 校验）"
        case .paraformerZhSmallInt8: return "专注中文与中英混说，内存占用低、下载更快，约 78 MB（SHA-256 校验）"
        }
    }

    public var approximateSizeMB: Int {
        switch self {
        case .senseVoiceSmallInt8: return 226
        case .paraformerZhSmallInt8: return 78
        }
    }

    public var huggingFaceRepo: String {
        switch self {
        case .senseVoiceSmallInt8: return "csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09"
        case .paraformerZhSmallInt8: return "csukuangfj/sherpa-onnx-paraformer-zh-small-2024-03-09"
        }
    }

    /// Authoritative SHA-256 & byte-size manifest verified against HuggingFace LFS metadata.
    public var fileSpecs: [HCOnDeviceASRModelFileSpec] {
        switch self {
        case .senseVoiceSmallInt8:
            return [
                HCOnDeviceASRModelFileSpec(
                    name: "model.int8.onnx",
                    expectedBytes: 237_115_547,
                    sha256Hex: "12ca1a2ae7ecf3e0019ef2822307ee0b5cadc9196569e379b4c4026f8205276d"
                ),
                HCOnDeviceASRModelFileSpec(
                    name: "tokens.txt",
                    expectedBytes: 315_894,
                    sha256Hex: "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"
                ),
            ]
        case .paraformerZhSmallInt8:
            return [
                HCOnDeviceASRModelFileSpec(
                    name: "model.int8.onnx",
                    expectedBytes: 81_828_675,
                    sha256Hex: "3ef6c19369b912f7caf3cef8e545c5ccd1a33d9d7ec792a46668dc41c4b229ec"
                ),
                HCOnDeviceASRModelFileSpec(
                    name: "tokens.txt",
                    expectedBytes: 75_352,
                    sha256Hex: "4b2d964e18b9cf139b473003b6698fb2ed9a2a5ec55b93daa677b28f578897aa"
                ),
            ]
        }
    }

    public var requiredFiles: [String] {
        fileSpecs.map(\.name)
    }

    public func downloadURL(for fileName: String, useMirror: Bool) -> URL? {
        let host = useMirror ? "https://hf-mirror.com" : "https://huggingface.co"
        return URL(string: "\(host)/\(huggingFaceRepo)/resolve/main/\(fileName)")
    }
}

/// Preset shortcuts for popular OpenAI-compatible ASR APIs.
public enum HCOpenAIASRPreset: String, CaseIterable, Identifiable, Sendable {
    case siliconFlowSenseVoice
    case groqWhisperTurbo
    case openAIGpt4oMiniTranscribe

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .siliconFlowSenseVoice: return "硅基流动 · SenseVoiceSmall（中文推荐）"
        case .groqWhisperTurbo: return "Groq · Whisper Large v3 Turbo"
        case .openAIGpt4oMiniTranscribe: return "OpenAI · gpt-4o-mini-transcribe"
        }
    }

    public var endpointURL: String {
        switch self {
        case .siliconFlowSenseVoice: return "https://api.siliconflow.cn/v1/audio/transcriptions"
        case .groqWhisperTurbo: return "https://api.groq.com/openai/v1/audio/transcriptions"
        case .openAIGpt4oMiniTranscribe: return "https://api.openai.com/v1/audio/transcriptions"
        }
    }

    public var model: String {
        switch self {
        case .siliconFlowSenseVoice: return "FunAudioLLM/SenseVoiceSmall"
        case .groqWhisperTurbo: return "whisper-large-v3-turbo"
        case .openAIGpt4oMiniTranscribe: return "gpt-4o-mini-transcribe"
        }
    }
}

/// Non-secret user preferences for voice dictation (API keys live in Keychain separately).
public struct HCVoicePreferences: Codable, Sendable, Equatable {
    public var engine: HCVoiceEngine
    public var language: String
    public var promptHotwords: String

    // OpenAI-compatible custom endpoint
    public var openAIEndpointURL: String
    public var openAIModel: String

    // ByteDance Doubao Streaming ASR 2.0 (SAUC)
    public var doubaoEndpointURL: String
    public var doubaoAppKey: String
    public var doubaoResourceId: String

    // On-device sherpa-onnx offline model
    public var onDeviceModel: HCOnDeviceASRModel
    public var useHuggingFaceMirror: Bool

    public init(
        engine: HCVoiceEngine = .serverAuto,
        language: String = "zh",
        promptHotwords: String = "",
        openAIEndpointURL: String = HCOpenAIASRPreset.siliconFlowSenseVoice.endpointURL,
        openAIModel: String = HCOpenAIASRPreset.siliconFlowSenseVoice.model,
        doubaoEndpointURL: String = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async",
        doubaoAppKey: String = "",
        doubaoResourceId: String = "volc.seedasr.sauc.duration",
        onDeviceModel: HCOnDeviceASRModel = .senseVoiceSmallInt8,
        useHuggingFaceMirror: Bool = true
    ) {
        self.engine = engine
        self.language = language
        self.promptHotwords = promptHotwords
        self.openAIEndpointURL = openAIEndpointURL
        self.openAIModel = openAIModel
        self.doubaoEndpointURL = doubaoEndpointURL
        self.doubaoAppKey = doubaoAppKey
        self.doubaoResourceId = doubaoResourceId
        self.onDeviceModel = onDeviceModel
        self.useHuggingFaceMirror = useHuggingFaceMirror
    }
}
