import Foundation
import Testing
@testable import HappyClawFeatureSupport

// MARK: - Deterministic Test Primitives (Zero Task.sleep)

private final class HCAsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    func signal() {
        let pending: [CheckedContinuation<Void, any Error>] = lock.withLock {
            guard !signaled else { return [] }
            signaled = true
            let all = waiters.map(\.continuation)
            waiters.removeAll()
            return all
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async throws {
        try Task.checkCancellation()
        let alreadySignaled: Bool = lock.withLock { signaled }
        if alreadySignaled { return }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Decision {
                    case resumeNow
                    case cancelled
                    case parked
                }
                let decision: Decision = lock.withLock {
                    if Task.isCancelled { return .cancelled }
                    if signaled { return .resumeNow }
                    waiters.append((id: waiterID, continuation: continuation))
                    return .parked
                }
                switch decision {
                case .resumeNow:
                    continuation.resume()
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .parked:
                    break
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }
}

private final class MockOnDeviceIntelligenceProvider: HCOnDeviceIntelligenceProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var stubbedAvailability: HCOnDeviceModelAvailability
    private var titleHandler: @Sendable (String) async throws -> HCSessionTitleSuggestion
    private var polishHandler: @Sendable (String) async throws -> HCPromptPolishResult

    private var _callCount = 0
    private var _inFlight = 0
    private var _maxInFlight = 0
    private var _executionLog: [String] = []

    init(
        availability: HCOnDeviceModelAvailability = .available,
        titleHandler: @escaping @Sendable (String) async throws -> HCSessionTitleSuggestion = { excerpt in
            HCSessionTitleSuggestion(
                title: "「\(excerpt.prefix(12))」",
                tags: [" #Swift ", "iOS", "swift", "并发", "多余标签"]
            )
        },
        polishHandler: @escaping @Sendable (String) async throws -> HCPromptPolishResult = { draft in
            HCPromptPolishResult(
                polishedText: "润色：\(draft)",
                summaryOfChanges: "精简语句并保留关键标识"
            )
        }
    ) {
        self.stubbedAvailability = availability
        self.titleHandler = titleHandler
        self.polishHandler = polishHandler
    }

    var callCount: Int { lock.withLock { _callCount } }
    var currentInFlight: Int { lock.withLock { _inFlight } }
    var maxObservedInFlight: Int { lock.withLock { _maxInFlight } }
    var executionLog: [String] { lock.withLock { _executionLog } }

    func setAvailability(_ next: HCOnDeviceModelAvailability) {
        lock.withLock { stubbedAvailability = next }
    }

    func availability() -> HCOnDeviceModelAvailability {
        lock.withLock { stubbedAvailability }
    }

    func suggestSessionTitle(from conversationExcerpt: String) async throws -> HCSessionTitleSuggestion {
        let handler: @Sendable (String) async throws -> HCSessionTitleSuggestion = lock.withLock {
            _callCount += 1
            _inFlight += 1
            _maxInFlight = max(_maxInFlight, _inFlight)
            _executionLog.append("title:\(conversationExcerpt)")
            return titleHandler
        }
        defer {
            lock.withLock { _inFlight -= 1 }
        }
        return try await handler(conversationExcerpt)
    }

    func polishDraft(_ draft: String) async throws -> HCPromptPolishResult {
        let handler: @Sendable (String) async throws -> HCPromptPolishResult = lock.withLock {
            _callCount += 1
            _inFlight += 1
            _maxInFlight = max(_maxInFlight, _inFlight)
            _executionLog.append("polish:\(draft)")
            return polishHandler
        }
        defer {
            lock.withLock { _inFlight -= 1 }
        }
        return try await handler(draft)
    }
}

private enum MockProviderFailure: LocalizedError, Equatable, Sendable {
    case syntheticFailure

