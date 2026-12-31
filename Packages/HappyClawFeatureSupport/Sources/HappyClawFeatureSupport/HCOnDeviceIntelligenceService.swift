import Foundation
import Observation
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Domain Types (Platform-Agnostic & Strictly Sendable)

/// On-device Apple Intelligence model availability across all OS versions.
public enum HCOnDeviceModelAvailability: Equatable, Sendable {
    case available
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unsupportedOS
    case unavailable(reason: String)

    public var isAvailable: Bool {
        self == .available
    }

    public var statusTitle: String {
        switch self {
        case .available:
            return "可用"
        case .deviceNotEligible:
            return "设备不支持"
        case .appleIntelligenceNotEnabled:
            return "未开启"
        case .modelNotReady:
            return "下载中"
        case .unsupportedOS:
            return "系统不支持"
        case .unavailable:
            return "暂不可用"
        }
    }

    public var statusDetail: String {
        switch self {
        case .available:
            return "本机 Apple Intelligence 端侧模型已就绪，推理完全离线运行，不上传任何云端数据。"
        case .deviceNotEligible:
            return "当前设备硬件不支持 Apple Intelligence 端侧语言模型。"
        case .appleIntelligenceNotEnabled:
            return "请在「系统设置 › Apple Intelligence 与 Siri」中开启 Apple Intelligence 后重试。"
        case .modelNotReady:
            return "端侧语言模型正在下载或准备中，完成后即可离线使用。"
        case .unsupportedOS:
            return "需要 iOS 26.0 / macOS 26.0 及以上系统版本才支持 Apple Intelligence 端侧模型。"
        case .unavailable(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? "端侧语言模型当前暂不可用，请稍后再试。"
                : "端侧语言模型暂不可用：\(trimmed)"
        }
    }
}

/// Structured session title & tags suggestion produced by the on-device model.
public struct HCSessionTitleSuggestion: Equatable, Sendable {
    public let title: String
    public let tags: [String]

    public init(title: String, tags: [String]) {
        self.title = title
        self.tags = tags
    }
}

/// Structured draft polish output produced by the on-device model.
public struct HCPromptPolishResult: Equatable, Sendable {
    public let polishedText: String
    public let summaryOfChanges: String

    public init(polishedText: String, summaryOfChanges: String) {
        self.polishedText = polishedText
        self.summaryOfChanges = summaryOfChanges
    }
}

/// Errors surfaced by the on-device intelligence pipeline.
public enum HCOnDeviceIntelligenceError: LocalizedError, Equatable, Sendable {
    case disabledByUser
    case emptyInput
    case inputTooLong(maxCharacters: Int)
    case modelUnavailable(HCOnDeviceModelAvailability)
    case busy
    case generationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .disabledByUser:
            return "已关闭 Apple Intelligence 端侧辅助，可在设置中重新开启。"
        case .emptyInput:
            return "请输入非空文本后再试。"
        case .inputTooLong(let maxCharacters):
            return "草稿过长（端侧模型上限约 \(maxCharacters) 字符），请精简后再润色。"
        case .modelUnavailable(let availability):
            return availability.statusDetail
        case .busy:
            return "端侧模型正在处理另一项请求，请稍候。"
        case .generationFailed(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "端侧生成失败，请稍后重试。" : "端侧生成失败：\(trimmed)"
        }
    }
}

/// Input bounds chosen to stay well within the on-device 4,096-token context window.
public enum HCOnDeviceIntelligenceLimits: Sendable {
    public static let maxTitleExcerptCharacters = 2_400
    public static let maxPolishCharacters = 6_000
    public static let maxTagCount = 3
    public static let maxTitleCharacters = 24
}

// MARK: - Standalone Preferences (Independent of Frozen AppStore)

/// Standalone persistent toggle for on-device Apple Intelligence assistance.
@MainActor
@Observable
public final class HCOnDeviceIntelligencePreferences {
    public static let enabledDefaultsKey = "happyclaw.apple.on_device_intelligence_enabled.v1"

