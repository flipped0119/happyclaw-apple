import Foundation
import Observation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawSession

@MainActor
@Observable
public final class SessionModelSelectionStore {
    // Each AppStore call creates a short-lived adapter. Concurrent adapters share
    // the account's live dictionaries and the window's existing busy leases.
    @ObservationIgnored private var bridge: AppStore?
    private let localScope: AccountTaskScope
    private let userDefaults: UserDefaults
    private let favoriteModelsDefaultsKey: String
    private let persistsFavorites: Bool
    private let onChatError: @MainActor (String) -> Void
    private let showToast: @MainActor (String) -> Void
    private let onHapticLight: @MainActor () -> Void
    private let onHapticMedium: @MainActor () -> Void

    public init(
        apiClient: HappyClawAPIClient? = nil,
        taskScope: AccountTaskScope = AccountTaskScope(),
        selectedWorkspaceJid: String? = nil,
        selectedSessionId: String? = nil,
        fallbackWorkspaceJid: String? = nil,
        userDefaults: UserDefaults = .standard,
        favoriteModelsDefaultsKey: String = "happyclaw.ios.favorite_models.v1",
        persistsFavorites: Bool = false,
        onChatError: @escaping @MainActor (String) -> Void = { _ in },
        onToast: @escaping @MainActor (String) -> Void = { _ in },
        onHapticLight: @escaping @MainActor () -> Void = {},
        onHapticMedium: @escaping @MainActor () -> Void = {}
    ) {
        localScope = taskScope
        self.userDefaults = userDefaults
        self.favoriteModelsDefaultsKey = favoriteModelsDefaultsKey
        self.persistsFavorites = persistsFavorites
        self.onChatError = onChatError
        self.showToast = onToast
        self.onHapticLight = onHapticLight
        self.onHapticMedium = onHapticMedium
        localApiClient = apiClient
        localSelectedWorkspaceJid = selectedWorkspaceJid
        localSelectedSessionId = selectedSessionId
        localFallbackWorkspaceJid = fallbackWorkspaceJid
        if persistsFavorites {
            localFavoriteModelKeys = userDefaults.stringArray(forKey: favoriteModelsDefaultsKey) ?? []
        }
    }

    static func bridged(to store: AppStore) -> SessionModelSelectionStore {
        let adapter = SessionModelSelectionStore(
            taskScope: store.taskScope,
            userDefaults: store.userDefaults,
            onChatError: { store.chatError = $0 },
            onToast: { store.showToast($0) },
            onHapticLight: { HCHaptics.light() },
            onHapticMedium: { HCHaptics.medium() }
        )
        adapter.bridge = store
        return adapter
    }

    public var taskScope: AccountTaskScope { bridge?.taskScope ?? localScope }

    @ObservationIgnored private var localApiClient: HappyClawAPIClient?
    public var apiClient: HappyClawAPIClient? {
        get { if let bridge { return bridge.apiClient } else { return localApiClient } }
        set { if let bridge { bridge.apiClient = newValue } else { localApiClient = newValue } }
    }

    private var localSelectedWorkspaceJid: String?
    public var selectedWorkspaceJid: String? {
        get { if let bridge { return bridge.selectedWorkspaceJid } else { return localSelectedWorkspaceJid } }
        set { if let bridge { bridge.selectedWorkspaceJid = newValue } else { localSelectedWorkspaceJid = newValue } }
    }

    private var localSelectedSessionId: String?
    public var selectedSessionId: String? {
        get { if let bridge { return bridge.selectedSessionId } else { return localSelectedSessionId } }
        set { if let bridge { bridge.selectedSessionId = newValue } else { localSelectedSessionId = newValue } }
    }

    private var localFallbackWorkspaceJid: String?
    public var fallbackWorkspaceJid: String? {
        if let bridge { return bridge.workspaces.first?.jid }
        return localFallbackWorkspaceJid
    }