    var errorDescription: String? { "模拟端侧推理异常" }
}

// MARK: - Test Suite

@Suite("HCOnDeviceIntelligenceTests")
@MainActor
struct HCOnDeviceIntelligenceTests {
    private func makePreferences() throws -> (HCOnDeviceIntelligencePreferences, UserDefaults, String) {
        let suite = "hc-on-device-intel-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        return (HCOnDeviceIntelligencePreferences(userDefaults: defaults), defaults, suite)
    }

    @Test("可用性枚举文案完整覆盖全部状态并区分可用标记")
    func availabilityStatusCopyCoversAllCases() {
        let cases: [(HCOnDeviceModelAvailability, Bool, String)] = [
            (.available, true, "可用"),
            (.deviceNotEligible, false, "设备不支持"),
            (.appleIntelligenceNotEnabled, false, "未开启"),
            (.modelNotReady, false, "下载中"),
            (.unsupportedOS, false, "系统不支持"),
            (.unavailable(reason: "地区受限"), false, "暂不可用"),
            (.unavailable(reason: "   "), false, "暂不可用"),
        ]

        for (state, expectedAvailable, expectedTitle) in cases {
            #expect(state.isAvailable == expectedAvailable)
            #expect(state.statusTitle == expectedTitle)
            #expect(!state.statusDetail.isEmpty)
        }
        #expect(HCOnDeviceModelAvailability.unavailable(reason: "地区受限").statusDetail.contains("地区受限"))
        #expect(!HCOnDeviceModelAvailability.unavailable(reason: "   ").statusDetail.contains("："))
    }

    @Test("独立偏好开关默认开启且在 UserDefaults 中跨实例持久化")
    func preferencesPersistAcrossReloadAndDefaultEnabled() throws {
        let (prefs, defaults, suite) = try makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(prefs.isEnabled)
        #expect(defaults.object(forKey: HCOnDeviceIntelligencePreferences.enabledDefaultsKey) == nil)

        prefs.isEnabled = false
        #expect(defaults.bool(forKey: HCOnDeviceIntelligencePreferences.enabledDefaultsKey) == false)

        let reloadedDisabled = HCOnDeviceIntelligencePreferences(userDefaults: defaults)
        #expect(!reloadedDisabled.isEnabled)

        reloadedDisabled.isEnabled = true
        let reloadedEnabled = HCOnDeviceIntelligencePreferences(userDefaults: defaults)
        #expect(reloadedEnabled.isEnabled)
    }

    @Test("内联辅助可见性与请求门控严格联动用户开关与模型可用性")
    func canOfferInlineAssistReflectsAvailabilityAndPreference() async throws {
        let (prefs, defaults, suite) = try makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let provider = MockOnDeviceIntelligenceProvider(availability: .available)
        let service = HCOnDeviceIntelligenceService(provider: provider, preferences: prefs)
        #expect(service.canOfferInlineAssist)

        prefs.isEnabled = false
        #expect(!service.canOfferInlineAssist)
        await #expect(throws: HCOnDeviceIntelligenceError.disabledByUser) {
            _ = try await service.polishDraft("测试草稿")
        }
        await #expect(throws: HCOnDeviceIntelligenceError.disabledByUser) {
            _ = try await service.suggestSessionTitle(from: "测试对话")
        }
        #expect(provider.callCount == 0)