    @ObservationIgnored private let userDefaults: UserDefaults

    public var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            userDefaults.set(isEnabled, forKey: Self.enabledDefaultsKey)
        }
    }

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let stored = userDefaults.object(forKey: Self.enabledDefaultsKey) as? Bool {
            self.isEnabled = stored
        } else {
            self.isEnabled = true
        }
    }
}

// MARK: - Provider Protocol & Normalization Helpers

/// Abstraction over on-device language model execution for UI injection and unit-test mocking.
public protocol HCOnDeviceIntelligenceProviding: Sendable {
    func availability() -> HCOnDeviceModelAvailability
    func suggestSessionTitle(from conversationExcerpt: String) async throws -> HCSessionTitleSuggestion
    func polishDraft(_ draft: String) async throws -> HCPromptPolishResult
}

public enum HCOnDeviceIntelligenceSanitizer {
    public static func normalizeTitleSuggestion(
        title: String,
        tags: [String],
        fallbackExcerpt: String
    ) -> HCSessionTitleSuggestion {
        let stripped = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'「」『』《》。.，,；;：:"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String
        if stripped.isEmpty {
            let fallback = fallbackExcerpt
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedTitle = String(fallback.prefix(HCOnDeviceIntelligenceLimits.maxTitleCharacters))
        } else {
            resolvedTitle = String(stripped.prefix(HCOnDeviceIntelligenceLimits.maxTitleCharacters))
        }

        var seen = Set<String>()
        var normalizedTags: [String] = []
        for rawTag in tags {
            let tag = rawTag
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            guard !tag.isEmpty else { continue }
            let dedupKey = tag.lowercased()
            if seen.insert(dedupKey).inserted {
                normalizedTags.append(tag)
                if normalizedTags.count >= HCOnDeviceIntelligenceLimits.maxTagCount {
                    break
                }
            }
        }
        return HCSessionTitleSuggestion(title: resolvedTitle, tags: normalizedTags)
    }

    public static func normalizePolishResult(
        polishedText: String,
        summaryOfChanges: String
    ) throws -> HCPromptPolishResult {
        let text = polishedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw HCOnDeviceIntelligenceError.generationFailed("模型返回了空草稿")
        }
        let summary = summaryOfChanges.trimmingCharacters(in: .whitespacesAndNewlines)
        return HCPromptPolishResult(
            polishedText: text,
            summaryOfChanges: summary.isEmpty ? "已优化表达与结构" : summary
        )
    }
}

// MARK: - Non-Reentrant Serial Execution Gate (Actor + Cancellation-Safe Wait Queue)

private final class HCSerialGateState: @unchecked Sendable {
    private let lock = NSLock()
    private var isBusy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    var waiterCount: Int {
        lock.withLock { waiters.count }
    }

    func tryAcquireImmediate() -> Bool {
        lock.withLock {
            guard !isBusy else { return false }
            isBusy = true
            return true
        }
    }

    func enqueueOrResume(id: UUID, continuation: CheckedContinuation<Void, any Error>) {
        enum Decision {
            case acquired
            case cancelled
            case parked
        }
        let decision: Decision = lock.withLock {
            if Task.isCancelled {
                return .cancelled
            }
            if !isBusy {
                isBusy = true
                return .acquired
            }
            waiters.append((id: id, continuation: continuation))
            return .parked
        }
        switch decision {
        case .acquired:
            continuation.resume()
        case .cancelled:
            continuation.resume(throwing: CancellationError())
        case .parked:
            break
        }
    }

    func cancelWaiter(id: UUID) {
        let continuation: CheckedContinuation<Void, any Error>? = lock.withLock {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return waiters.remove(at: index).continuation
        }
        continuation?.resume(throwing: CancellationError())
    }