    private var localModelOptionsByWorkspace: [String: [ModelOptionItem]] = [:]
    public var modelOptionsByWorkspace: [String: [ModelOptionItem]] {
        get { if let bridge { return bridge.modelOptionsByWorkspace } else { return localModelOptionsByWorkspace } }
        set { if let bridge { bridge.modelOptionsByWorkspace = newValue } else { localModelOptionsByWorkspace = newValue } }
    }

    private var localModelSelectionBySessionKey: [String: SessionModelSelectionState] = [:]
    public var modelSelectionBySessionKey: [String: SessionModelSelectionState] {
        get { if let bridge { return bridge.modelSelectionBySessionKey } else { return localModelSelectionBySessionKey } }
        set { if let bridge { bridge.modelSelectionBySessionKey = newValue } else { localModelSelectionBySessionKey = newValue } }
    }

    private var localModelSummaryBySessionKey: [String: SessionModelSummary] = [:]
    public var modelSummaryBySessionKey: [String: SessionModelSummary] {
        get { if let bridge { return bridge.modelSummaryBySessionKey } else { return localModelSummaryBySessionKey } }
        set { if let bridge { bridge.modelSummaryBySessionKey = newValue } else { localModelSummaryBySessionKey = newValue } }
    }

    private var localFavoriteModelKeys: [String] = []
    public var favoriteModelKeys: [String] {
        get { if let bridge { return bridge.favoriteModelKeys } else { return localFavoriteModelKeys } }
        set { if let bridge { bridge.favoriteModelKeys = newValue } else { localFavoriteModelKeys = newValue } }
    }

    private var localIsLoadingModelSelection: Bool = false
    public var isLoadingModelSelection: Bool {
        get { if let bridge { return bridge.isLoadingModelSelection } else { return localIsLoadingModelSelection } }
        set { if let bridge { bridge.isLoadingModelSelection = newValue } else { localIsLoadingModelSelection = newValue } }
    }

    private var localIsUpdatingModelSelection: Bool = false
    public var isUpdatingModelSelection: Bool {
        get { if let bridge { return bridge.isUpdatingModelSelection } else { return localIsUpdatingModelSelection } }
        set { if let bridge { bridge.isUpdatingModelSelection = newValue } else { localIsUpdatingModelSelection = newValue } }
    }

    private var localModelSelectionError: String?
    public var modelSelectionError: String? {
        get { if let bridge { return bridge.modelSelectionError } else { return localModelSelectionError } }
        set { if let bridge { bridge.modelSelectionError = newValue } else { localModelSelectionError = newValue } }
    }

    private var localModelUpdateError: String?
    public var modelUpdateError: String? {
        get { if let bridge { return bridge.modelUpdateError } else { return localModelUpdateError } }
        set { if let bridge { bridge.modelUpdateError = newValue } else { localModelUpdateError = newValue } }
    }

    @ObservationIgnored private var requestGenBySessionKey: [String: Int] = [:]
    private var modelSelectionRequestGenBySessionKey: [String: Int] {
        get { if let bridge { return bridge.modelSelectionRequestGenBySessionKey } else { return requestGenBySessionKey } }
        set { if let bridge { bridge.modelSelectionRequestGenBySessionKey = newValue } else { requestGenBySessionKey = newValue } }
    }

    @ObservationIgnored private var rollbackBySessionKey: [String: HCModelSelectionBaseline] = [:]
    private var modelSelectionRollbackBySessionKey: [String: HCModelSelectionBaseline] {
        get { if let bridge { return bridge.sharedData.modelSelectionRollbackBySessionKey } else { return rollbackBySessionKey } }
        set { if let bridge { bridge.sharedData.modelSelectionRollbackBySessionKey = newValue } else { rollbackBySessionKey = newValue } }
    }

    private enum BusyFlag: Hashable {
        case loading, updating