        prefs.isEnabled = true
        for unavailableState: HCOnDeviceModelAvailability in [
            .deviceNotEligible,
            .appleIntelligenceNotEnabled,
            .modelNotReady,
            .unsupportedOS,
            .unavailable(reason: "离线资源受损"),
        ] {
            provider.setAvailability(unavailableState)
            #expect(!service.canOfferInlineAssist)
            await #expect(throws: HCOnDeviceIntelligenceError.modelUnavailable(unavailableState)) {
                _ = try await service.polishDraft("测试草稿")
            }
            await #expect(throws: HCOnDeviceIntelligenceError.modelUnavailable(unavailableState)) {
                _ = try await service.suggestSessionTitle(from: "测试对话")
            }
        }
        #expect(provider.callCount == 0)
    }

    @Test("空白输入与超长草稿在调用模型前被拦截")
    func emptyAndOversizedInputsAreRejectedBeforeProvider() async throws {
        let (prefs, defaults, suite) = try makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let provider = MockOnDeviceIntelligenceProvider(availability: .available)
        let service = HCOnDeviceIntelligenceService(provider: provider, preferences: prefs)

        for blank in ["", "   ", "\n\t  \r\n"] {
            await #expect(throws: HCOnDeviceIntelligenceError.emptyInput) {
                _ = try await service.suggestSessionTitle(from: blank)
            }
            await #expect(throws: HCOnDeviceIntelligenceError.emptyInput) {
                _ = try await service.polishDraft(blank)
            }
        }

        let oversized = String(repeating: "a", count: HCOnDeviceIntelligenceLimits.maxPolishCharacters + 1)
        await #expect(
            throws: HCOnDeviceIntelligenceError.inputTooLong(
                maxCharacters: HCOnDeviceIntelligenceLimits.maxPolishCharacters
            )
        ) {
            _ = try await service.polishDraft(oversized)
        }
        #expect(provider.callCount == 0)
    }

    @Test("Mock provider 成功规范化输出与失败错误透传")
    func mockProviderSuccessAndFailurePaths() async throws {
        let (prefs, defaults, suite) = try makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let successProvider = MockOnDeviceIntelligenceProvider(availability: .available)
        let service = HCOnDeviceIntelligenceService(provider: successProvider, preferences: prefs)

        let titleResult = try await service.suggestSessionTitle(from: "  排查 SyncCoordinator 重连状态机  ")
        #expect(titleResult.title == "排查 SyncCoord")
        #expect(titleResult.tags == ["Swift", "iOS", "并发"])
        #expect(titleResult.tags.count <= HCOnDeviceIntelligenceLimits.maxTagCount)

        let draft = "修复 `Packages/HappyClawSession/Sources/SyncCoordinator.swift` 中的重连逻辑"
        let polishResult = try await service.polishDraft(draft)
        #expect(polishResult.polishedText.contains("Packages/HappyClawSession/Sources/SyncCoordinator.swift"))
        #expect(!polishResult.summaryOfChanges.isEmpty)

        let failingProvider = MockOnDeviceIntelligenceProvider(
            availability: .available,
            polishHandler: { _ in throw MockProviderFailure.syntheticFailure }
        )
        let failingService = HCOnDeviceIntelligenceService(provider: failingProvider, preferences: prefs)
        await #expect(throws: MockProviderFailure.syntheticFailure) {
            _ = try await failingService.polishDraft("需要润色的草稿")
        }

        let emptyOutputProvider = MockOnDeviceIntelligenceProvider(
            availability: .available,
            polishHandler: { _ in HCPromptPolishResult(polishedText: "   ", summaryOfChanges: "") }
        )
        let emptyOutputService = HCOnDeviceIntelligenceService(provider: emptyOutputProvider, preferences: prefs)
        await #expect(throws: HCOnDeviceIntelligenceError.generationFailed("模型返回了空草稿")) {
            _ = try await emptyOutputService.polishDraft("需要润色的草稿")
        }
    }

    @Test("不支持系统版本的降级 provider 安全返回 unsupportedOS")
    func unsupportedProviderDegradesSafely() async throws {
        let provider = HCUnsupportedOnDeviceIntelligenceProvider()
        #expect(provider.availability() == .unsupportedOS)

        await #expect(throws: HCOnDeviceIntelligenceError.emptyInput) {
            _ = try await provider.polishDraft("   ")
        }
        await #expect(throws: HCOnDeviceIntelligenceError.modelUnavailable(.unsupportedOS)) {
            _ = try await provider.polishDraft("正文")
        }
        await #expect(throws: HCOnDeviceIntelligenceError.modelUnavailable(.unsupportedOS)) {
            _ = try await provider.suggestSessionTitle(from: "对话内容")
        }
    }

    @Test("已取消任务不会调用 provider 且返回 CancellationError")
    func preCancelledTaskExitsCleanlyWithoutRunningProvider() async throws {
        let (prefs, defaults, suite) = try makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let provider = MockOnDeviceIntelligenceProvider(availability: .available)
        let service = HCOnDeviceIntelligenceService(provider: provider, preferences: prefs)

        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.polishDraft("取消测试草稿")
        }

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(provider.callCount == 0)
    }

    @Test("Actor 串行门控确保并发请求不重叠且排队任务支持即时取消")
    func actorExecutorSerializesConcurrentRequestsAndCancelsQueuedWaiter() async throws {
        let (prefs, defaults, suite) = try makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstEntered = HCAsyncSignal()
        let releaseFirst = HCAsyncSignal()

        let provider = MockOnDeviceIntelligenceProvider(
            availability: .available,
            titleHandler: { excerpt in
                HCSessionTitleSuggestion(title: excerpt, tags: ["排队"])
            },
            polishHandler: { draft in
                if draft == "first" {
                    firstEntered.signal()
                    try await releaseFirst.wait()
                }
                return HCPromptPolishResult(polishedText: "done:\(draft)", summaryOfChanges: "ok")
            }
        )
        let service = HCOnDeviceIntelligenceService(provider: provider, preferences: prefs)

        let firstTask = Task {
            try await service.polishDraft("first")
        }
        try await firstEntered.wait()
        #expect(provider.currentInFlight == 1)

        let secondTask = Task {
            try await service.polishDraft("second")
        }
        let cancelledThirdTask = Task {
            try await service.suggestSessionTitle(from: "third")
        }

        while await service.pendingWaiterCount() < 2 {
            await Task.yield()
        }
        #expect(provider.currentInFlight == 1)
        #expect(provider.maxObservedInFlight == 1)

        cancelledThirdTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledThirdTask.value
        }
        #expect(await service.pendingWaiterCount() == 1)
        #expect(provider.currentInFlight == 1)

        releaseFirst.signal()

        let firstResult = try await firstTask.value
        let secondResult = try await secondTask.value
        #expect(firstResult.polishedText == "done:first")
        #expect(secondResult.polishedText == "done:second")
        #expect(provider.maxObservedInFlight == 1)
        #expect(provider.executionLog == ["polish:first", "polish:second"])
    }

    @Test("内联草稿润色防重入并支持中途取消与取消后恢复")
    func inlineDraftPolishPreventsReentrancyAndSupportsCancellation() async throws {
        let (prefs, defaults, suite) = try makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let entered = HCAsyncSignal()
        let holdFirst = HCAsyncSignal()

        let provider = MockOnDeviceIntelligenceProvider(
            availability: .available,
            polishHandler: { draft in
                if draft == "in-flight" {
                    entered.signal()
                    try await holdFirst.wait()
                }
                return HCPromptPolishResult(polishedText: "polished:\(draft)", summaryOfChanges: "精简")
            }
        )
        let service = HCOnDeviceIntelligenceService(provider: provider, preferences: prefs)

        let activeTask = Task { @MainActor in
            try await service.runInlineDraftPolish("in-flight")
        }
        try await entered.wait()
        #expect(service.isPolishingDraft)

        await #expect(throws: HCOnDeviceIntelligenceError.busy) {
            _ = try await service.runInlineDraftPolish("reentrant")
        }

        service.cancelInlinePolish()
        await #expect(throws: CancellationError.self) {
            _ = try await activeTask.value
        }
        #expect(!service.isPolishingDraft)

        let recovered = try await service.runInlineDraftPolish("after-cancel")
        #expect(recovered.polishedText == "polished:after-cancel")
        #expect(!service.isPolishingDraft)
        #expect(provider.executionLog == ["polish:in-flight", "polish:after-cancel"])
    }
}