    func release() {
        let nextContinuation: CheckedContinuation<Void, any Error>? = lock.withLock {
            if waiters.isEmpty {
                isBusy = false
                return nil
            }
            return waiters.removeFirst().continuation
        }
        nextContinuation?.resume()
    }
}

/// Serializes async on-device model calls without Swift actor reentrancy races,
/// ensuring at most one in-flight `LanguageModelSession` request at any instant.
public actor HCOnDeviceIntelligenceGate {
    private let state = HCSerialGateState()

    public init() {}

    public var pendingWaiterCount: Int {
        state.waiterCount
    }

    public func withExclusiveAccess<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire()
        defer { state.release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if state.tryAcquireImmediate() {
            return
        }
        let waiterID = UUID()
        let gateState = state
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                gateState.enqueueOrResume(id: waiterID, continuation: continuation)
            }
        } onCancel: {
            gateState.cancelWaiter(id: waiterID)
        }
    }
}

// MARK: - Apple FoundationModels Provider (iOS 26.0+ / macOS 26.0+)

#if canImport(FoundationModels)
@available(iOS 26.0, macOS 26.0, *)
@Generable(description: "简洁准确的会话标题与主题标签建议")
struct HCGeneratedSessionTitle: Sendable {
    @Guide(description: "简短准确的会话标题，控制在 6 到 18 个字以内，不加引号和句末标点")
    var title: String

    @Guide(description: "最多 3 个简短主题标签，每个标签 2 到 8 个字", .maximumCount(3))
    var tags: [String]
}

@available(iOS 26.0, macOS 26.0, *)
@Generable(description: "润色后的输入草稿以及一句话改动摘要")
struct HCGeneratedPromptPolish: Sendable {
    @Guide(description: "润色后的完整草稿，严格保留所有代码块、反引号内容、文件路径、命令、URL 与专有名词，不编造事实")
    var polishedText: String

    @Guide(description: "一句话说明本次润色的核心调整，不超过 30 个字")
    var summaryOfChanges: String
}

