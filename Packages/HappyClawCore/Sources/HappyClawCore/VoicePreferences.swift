import Foundation

/// Selectable speech-to-text dictation engine.
public enum HCVoiceEngine: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Prefer HappyClaw server proxy (`POST /api/audio/transcribe`, e.g., self-hosted Qwen3-ASR),
    /// automatically falling back to Apple dictation if the server has no transcription configured.
    case serverAuto
    /// Native Apple SFSpeechRecognizer fallback.
    case appleSystem

    public var id: String { rawValue }

    /// Decodes a persisted engine; unknown or retired engines (OpenAI-compatible, Doubao,
    /// on-device offline) migrate to `.serverAuto`.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = HCVoiceEngine(rawValue: raw) ?? .serverAuto
    }

    public var displayName: String {
        switch self {
        case .serverAuto: return "HappyClaw 服务端（推荐）"
        case .appleSystem: return "Apple 系统听写"
        }
    }

    public var subtitle: String {
        switch self {
        case .serverAuto: return "直连服务端配置的转写引擎（如本机 Qwen3-ASR 1.7B），零手机端密钥"
        case .appleSystem: return "系统自带听写，无需额外配置（兜底方案）"
        }
    }

    public var systemImage: String {
        switch self {
        case .serverAuto: return "server.rack"
        case .appleSystem: return "mic"
        }
    }
}

/// 所选语音引擎当前能否按原样工作。目前只有「HappyClaw 服务端」会在服务端未配置转写时降级为系统听写。
public enum HCVoiceEngineAvailability: Equatable, Sendable {
    case ready
    case degraded(fallback: HCVoiceEngine)

    public static func evaluate(engine: HCVoiceEngine, serverConfigured: Bool) -> HCVoiceEngineAvailability {
        guard engine == .serverAuto, !serverConfigured else { return .ready }
        return .degraded(fallback: .appleSystem)
    }

    public var isDegraded: Bool { self != .ready }

    /// 入口处显示的简短状态，例如「已降级」。
    public var badgeText: String? { isDegraded ? "已降级" : nil }

    public var detail: String? {
        guard case let .degraded(fallback) = self else { return nil }
        return "服务端未配置语音转写，当前改用\(fallback.displayName)"
    }
}

/// User preferences for voice dictation.
public struct HCVoicePreferences: Codable, Sendable, Equatable {
    public var engine: HCVoiceEngine
    public var language: String
    public var promptHotwords: String

    public init(
        engine: HCVoiceEngine = .serverAuto,
        language: String = "zh",
        promptHotwords: String = ""
    ) {
        self.engine = engine
        self.language = language
        self.promptHotwords = promptHotwords
    }

    private enum CodingKeys: String, CodingKey {
        case engine
        case language
        case promptHotwords
    }

    /// Tolerates missing fields and ignores keys of retired engines left in older payloads.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = HCVoicePreferences()
        engine = (try? container.decodeIfPresent(HCVoiceEngine.self, forKey: .engine)) ?? defaults.engine
        language = (try? container.decodeIfPresent(String.self, forKey: .language)) ?? defaults.language
        promptHotwords = (try? container.decodeIfPresent(String.self, forKey: .promptHotwords)) ?? defaults.promptHotwords
    }
}
