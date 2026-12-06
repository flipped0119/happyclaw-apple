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
        case .senseVoiceSmallInt8: return "支持中 / 英 / 粤 / 日 / 韩 + 自动标点（ITN），约 158 MB"
        case .paraformerZhSmallInt8: return "专注中文与中英混说，内存占用低、下载更快，约 74 MB"
        }
    }

    public var approximateSizeMB: Int {
        switch self {
        case .senseVoiceSmallInt8: return 158
        case .paraformerZhSmallInt8: return 74
        }
    }

    public var huggingFaceRepo: String {
        switch self {
        case .senseVoiceSmallInt8: return "csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09"
        case .paraformerZhSmallInt8: return "csukuangfj/sherpa-onnx-paraformer-zh-small-2024-03-09"
        }
    }

    public var requiredFiles: [String] {
        ["model.int8.onnx", "tokens.txt"]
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