/// Production provider backed by Apple's on-device `FoundationModels` framework.
@available(iOS 26.0, macOS 26.0, *)
public actor HCAppleFoundationModelsProvider: HCOnDeviceIntelligenceProviding {
    private static let titleInstructions = """
        你是一名严谨的技术助手。根据给定的对话摘录生成一个简短准确的会话标题（6 到 18 个字）和最多 3 个主题标签。
        保持与原文相同的主要语言，不添加引号或多余标点，不杜撰摘录中未出现的信息。
        """

    private static let polishInstructions = """
        你是一名高效的中文与英文技术写作润色助手。请将用户草稿改写得更清晰、简洁、有条理，同时遵守以下硬约束：
        1. 严格原样保留所有代码块、行内代码、文件路径、命令行、URL、版本号、工单号与专有名词；
        2. 保持原意与语言风格，不擅自补充未提及的需求或结论；
        3. 输出可直接发送的完整草稿文本，并附一句简短改动摘要。
        """

    private let gate = HCOnDeviceIntelligenceGate()

    public init() {}

    public nonisolated func availability() -> HCOnDeviceModelAvailability {
        Self.mapAvailability(SystemLanguageModel.default.availability)
    }

    static func mapAvailability(
        _ raw: SystemLanguageModel.Availability
    ) -> HCOnDeviceModelAvailability {
        switch raw {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .deviceNotEligible
            case .appleIntelligenceNotEnabled:
                return .appleIntelligenceNotEnabled
            case .modelNotReady:
                return .modelNotReady
            @unknown default:
                return .unavailable(reason: String(describing: reason))
            }
        }
    }

    public func suggestSessionTitle(from conversationExcerpt: String) async throws -> HCSessionTitleSuggestion {
        try Task.checkCancellation()
        let trimmed = conversationExcerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw HCOnDeviceIntelligenceError.emptyInput
        }
        let currentAvailability = availability()
        guard currentAvailability == .available else {
            throw HCOnDeviceIntelligenceError.modelUnavailable(currentAvailability)
        }
        let boundedExcerpt = String(trimmed.prefix(HCOnDeviceIntelligenceLimits.maxTitleExcerptCharacters))
        return try await gate.withExclusiveAccess {
            try Task.checkCancellation()
            let rechecked = Self.mapAvailability(SystemLanguageModel.default.availability)
            guard rechecked == .available else {
                throw HCOnDeviceIntelligenceError.modelUnavailable(rechecked)
            }
            let session = LanguageModelSession(
                model: SystemLanguageModel.default,
                instructions: Instructions(Self.titleInstructions)
            )
            guard !session.isResponding else {
                throw HCOnDeviceIntelligenceError.busy
            }
            let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: 160)
            do {
                let response = try await session.respond(
                    to: Prompt("请为以下对话摘录生成标题与标签：\n\n\(boundedExcerpt)"),
                    generating: HCGeneratedSessionTitle.self,
                    options: options
                )
                try Task.checkCancellation()
                return HCOnDeviceIntelligenceSanitizer.normalizeTitleSuggestion(
                    title: response.content.title,
                    tags: response.content.tags,
                    fallbackExcerpt: boundedExcerpt
                )
            } catch {
                throw Self.mapGenerationError(error)
            }
        }
    }

    public func polishDraft(_ draft: String) async throws -> HCPromptPolishResult {
        try Task.checkCancellation()
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw HCOnDeviceIntelligenceError.emptyInput
        }
        guard trimmed.count <= HCOnDeviceIntelligenceLimits.maxPolishCharacters else {
            throw HCOnDeviceIntelligenceError.inputTooLong(
                maxCharacters: HCOnDeviceIntelligenceLimits.maxPolishCharacters
            )
        }
        let currentAvailability = availability()
        guard currentAvailability == .available else {
            throw HCOnDeviceIntelligenceError.modelUnavailable(currentAvailability)
        }
        return try await gate.withExclusiveAccess {
            try Task.checkCancellation()
            let rechecked = Self.mapAvailability(SystemLanguageModel.default.availability)
            guard rechecked == .available else {
                throw HCOnDeviceIntelligenceError.modelUnavailable(rechecked)
            }
            let session = LanguageModelSession(
                model: SystemLanguageModel.default,
                instructions: Instructions(Self.polishInstructions)
            )
            guard !session.isResponding else {
                throw HCOnDeviceIntelligenceError.busy
            }
            let options = GenerationOptions(temperature: 0.25, maximumResponseTokens: 1_024)
            do {
                let response = try await session.respond(
                    to: Prompt("请润色以下草稿：\n\n\(trimmed)"),
                    generating: HCGeneratedPromptPolish.self,
                    options: options
                )
                try Task.checkCancellation()
                return try HCOnDeviceIntelligenceSanitizer.normalizePolishResult(
                    polishedText: response.content.polishedText,
                    summaryOfChanges: response.content.summaryOfChanges
                )
            } catch {
                throw Self.mapGenerationError(error)
            }
        }
    }

    private static func mapGenerationError(_ error: any Error) -> any Error {
        if error is CancellationError {
            return error
        }
        if let known = error as? HCOnDeviceIntelligenceError {
            return known
        }
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            if let sessionError = error as? LanguageModelSession.Error,
               sessionError == .concurrentRequests {
                return HCOnDeviceIntelligenceError.busy
            }
            if let modelError = error as? LanguageModelError {
                switch modelError {
                case .contextSizeExceeded:
                    return HCOnDeviceIntelligenceError.inputTooLong(
                        maxCharacters: HCOnDeviceIntelligenceLimits.maxPolishCharacters
                    )
                case .rateLimited:
                    return HCOnDeviceIntelligenceError.generationFailed("端侧模型调用过于频繁，请稍后再试")
                case .guardrailViolation, .refusal:
                    return HCOnDeviceIntelligenceError.generationFailed("内容触发本机安全策略，无法处理")
                case .unsupportedLanguageOrLocale:
                    return HCOnDeviceIntelligenceError.generationFailed("当前语言暂不受端侧模型支持")
                case .timeout:
                    return HCOnDeviceIntelligenceError.generationFailed("端侧推理超时，请重试")
                case .unsupportedCapability, .unsupportedTranscriptContent, .unsupportedGenerationGuide:
                    return HCOnDeviceIntelligenceError.generationFailed(modelError.localizedDescription)
                @unknown default:
                    return HCOnDeviceIntelligenceError.generationFailed(modelError.localizedDescription)
                }
            }
        }
        #endif
        return HCOnDeviceIntelligenceError.generationFailed(error.localizedDescription)
    }
}
#endif