        @MainActor var appKey: ReferenceWritableKeyPath<AppStore, Bool> {
            self == .loading ? \.isLoadingModelSelection : \.isUpdatingModelSelection
        }
    }

    @ObservationIgnored private var busyRequests: [BusyFlag: Set<UUID>] = [:]

    private func beginBusy(_ flag: BusyFlag) -> UUID {
        if let bridge { return bridge.beginBusy(flag.appKey) }
        let request = UUID()
        busyRequests[flag, default: []].insert(request)
        if flag == .loading { isLoadingModelSelection = true } else { isUpdatingModelSelection = true }
        return request
    }

    private func endBusy(_ flag: BusyFlag, request: UUID, scope: AccountTaskScope) {
        if let bridge {
            bridge.endBusy(flag.appKey, request: request, scope: scope)
            return
        }
        guard !scope.isClosed, scope === taskScope, busyRequests[flag]?.remove(request) != nil else { return }
        let busy = !(busyRequests[flag]?.isEmpty ?? true)
        if flag == .loading { isLoadingModelSelection = busy } else { isUpdatingModelSelection = busy }
        if !busy { busyRequests[flag] = nil }
    }

    /// Explicitly load or retry model connections & selection for the active session/workspace.
    /// Surfaces real errors instead of silently showing "暂无可用模型连接".
    public func loadActiveModelSelection(force: Bool = false, workspaceJid: String? = nil, sessionId: String? = nil) async {
        let scope = taskScope
        let enforceLock = AppLockActionGate.enforcesExternalContinuationLock
        @MainActor func canContinue() -> Bool {
            guard let bridge else { return scope.isActive }
            return AppLockActionGate.allowsContinuation(bridge, scope: scope, enforce: enforceLock)
        }
        guard canContinue() else { return }
        guard let client = apiClient else {
            modelSelectionError = "尚未连接到服务器"
            return
        }
        guard let wsJid = workspaceJid ?? selectedWorkspaceJid ?? fallbackWorkspaceJid else {
            modelSelectionError = "请先选择工作区"
            return
        }
        let sid = sessionId ?? (workspaceJid == nil ? selectedSessionId : nil)
        let key = sid.map { SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: $0) }
        if !force,
           let key,
           let existing = modelSelectionBySessionKey[key],
           !existing.connections.isEmpty {
            return
        }
        let busyRequest = beginBusy(.loading)
        modelSelectionError = nil
        defer { endBusy(.loading, request: busyRequest, scope: scope) }
        do {
            if let sid, let key {
                let reqGen = modelSelectionRequestGenBySessionKey[key] ?? 0
                let selection = try await client.fetchModelSelection(workspaceJid: wsJid, sessionId: sid)
                guard canContinue(), (modelSelectionRequestGenBySessionKey[key] ?? 0) == reqGen,
                      modelSelectionRollbackBySessionKey[key] == nil else { return }
                applyModelSelectionState(selection, workspaceJid: wsJid, sessionKey: key)
            } else {
                let options = try await client.fetchModelOptions(workspaceJid: wsJid)
                guard canContinue() else { return }
                modelOptionsByWorkspace[wsJid] = options
            }
        } catch {
            guard canContinue() else { return }
            // Fall back to workspace-level model-options if session-level query failed (e.g. session not ready yet).
            if let fallbackOptions = try? await client.fetchModelOptions(workspaceJid: wsJid),
               !fallbackOptions.isEmpty {
                guard canContinue() else { return }
                modelOptionsByWorkspace[wsJid] = fallbackOptions
                modelSelectionError = nil
            } else {
                guard canContinue() else { return }
                modelSelectionError = error.localizedDescription
            }
        }
    }

    @discardableResult
    public func selectModel(_ option: ModelOptionItem, effort: String? = nil, workspaceJid: String? = nil, sessionId: String? = nil) async -> Bool {
        let wasUpdating = isUpdatingModelSelection
        let busyRequest = beginBusy(.updating)
        modelUpdateError = nil
        let scope = taskScope
        defer { endBusy(.updating, request: busyRequest, scope: scope) }
        guard option.usable else {
            modelUpdateError = option.needsReauth ? "该 Codex 连接需要重新授权" : "当前连接暂不可用"
            return false
        }
        guard let wsJid = workspaceJid ?? selectedWorkspaceJid, let sid = sessionId ?? selectedSessionId else { return false }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let currentSelection = modelSelectionBySessionKey[key]
        let currentSummary = modelSummaryBySessionKey[key] ?? SessionModelSummary(connectionName: "默认连接", model: "默认模型", effort: nil)
        let previousEffort = effort ?? currentSelection?.effectiveEffort ?? currentSummary.effort
        let chosenEffort = previousEffort.flatMap { option.efforts.contains($0) ? $0 : nil }
            ?? (option.efforts.contains(option.defaultEffort ?? "") ? option.defaultEffort : option.efforts.first)
        let effectiveName = option.isRelayPassthrough ? (option.provider ?? "中转站默认") : option.displayName
        if wasUpdating, currentSummary.model == option.model,
           currentSummary.modelConfigId == option.modelConfigId, currentSummary.effort == chosenEffort {
            return false
        }
        let displayedSelection = modelSelectionBySessionKey[key]
        let baseline = modelSelectionBaseline(for: key)
        let previousSelection = baseline.selection
        let previousSummary = baseline.summary

        // Monotonic per-session generation token prevents out-of-order responses or stale failures
        // from rolling back or overwriting a newer user selection during rapid switching (A -> B -> C).
        let reqGen = (modelSelectionRequestGenBySessionKey[key] ?? 0) + 1
        modelSelectionRequestGenBySessionKey[key] = reqGen
        defer { finishModelSelectionMutation(sessionKey: key, request: reqGen, scope: scope) }

        // Immediate optimistic update (0ms UI latency, eliminates frame drops while waiting for HTTP round-trip).
        modelSummaryBySessionKey[key] = SessionModelSummary(
            modelConfigId: option.modelConfigId,
            connectionName: option.provider,
            model: option.model.isEmpty ? effectiveName : option.model,
            effort: chosenEffort,
            isCustomSelection: true
        )
        if let base = displayedSelection {
            modelSelectionBySessionKey[key] = SessionModelSelectionState(
                selectedModelConfigId: option.modelConfigId,
                selectedModel: option.model,
                selectedEffort: chosenEffort,
                defaultSource: base.defaultSource,
                defaultModelConfigId: base.defaultModelConfigId,
                defaultModel: base.defaultModel,
                defaultEffort: base.defaultEffort,
                defaultConnectionMissing: base.defaultConnectionMissing,
                connections: base.connections,
                options: base.options
            )
        }
        guard let client = apiClient else {
            modelSelectionBySessionKey[key] = previousSelection
            modelSummaryBySessionKey[key] = previousSummary
            modelUpdateError = "尚未连接服务器"
            return false
        }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: option.modelConfigId,
                model: option.model,
                effort: chosenEffort
            )
            guard !scope.isClosed, modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            guard scope.isActive else { return false }
            showToast("已切换至 \(effectiveName)")
            return true
        } catch {
            guard !scope.isClosed, modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            modelSelectionBySessionKey[key] = previousSelection
            modelSummaryBySessionKey[key] = previousSummary
            guard scope.isActive else { return false }
            modelUpdateError = error.localizedDescription
            onChatError(error.localizedDescription)
            showToast("模型设置失败：\(error.localizedDescription)")
            return false
        }
    }

    public func applyEffortTarget(
        _ target: SessionModelSelectionState.EffortSwitchTarget,
        in selection: SessionModelSelectionState,
        workspaceJid: String? = nil,
        sessionId: String? = nil
    ) async {
        if let siblingModel = target.targetModel,
           let option = selection.options.first(where: {
               $0.model == siblingModel && $0.modelConfigId == target.modelConfigId
           }) {
            await selectModel(option, effort: target.passEffort ? target.effort : nil, workspaceJid: workspaceJid, sessionId: sessionId)
        } else {
            await selectEffort(target.effort, workspaceJid: workspaceJid, sessionId: sessionId)
        }
    }

    @discardableResult
    public func selectEffort(_ effort: String, workspaceJid: String? = nil, sessionId: String? = nil) async -> Bool {
        let busyRequest = beginBusy(.updating)
        modelUpdateError = nil
        let scope = taskScope
        defer { endBusy(.updating, request: busyRequest, scope: scope) }
        guard let wsJid = workspaceJid ?? selectedWorkspaceJid, let sid = sessionId ?? selectedSessionId else { return false }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let current = modelSelectionBySessionKey[key]
        if current?.effectiveEffort == effort { return true }

        let targetConfigId = current?.isCustomSelection == true
            ? current?.selectedModelConfigId
            : current?.defaultModelConfigId
        let targetModel = current?.isCustomSelection == true
            ? current?.selectedModel
            : current?.defaultModel

        let displayedSummary = modelSummaryBySessionKey[key]
        let baseline = modelSelectionBaseline(for: key)
        let previousSelection = baseline.selection
        let previousSummary = baseline.summary

        let reqGen = (modelSelectionRequestGenBySessionKey[key] ?? 0) + 1
        modelSelectionRequestGenBySessionKey[key] = reqGen
        defer { finishModelSelectionMutation(sessionKey: key, request: reqGen, scope: scope) }

        // Immediate optimistic update so switching reasoning effort responds on the very next frame (120fps)
        // without blocking on server round-trip or triggering unnecessary layout passes.
        if let base = current {
            modelSelectionBySessionKey[key] = SessionModelSelectionState(
                selectedModelConfigId: targetConfigId,
                selectedModel: targetModel,
                selectedEffort: effort,
                defaultSource: base.defaultSource,
                defaultModelConfigId: base.defaultModelConfigId,
                defaultModel: base.defaultModel,
                defaultEffort: base.defaultEffort,
                defaultConnectionMissing: base.defaultConnectionMissing,
                connections: base.connections,
                options: base.options
            )
        }
        if let existing = displayedSummary {
            modelSummaryBySessionKey[key] = SessionModelSummary(
                modelConfigId: existing.modelConfigId,
                connectionName: existing.connectionName,
                model: existing.model,
                effort: effort,
                isCustomSelection: targetConfigId != nil
            )
        }

        guard let client = apiClient else {
            modelSelectionBySessionKey[key] = previousSelection
            modelSummaryBySessionKey[key] = previousSummary
            modelUpdateError = "尚未连接服务器"
            return false
        }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: targetConfigId,
                model: targetModel,
                effort: effort
            )
            guard !scope.isClosed, modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            guard scope.isActive else { return false }
            showToast("推理强度已切换为 \(effort)")
            return true
        } catch {
            guard !scope.isClosed, modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            modelSelectionBySessionKey[key] = previousSelection
            modelSummaryBySessionKey[key] = previousSummary
            guard scope.isActive else { return false }
            modelUpdateError = error.localizedDescription
            onChatError(error.localizedDescription)
            showToast("切换推理强度失败：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    public func resetModelToDefault(workspaceJid: String? = nil, sessionId: String? = nil) async -> Bool {
        let busyRequest = beginBusy(.updating)
        modelUpdateError = nil
        let scope = taskScope
        defer { endBusy(.updating, request: busyRequest, scope: scope) }
        guard let wsJid = workspaceJid ?? selectedWorkspaceJid, let sid = sessionId ?? selectedSessionId else { return false }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let baseline = modelSelectionBaseline(for: key)
        let reqGen = (modelSelectionRequestGenBySessionKey[key] ?? 0) + 1
        modelSelectionRequestGenBySessionKey[key] = reqGen
        defer { finishModelSelectionMutation(sessionKey: key, request: reqGen, scope: scope) }
        guard let client = apiClient else { modelUpdateError = "尚未连接服务器"; return false }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: nil,
                model: nil,
                effort: nil
            )
            guard !scope.isClosed, modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            guard scope.isActive else { return false }
            showToast("已恢复默认模型")
            return true
        } catch {
            guard !scope.isClosed, modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            modelSelectionBySessionKey[key] = baseline.selection
            modelSummaryBySessionKey[key] = baseline.summary
            guard scope.isActive else { return false }
            modelUpdateError = error.localizedDescription
            showToast("模型设置失败：\(error.localizedDescription)")
            return false
        }
    }

    /// Concurrent optimistic writes share the last confirmed rollback point, rather
    /// than treating an earlier unconfirmed choice as confirmed server state.
    private func modelSelectionBaseline(for key: String) -> HCModelSelectionBaseline {
        if let baseline = modelSelectionRollbackBySessionKey[key] { return baseline }
        let baseline = HCModelSelectionBaseline(selection: modelSelectionBySessionKey[key], summary: modelSummaryBySessionKey[key])
        modelSelectionRollbackBySessionKey[key] = baseline
        return baseline
    }

    private func finishModelSelectionMutation(sessionKey: String, request: Int, scope: AccountTaskScope) {
        guard !scope.isClosed, modelSelectionRequestGenBySessionKey[sessionKey] == request else { return }
        modelSelectionRollbackBySessionKey[sessionKey] = nil
    }

    public func applyModelSelectionState(
        _ state: SessionModelSelectionState,
        workspaceJid: String,
        sessionKey: String
    ) {
        modelSelectionBySessionKey[sessionKey] = state
        if !state.options.isEmpty {
            modelOptionsByWorkspace[workspaceJid] = state.options
        }
        let effConfigId = state.effectiveModelConfigId
        let matchedOption = state.activeOption
        let modelDisplay: String = {
            if let matchedOption, !matchedOption.isRelayPassthrough {
                return matchedOption.model
            }
            if let effModel = state.effectiveModel, !effModel.isEmpty {
                return effModel
            }
            if !state.isCustomSelection && state.defaultSource == .none && state.options.isEmpty {
                return "默认模型"
            }
            return state.triggerLabel
        }()
        modelSummaryBySessionKey[sessionKey] = SessionModelSummary(
            modelConfigId: effConfigId ?? matchedOption?.modelConfigId,
            connectionName: state.activeConnection?.name ?? matchedOption?.provider ?? state.defaultSource.displayLabel,
            model: modelDisplay,
            effort: state.effectiveEffort,
            isCustomSelection: state.isCustomSelection
        )
    }

    public static func favoriteModelKey(configId: String?, model: String) -> String {
        "\(configId ?? "default")::\(model)"
    }

    public func isFavoriteModel(_ option: ModelOptionItem) -> Bool {
        favoriteModelKeys.contains(Self.favoriteModelKey(configId: option.modelConfigId, model: option.model))
    }

    public func toggleFavoriteModel(_ option: ModelOptionItem) {
        let key = Self.favoriteModelKey(configId: option.modelConfigId, model: option.model)
        if let idx = favoriteModelKeys.firstIndex(of: key) {
            favoriteModelKeys.remove(at: idx)
            onHapticLight()
        } else {
            favoriteModelKeys.insert(key, at: 0)
            onHapticMedium()
        }
        guard bridge?.persistsSessionState ?? persistsFavorites else { return }
        let defaultsKey = bridge?.scopedDefaultsKey(AppStore.favoriteModelsDefaultsKey) ?? favoriteModelsDefaultsKey
        userDefaults.set(favoriteModelKeys, forKey: defaultsKey)
    }
}