// MARK: - Fallback Provider & Factory

/// Safe fallback used when `FoundationModels` is unavailable or OS < 26.0.
public struct HCUnsupportedOnDeviceIntelligenceProvider: HCOnDeviceIntelligenceProviding {
    public init() {}

    public func availability() -> HCOnDeviceModelAvailability {
        .unsupportedOS
    }

    public func suggestSessionTitle(from conversationExcerpt: String) async throws -> HCSessionTitleSuggestion {
        try Task.checkCancellation()
        guard !conversationExcerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HCOnDeviceIntelligenceError.emptyInput
        }
        throw HCOnDeviceIntelligenceError.modelUnavailable(.unsupportedOS)
    }

    public func polishDraft(_ draft: String) async throws -> HCPromptPolishResult {
        try Task.checkCancellation()
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HCOnDeviceIntelligenceError.emptyInput
        }
        throw HCOnDeviceIntelligenceError.modelUnavailable(.unsupportedOS)
    }
}

public enum HCOnDeviceIntelligenceProviderFactory {
    public static func makeDefaultProvider() -> any HCOnDeviceIntelligenceProviding {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            return HCAppleFoundationModelsProvider()
        }
        #endif
        return HCUnsupportedOnDeviceIntelligenceProvider()
    }
}

// MARK: - Serialized Executor & MainActor Service Facade

/// Actor coordinator guaranteeing strict non-reentrant serialization, input validation,
/// and cancellation checks for any injected `HCOnDeviceIntelligenceProviding`.
public actor HCOnDeviceIntelligenceExecutor {
    private let provider: any HCOnDeviceIntelligenceProviding
    private let gate = HCOnDeviceIntelligenceGate()

    public init(provider: any HCOnDeviceIntelligenceProviding) {
        self.provider = provider
    }

    public nonisolated func availability() -> HCOnDeviceModelAvailability {
        provider.availability()
    }

    public var pendingWaiterCount: Int {
        get async {
            await gate.pendingWaiterCount
        }
    }

    public func suggestSessionTitle(from conversationExcerpt: String) async throws -> HCSessionTitleSuggestion {
        try Task.checkCancellation()
        let trimmed = conversationExcerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw HCOnDeviceIntelligenceError.emptyInput
        }
        let current = provider.availability()
        guard current == .available else {
            throw HCOnDeviceIntelligenceError.modelUnavailable(current)
        }
        let injectedProvider = provider
        return try await gate.withExclusiveAccess {
            try Task.checkCancellation()
            let rechecked = injectedProvider.availability()
            guard rechecked == .available else {
                throw HCOnDeviceIntelligenceError.modelUnavailable(rechecked)
            }
            let raw = try await injectedProvider.suggestSessionTitle(from: trimmed)
            try Task.checkCancellation()
            return HCOnDeviceIntelligenceSanitizer.normalizeTitleSuggestion(
                title: raw.title,
                tags: raw.tags,
                fallbackExcerpt: trimmed
            )
        }
    }

    public func polishDraft(_ draft: String) async throws -> HCPromptPolishResult {
        try Task.checkCancellation()
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw HCOnDeviceIntelligenceError.emptyInput
        }
        guard trimmed.count <= HCOnDeviceIntelligenceLimits.maxPolishCharacters else {
            throw HCOnDeviceIntelligenceError.inputTooLong(
                maxCharacters: HCOnDeviceIntelligenceLimits.maxPolishCharacters
            )
        }
        let current = provider.availability()
        guard current == .available else {
            throw HCOnDeviceIntelligenceError.modelUnavailable(current)
        }
        let injectedProvider = provider
        return try await gate.withExclusiveAccess {
            try Task.checkCancellation()
            let rechecked = injectedProvider.availability()
            guard rechecked == .available else {
                throw HCOnDeviceIntelligenceError.modelUnavailable(rechecked)
            }
            let raw = try await injectedProvider.polishDraft(trimmed)
            try Task.checkCancellation()
            return try HCOnDeviceIntelligenceSanitizer.normalizePolishResult(
                polishedText: raw.polishedText,
                summaryOfChanges: raw.summaryOfChanges
            )
        }
    }
}

/// UI-facing coordinator for on-device Apple Intelligence assistance.
/// Keeps preference state outside frozen `AppStore` and enforces inline anti-reentrancy.
@MainActor
@Observable
public final class HCOnDeviceIntelligenceService {
    public static let shared = HCOnDeviceIntelligenceService()

    public let preferences: HCOnDeviceIntelligencePreferences
    @ObservationIgnored private let executor: HCOnDeviceIntelligenceExecutor
    @ObservationIgnored private var activeInlinePolishTask: Task<HCPromptPolishResult, any Error>?

    public private(set) var isPolishingDraft: Bool = false

    public init(
        provider: any HCOnDeviceIntelligenceProviding = HCOnDeviceIntelligenceProviderFactory.makeDefaultProvider(),
        preferences: HCOnDeviceIntelligencePreferences? = nil
    ) {
        self.executor = HCOnDeviceIntelligenceExecutor(provider: provider)
        self.preferences = preferences ?? HCOnDeviceIntelligencePreferences()
    }

    public var isEnabled: Bool {
        get { preferences.isEnabled }
        set { preferences.isEnabled = newValue }
    }

    public func availability() -> HCOnDeviceModelAvailability {
        executor.availability()
    }

    /// True only when the user toggle is on AND the on-device Apple Intelligence model is `.available`.
    public var canOfferInlineAssist: Bool {
        preferences.isEnabled && availability() == .available
    }

    public func pendingWaiterCount() async -> Int {
        await executor.pendingWaiterCount
    }

    public func suggestSessionTitle(from conversationExcerpt: String) async throws -> HCSessionTitleSuggestion {
        try Task.checkCancellation()
        guard preferences.isEnabled else {
            throw HCOnDeviceIntelligenceError.disabledByUser
        }
        return try await executor.suggestSessionTitle(from: conversationExcerpt)
    }

    public func polishDraft(_ draft: String) async throws -> HCPromptPolishResult {
        try Task.checkCancellation()
        guard preferences.isEnabled else {
            throw HCOnDeviceIntelligenceError.disabledByUser
        }
        return try await executor.polishDraft(draft)
    }

    /// Single-flight entry point for composer inline draft polish with explicit cancellation support.
    public func runInlineDraftPolish(_ draft: String) async throws -> HCPromptPolishResult {
        try Task.checkCancellation()
        guard preferences.isEnabled else {
            throw HCOnDeviceIntelligenceError.disabledByUser
        }
        guard !isPolishingDraft, activeInlinePolishTask == nil else {
            throw HCOnDeviceIntelligenceError.busy
        }
        isPolishingDraft = true
        let task = Task<HCPromptPolishResult, any Error> { [executor] in
            try await executor.polishDraft(draft)
        }
        activeInlinePolishTask = task
        defer {
            activeInlinePolishTask = nil
            isPolishingDraft = false
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func cancelInlinePolish() {
        activeInlinePolishTask?.cancel()
    }
}
