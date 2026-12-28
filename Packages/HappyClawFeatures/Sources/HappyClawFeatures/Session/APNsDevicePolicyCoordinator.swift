import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Observation

/// Account-scoped coordinator implementing RFC-0002 §2.3–§2.5, §3.3, and §4.3:
/// five-state activation (`created → authenticated → bound → policyApplied → registered`),
/// cold-recovery binding reuse, explicit `GET /api/push/apns/status` probing without 5xx downgrade,
/// 9-field `ConfirmedDevicePolicy` convergence, 60s presence renewal gate, unified `canPublishPlaintext`
/// (with 15m TTL, wall-clock rollback defense, and `globalPrivacyRequestEpoch` out-of-order protection),
/// single-flight ordinary APNs flush, and fixed-generation `DeviceBoundEventTransport` snapshot binding.
@MainActor
@Observable
public final class APNsDevicePolicyCoordinator: AccountSessionDevicePolicyHook {
    public static let globalPreviewFreshnessTTLMs: Int64 = 900_000
    public static let serverLeaseRenewalMarginMs: Int64 = 86_400_000

    public private(set) var activationState: HCDevicePolicyActivationState = .created
    public private(set) var serverReportsPreviewPolicy: Bool = false
    public private(set) var latestGlobalHidePreview: Bool = true
    public private(set) var globalPreviewConfirmedAtMs: Int64?
    public private(set) var globalPrivacyRequestEpoch: UInt64 = 0
    public private(set) var confirmedPolicy: ConfirmedDevicePolicy?
    public private(set) var currentBindingIdentity: APNsDeviceIdentity?
    public private(set) var localMinAllowedPrivacyEpoch: Int = 1
    public private(set) var pendingPolicySync: Bool = false
    public private(set) var lastKnownPolicyRevision: Int = 0
    public private(set) var lastBindingTokenRevision: Int = 0
    public private(set) var localPrivacyGeneration: Int = 0
    public private(set) var allowedFleetInstanceIds: [String] = []
    public private(set) var revokedFleetInstanceIds: [String] = []
    public private(set) var lastDiagnosticMessage: String?

    @ObservationIgnored private weak var session: AccountSession?
    @ObservationIgnored private let bindingStore: any APNsBindingRecordStoring
    @ObservationIgnored private let transportProvider: MutableDeviceBindingSnapshotProvider?
    @ObservationIgnored private let expectedSessionGeneration: UInt64
    @ObservationIgnored private let appLock: AppLockCoordinator
    @ObservationIgnored private let preferences: PreferencesStore?
    @ObservationIgnored public let privacyGateCache: HCFleetLocalPrivacyGateCache
    @ObservationIgnored private let snapshotStoreProvider: @Sendable () -> HCSystemSnapshotStore?
    @ObservationIgnored private let reloadWidgetTimelines: (@MainActor () -> Void)?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let activeInstanceIDsProvider: (@MainActor () -> [String])?
    @ObservationIgnored private let timeSensitiveEnabledProvider: @Sendable () -> Bool

    @ObservationIgnored private var normalizedServerURL: String?
    @ObservationIgnored private var inFlightPendingFlushTask: Task<APNsRegistrationResult?, Never>?
    @ObservationIgnored private var inFlightPendingFlushToken: String?
    @ObservationIgnored private var isPreparedForClose: Bool = false
    @ObservationIgnored private var didReconnectWebSocketForBinding: Bool = false

    public init(
        session: AccountSession,
        bindingStore: any APNsBindingRecordStoring = APNsBindingKeychainStore(),
        transportProvider: MutableDeviceBindingSnapshotProvider? = nil,
        expectedSessionGeneration: UInt64 = 1,
        appLock: AppLockCoordinator = .shared,
        preferences: PreferencesStore? = nil,
        privacyGateCache: HCFleetLocalPrivacyGateCache = .shared,
        snapshotStoreProvider: @escaping @Sendable () -> HCSystemSnapshotStore? = HCSystemSnapshotStore.configured,
        reloadWidgetTimelines: (@MainActor () -> Void)? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        activeInstanceIDsProvider: (@MainActor () -> [String])? = nil,
        timeSensitiveEnabledProvider: @escaping @Sendable () -> Bool = { HCInfoPlistFlag.isEnabled("HappyClawTimeSensitiveEnabled") }
    ) {
        self.session = session
        self.bindingStore = bindingStore
        self.transportProvider = transportProvider
        self.expectedSessionGeneration = expectedSessionGeneration
        self.appLock = appLock
        self.preferences = preferences ?? session.store.appEnvironment?.preferences
        self.privacyGateCache = privacyGateCache
        self.snapshotStoreProvider = snapshotStoreProvider
        self.reloadWidgetTimelines = reloadWidgetTimelines
        self.now = now
        self.activeInstanceIDsProvider = activeInstanceIDsProvider
        self.timeSensitiveEnabledProvider = timeSensitiveEnabledProvider
    }

    // MARK: - Unified Plaintext Publishing Gate (RFC-0002 §2.5)

    public func currentTimeMs() -> Int64 { HCFleetLocalPrivacyGateCache.currentTimeMs(now: now()) }

    public func canPublishPlaintext(atMs nowMs: Int64? = nil) -> Bool {
        let resolvedNowMs = nowMs ?? currentTimeMs()
        guard !isPreparedForClose, !appLock.isEnabled, !appLock.effectiveIsLocked,
              !pendingPolicySync, serverReportsPreviewPolicy, !latestGlobalHidePreview,
              let confirmedAtMs = globalPreviewConfirmedAtMs else { return false }
        let ageMs = resolvedNowMs - confirmedAtMs
        guard ageMs >= 0 && ageMs < Self.globalPreviewFreshnessTTLMs else { return false }
        guard let policy = confirmedPolicy, policy.privacyMode == .full, !policy.globalHidePreview,
              policy.privacyEpoch >= localMinAllowedPrivacyEpoch,
              let serverLeaseUntilMs = policy.fullPreviewLeaseUntilMs,
              serverLeaseUntilMs > resolvedNowMs else { return false }
        return true
    }

    public func currentPlaintextLeaseExpiresAtMs(atMs nowMs: Int64? = nil) -> Int64? {
        let resolvedNowMs = nowMs ?? currentTimeMs()
        guard canPublishPlaintext(atMs: resolvedNowMs),
              let confirmedAtMs = globalPreviewConfirmedAtMs,
              let serverLeaseUntilMs = confirmedPolicy?.fullPreviewLeaseUntilMs else { return nil }
        return min(confirmedAtMs + Self.globalPreviewFreshnessTTLMs, serverLeaseUntilMs)
    }

    public func beginGlobalPrivacyRequest() -> UInt64 { globalPrivacyRequestEpoch }

    public func observeGlobalHidePreview(
        _ hidePreview: Bool,
        reportsPreviewPolicy: Bool,
        startedEpoch: UInt64,
        confirmedAtMs: Int64? = nil
    ) {
        let stampMs = confirmedAtMs ?? currentTimeMs()
        if !reportsPreviewPolicy {
            serverReportsPreviewPolicy = false
            latestGlobalHidePreview = true
            globalPreviewConfirmedAtMs = nil
            persistPrivacyGateAndSnapshot(tightening: true)
            return
        }
        if hidePreview {
            globalPrivacyRequestEpoch &+= 1
            serverReportsPreviewPolicy = true
            latestGlobalHidePreview = true
            globalPreviewConfirmedAtMs = stampMs
            if let existing = confirmedPolicy {
                confirmedPolicy = updatingPolicy(existing, globalHidePreview: true)
            }
            tightenPrivacyLocally(reason: "global_hide_preview", bumpMinEpoch: false, additionalRevoked: [])
            return
        }
        guard startedEpoch == globalPrivacyRequestEpoch else { return }
        serverReportsPreviewPolicy = true
        latestGlobalHidePreview = false
        globalPreviewConfirmedAtMs = stampMs
        if let existing = confirmedPolicy, existing.globalHidePreview {
            confirmedPolicy = updatingPolicy(existing, globalHidePreview: false)
        }
    }

    public func handleWebSocketGlobalHidePreview(_ hidePreview: Bool) {
        let epoch = beginGlobalPrivacyRequest()
        let wasHidden = latestGlobalHidePreview
        observeGlobalHidePreview(hidePreview, reportsPreviewPolicy: true, startedEpoch: epoch)
        if hidePreview {
            if let session, !session.isClosed, let hook = session.liveActivityCoordinator {
                session.taskScope.spawnKeyed("fleet.global-hide-preview") { await hook.handlePolicyOrPreferenceChange() }
            }
        } else if wasHidden && canPublishPlaintext() {
            persistPrivacyGateAndSnapshot(tightening: false)
        }
    }

    // MARK: - Five-State Activation (RFC-0002 §3.3)

    public func activateIfAuthenticated(reason: AccountSessionAuthReadinessReason) async {
        guard !isPreparedForClose, let session, !session.isClosed,
              session.store.persistsSessionState, let client = session.apiClient else { return }
        let rawServerURL = session.serverURL.isEmpty ? session.store.serverURLString : session.serverURL
        let normalized = ServerURLPolicy.normalize(rawServerURL)
        guard !normalized.isEmpty,
              let userId = session.store.currentUser?.id.trimmingCharacters(in: .whitespacesAndNewlines),
              !userId.isEmpty else { return }

        normalizedServerURL = normalized
        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: normalized, userId: userId)
        activationState = .authenticated

        var record = loadOrCreateRecord(normalizedServerURL: normalized)
        reconcileColdStartPrivacyGateSelfHeal(record: &record, accountHash: accountHash)

        // Step 1: Explicit capability probe (`GET /api/push/apns/status`). Never downgrade on 5xx / network failure.
        let statusStartedEpoch = beginGlobalPrivacyRequest()
        let serverStatus: APNsServerStatus?
        do {
            serverStatus = try await client.getAPNsStatus()
        } catch {
            lastDiagnosticMessage = "APNs 能力探测失败，保持等待重试：\(error.localizedDescription)"
            return
        }
        guard !isPreparedForClose, !session.isClosed, session.apiClient === client else { return }

        guard let serverStatus, serverStatus.deviceBindSupported else {
            if let serverStatus {
                observeGlobalHidePreview(serverStatus.hidePreview, reportsPreviewPolicy: serverStatus.reportsPreviewPolicy, startedEpoch: statusStartedEpoch)
            } else {
                observeGlobalHidePreview(true, reportsPreviewPolicy: false, startedEpoch: statusStartedEpoch)
            }
            activationState = .legacyConfirmed
            await transitionAPNsModeAndFlush(client: client, mode: .legacyConfirmed, bindingId: nil)
            persistPrivacyGateAndSnapshot(tightening: !canPublishPlaintext())
            return
        }
        observeGlobalHidePreview(serverStatus.hidePreview, reportsPreviewPolicy: serverStatus.reportsPreviewPolicy, startedEpoch: statusStartedEpoch)

        // Step 2: Explicit `POST /device-bind` (cold recovery reuses existing epoch; controlled rebind increments).
        let previousConfirmedPolicy = (record.accountHash == accountHash && record.userId == userId) ? record.confirmedPolicySummary : nil
        let shouldForceRebind = reason == .interactiveSignIn || record.bindingId == nil
            || record.userId != userId || record.accountHash != accountHash
            || localMinAllowedPrivacyEpoch >= HCFleetLocalPrivacyGate.maxPrivacyEpoch
        if shouldForceRebind && record.bindingId != nil {
            record.bindingEpoch += 1
            saveRecordLoggingFailure(record)
        }
        guard let bindResponse = await performDeviceBind(
            client: client, record: &record, userId: userId, accountHash: accountHash, allowRebindRetry: true
        ) else { return }
        guard !isPreparedForClose, !session.isClosed, session.apiClient === client else { return }

        applyBindResponse(bindResponse, to: &record, userId: userId, accountHash: accountHash)
        activationState = .bound

        // Step 3: Conditional 9-field `ConfirmedDevicePolicy` convergence (`PUT /device-policy`).
        if needsPolicySync(serverPolicy: bindResponse.policy, previousConfirmedSummary: previousConfirmedPolicy) {
            let synced = await pushPolicyToServer(reason: "activation")
            guard synced else {
                persistPrivacyGateAndSnapshot(tightening: true)
                return
            }
        } else {
            pendingPolicySync = false
        }
        guard !isPreparedForClose, !session.isClosed, session.apiClient === client else { return }
        activationState = .policyApplied
        persistPrivacyGateAndSnapshot(tightening: !canPublishPlaintext())

        // Step 4: Fixed-generation `DeviceBoundEventTransport` snapshot + `.bound(identity)` + single-flight flush.
        if let identity = currentBindingIdentity {
            let baseURL = await client.baseURL
            installTransportSnapshot(for: identity, baseURL: baseURL, session: session)
            await transitionAPNsModeAndFlush(client: client, mode: .bound(identity), bindingId: identity.bindingId)
        }
        guard !isPreparedForClose, !session.isClosed, session.apiClient === client else { return }
        activationState = .registered

        // Step 5: Reconcile Live Activities.
        await session.liveActivityCoordinator?.startAndReconcile()
    }

    // MARK: - Policy Sync, App Lock Toggle & Local Privacy Tightening

    public func syncPrivacyPolicyIfNeeded(reason: String) async {
        guard !isPreparedForClose, let session, !session.isClosed,
              activationState == .bound || activationState == .policyApplied || activationState == .registered else { return }
        _ = await pushPolicyToServer(reason: reason)
        guard !isPreparedForClose, !session.isClosed else { return }
        persistPrivacyGateAndSnapshot(tightening: !canPublishPlaintext())
        await session.liveActivityCoordinator?.handlePolicyOrPreferenceChange()
    }

    /// Invoked ONLY when the user explicitly toggles App Lock on/off in Settings (RFC-0002 §4.3).
    public func handleAppLockToggle(enabled: Bool, reason: String = "app_lock_toggle") async {
        guard !isPreparedForClose else { return }
        if enabled {
            tightenPrivacyLocally(reason: reason, bumpMinEpoch: true, additionalRevoked: [])
            pendingPolicySync = true
            if let session, !session.isClosed {
                await session.liveActivityCoordinator?.handlePolicyOrPreferenceChange()
            }
            if activationState == .bound || activationState == .policyApplied || activationState == .registered {
                _ = await pushPolicyToServer(reason: reason)
            }
        } else {
            let neededRebind = bumpLocalMinAllowedPrivacyEpochAndPersist()
            pendingPolicySync = true
            allowedFleetInstanceIds = []
            persistPrivacyGateAndSnapshot(tightening: true)
            if neededRebind {
                guard await performControlledRebindForEpochCeiling() else { return }
            }
            if activationState == .bound || activationState == .policyApplied || activationState == .registered {
                let synced = await pushPolicyToServer(reason: reason)
                if synced && canPublishPlaintext() {
                    allowedFleetInstanceIds = []
                    localPrivacyGeneration += 1
                    persistPrivacyGateAndSnapshot(tightening: false)
                } else {
                    persistPrivacyGateAndSnapshot(tightening: true)
                }
                if let session, !session.isClosed {
                    await session.liveActivityCoordinator?.handlePolicyOrPreferenceChange()
                }
            }
        }
    }

    /// Strictly local privacy tightening (0 REST). Follows RFC-0002 §2.5 write order:
    /// invalidate `privacy-gate.json` first (unlink all on write error) → persist Keychain floor → redacted snapshot.
    public func tightenPrivacyLocally(reason: String, bumpMinEpoch: Bool, additionalRevoked: [String]) {
        let discovered = (activeInstanceIDsProvider?() ?? []) + allowedFleetInstanceIds + additionalRevoked
        revokedFleetInstanceIds = HCFleetLocalPrivacyGate.appendingRevoked(revokedFleetInstanceIds, adding: discovered)
        allowedFleetInstanceIds = []
        if bumpMinEpoch {
            _ = bumpLocalMinAllowedPrivacyEpochAndPersist(persistKeychainNow: false)
            pendingPolicySync = true
        }
        localPrivacyGeneration += 1
        lastDiagnosticMessage = "隐私门禁已收紧（\(reason)）"

        let wroteGate = writeRedactedGateOrUnlink()
        if bumpMinEpoch { persistCurrentMinAllowedEpochToKeychain() }
        if wroteGate, let session, !session.isClosed {
            SystemIntegrationCoordinator.publishSystemSnapshot(
                for: session.store, appLock: appLock,
                snapshotStoreProvider: snapshotStoreProvider, reloadWidgetTimelines: reloadWidgetTimelines
            )
        } else {
            reloadWidgetTimelines?()
        }
    }

    // MARK: - Device Presence Heartbeat (RFC-0002 §2.4 & §4.3)

    public func sendForegroundPresenceIfEligible() async { await sendPresence(foreground: true) }
    public func sendBackgroundPresenceIfEligible() async { await sendPresence(foreground: false) }

    private func sendPresence(foreground: Bool) async {
        guard !isPreparedForClose, let session, !session.isClosed,
              let client = session.apiClient, let identity = currentBindingIdentity,
              activationState == .policyApplied || activationState == .registered else { return }
        let shouldRenew = !appLock.isEnabled && !appLock.effectiveIsLocked && !pendingPolicySync
            && confirmedPolicy?.privacyMode == .full && !latestGlobalHidePreview
        let startedEpoch = beginGlobalPrivacyRequest()
        let body = APNsDevicePresenceRequest(
            deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
            foreground: foreground, visibleChatJid: session.store.activeSessionKey,
            visibleAgentId: session.store.selectedSessionId,
            renewFullPreview: shouldRenew ? true : nil,
            expectedPolicyRevision: shouldRenew ? confirmedPolicy?.policyRevision : nil
        )
        do {
            let response = try await client.sendAPNsDevicePresence(body)
            guard !isPreparedForClose, !session.isClosed, session.apiClient === client else { return }
            observeGlobalHidePreview(response.globalHidePreview, reportsPreviewPolicy: true, startedEpoch: startedEpoch)
            if let existing = confirmedPolicy {
                let updated = updatingPolicy(
                    existing,
                    fullPreviewLeaseUntilMs: response.fullPreviewLeaseUntilMs ?? existing.fullPreviewLeaseUntilMs,
                    globalHidePreview: latestGlobalHidePreview
                )
                confirmedPolicy = updated
                updatePersistedBindingRecord { $0.confirmedPolicySummary = updated }
            }
            persistPrivacyGateAndSnapshot(tightening: !canPublishPlaintext())
        } catch let error as HappyClawAPIError where Self.isBindingConflict(error) {
            lastDiagnosticMessage = "设备绑定已变更，暂停在场心跳"
        } catch {
            HCDiagnosticSink.record(category: .app, level: .warning, title: "APNs device presence heartbeat failed", detail: error.localizedDescription)
        }
    }

    // MARK: - Live Activity Admission, Record Persistence & Teardown

    @discardableResult
    public func admitLiveActivityInstanceIfEligible(fleetInstanceId: String, createdPrivacyEpoch: Int, contentRedacted: Bool) -> Bool {
        guard !fleetInstanceId.isEmpty, !contentRedacted, canPublishPlaintext(),
              createdPrivacyEpoch >= localMinAllowedPrivacyEpoch,
              !revokedFleetInstanceIds.contains(fleetInstanceId) else { return false }
        if !allowedFleetInstanceIds.contains(fleetInstanceId) {
            allowedFleetInstanceIds.append(fleetInstanceId)
            _ = writeCurrentPrivacyGate()
        }
        return true
    }

    public func revokeLiveActivityInstance(_ fleetInstanceId: String) {
        guard !fleetInstanceId.isEmpty else { return }
        allowedFleetInstanceIds.removeAll { $0 == fleetInstanceId }
        revokedFleetInstanceIds = HCFleetLocalPrivacyGate.appendingRevoked(revokedFleetInstanceIds, adding: [fleetInstanceId])
        _ = writeCurrentPrivacyGate()
    }

    public func currentBindingRecord() -> APNsPersistedBindingRecord? {
        guard let normalizedServerURL else { return nil }
        return bindingStore.load(forNormalizedServerURL: normalizedServerURL)
    }

    public func updatePersistedBindingRecord(_ mutate: (inout APNsPersistedBindingRecord) -> Void) {
        guard let normalizedServerURL else { return }
        var record = bindingStore.load(forNormalizedServerURL: normalizedServerURL)
            ?? APNsPersistedBindingRecord(normalizedServerURL: normalizedServerURL)
        mutate(&record)
        saveRecordLoggingFailure(record)
    }

    public func recordOrdinaryAPNsRegistrationId(_ registrationId: String, forToken token: String) {
        guard !registrationId.isEmpty, !token.isEmpty, let bindingId = currentBindingIdentity?.bindingId else { return }
        updatePersistedBindingRecord { $0.setOrdinaryRegistrationId(registrationId, bindingId: bindingId, token: token) }
    }

    public func updateBindingTokenRevision(_ revision: Int) { lastBindingTokenRevision = max(lastBindingTokenRevision, revision) }

    public func prepareForClose(reason: AccountCloseReason) {
        if let store = session?.store {
            AccountSessionAPNsTeardown.stashContext(captureAPNsTeardownContext(), for: store)
        }
        isPreparedForClose = true
        activationState = .revoked
        transportProvider?.advanceGeneration()
        let isSignOutOrSwitch: Bool = {
            if reason.clearsCredentials || reason == .switchAccount { return true }
            if case .signOut = reason { return true }
            return false
        }()
        if isSignOutOrSwitch {
            tightenPrivacyLocally(reason: "session_close_\(reason)", bumpMinEpoch: false, additionalRevoked: [])
            privacyGateCache.unlinkAllSensitiveFiles(in: snapshotStoreProvider()?.directory)
        }
    }

    public func stop(reason: AccountCloseReason) async {
        _ = await inFlightPendingFlushTask?.value
        inFlightPendingFlushTask = nil
        inFlightPendingFlushToken = nil
    }

    func captureAPNsTeardownContext() -> APNsSessionTeardownContext {
        let identity = currentBindingIdentity
        var registrationIdsByToken: [String: String] = [:]
        if let identity, let record = currentBindingRecord() {
            let prefix = "\(record.normalizedServerURL)|\(identity.bindingId)|"
            for (scopeKey, regId) in record.ordinaryRegistrationIdsByScopeKey where scopeKey.hasPrefix(prefix) {
                let token = String(scopeKey.dropFirst(prefix.count))
                if !token.isEmpty && !regId.isEmpty { registrationIdsByToken[token] = regId }
            }
        }
        return APNsSessionTeardownContext(
            accountHash: identity?.accountHash, bindingId: identity?.bindingId,
            deviceId: identity?.deviceId, deviceSecret: identity?.deviceSecret,
            ordinaryRegistrationIdsByToken: registrationIdsByToken,
            inFlightPendingFlushTask: inFlightPendingFlushTask,
            inFlightPendingFlushToken: inFlightPendingFlushToken,
            wasBoundMode: identity != nil
        )
    }

    // MARK: - Private Helpers

    private func loadOrCreateRecord(normalizedServerURL: String) -> APNsPersistedBindingRecord {
        if let existing = bindingStore.load(forNormalizedServerURL: normalizedServerURL),
           APNsIdentityHashing.isValidDeviceSecretHex(existing.deviceSecret), !existing.deviceId.isEmpty {
            return existing
        }
        let created = APNsPersistedBindingRecord(normalizedServerURL: normalizedServerURL)
        saveRecordLoggingFailure(created)
        return created
    }

    private func reconcileColdStartPrivacyGateSelfHeal(record: inout APNsPersistedBindingRecord, accountHash: String) {
        guard record.accountHash == accountHash, record.bindingId != nil else {
            localMinAllowedPrivacyEpoch = 1
            return
        }
        let gate = privacyGateCache.currentGate()
        let serverEpoch = record.confirmedPolicySummary?.privacyEpoch ?? 1
        if let gate, gate.accountHash == accountHash, gate.bindingTag == record.bindingTag {
            revokedFleetInstanceIds = gate.revokedFleetInstanceIds
            if gate.redacted && gate.minAllowedPrivacyEpoch >= record.minAllowedPrivacyEpoch {
                let nextFloor = min(max(record.minAllowedPrivacyEpoch, max(gate.minAllowedPrivacyEpoch, serverEpoch)) + 1, HCFleetLocalPrivacyGate.maxPrivacyEpoch)
                localMinAllowedPrivacyEpoch = nextFloor
                record.minAllowedPrivacyEpoch = nextFloor
                pendingPolicySync = true
                saveRecordLoggingFailure(record)
                return
            }
        } else if gate == nil && record.confirmedPolicySummary?.privacyMode == .full {
            let nextFloor = min(max(record.minAllowedPrivacyEpoch, serverEpoch) + 1, HCFleetLocalPrivacyGate.maxPrivacyEpoch)
            localMinAllowedPrivacyEpoch = nextFloor
            record.minAllowedPrivacyEpoch = nextFloor
            pendingPolicySync = true
            saveRecordLoggingFailure(record)
            return
        }
        localMinAllowedPrivacyEpoch = max(1, record.minAllowedPrivacyEpoch)
    }

    private func performDeviceBind(
        client: HappyClawAPIClient, record: inout APNsPersistedBindingRecord,
        userId: String, accountHash: String, allowRebindRetry: Bool
    ) async -> APNsDeviceBindResponse? {
        let startedEpoch = beginGlobalPrivacyRequest()
        let req = APNsDeviceBindRequest(
            deviceId: record.deviceId, deviceSecret: record.deviceSecret, accountHash: accountHash,
            bindingEpoch: record.bindingEpoch, expectedServerGeneration: record.serverGeneration,
            supportsVersionedWorkItemActions: true
        )
        do {
            let response = try await client.bindAPNsDevice(req)
            observeGlobalHidePreview(response.policy.globalHidePreview, reportsPreviewPolicy: true, startedEpoch: startedEpoch)
            return response
        } catch let error as HappyClawAPIError {
            if allowRebindRetry, Self.isRebindRequired(error) {
                let minNext = Self.extractMinNextEpoch(from: error) ?? (record.bindingEpoch + 1)
                record.bindingEpoch = max(record.bindingEpoch + 1, minNext)
                record.serverGeneration = nil
                saveRecordLoggingFailure(record)
                return await performDeviceBind(client: client, record: &record, userId: userId, accountHash: accountHash, allowRebindRetry: false)
            }
            if Self.isStaleBindingEpoch(error) || Self.isBindingMismatch(error) {
                lastDiagnosticMessage = "旧绑定世代已过期，中止设备绑定"
                return nil
            }
            lastDiagnosticMessage = "设备绑定失败：\(error.localizedDescription)"
            return nil
        } catch {
            lastDiagnosticMessage = "设备绑定失败：\(error.localizedDescription)"
            return nil
        }
    }

    private func applyBindResponse(_ response: APNsDeviceBindResponse, to record: inout APNsPersistedBindingRecord, userId: String, accountHash: String) {
        if response.reused {
            record.userId = userId
            record.accountHash = accountHash
            record.bindingId = response.bindingId
            record.bindingTag = response.bindingTag
            record.bindingEpoch = response.bindingEpoch
            record.serverGeneration = response.serverGeneration
            record.confirmedPolicySummary = response.policy
            localMinAllowedPrivacyEpoch = max(localMinAllowedPrivacyEpoch, response.policy.privacyEpoch)
            record.minAllowedPrivacyEpoch = localMinAllowedPrivacyEpoch
        } else {
            record.bindingEpoch = response.bindingEpoch
            record.resetBindingScopedStateForNewBinding(
                userId: userId, accountHash: accountHash, bindingId: response.bindingId,
                bindingTag: response.bindingTag, serverGeneration: response.serverGeneration, confirmedPolicy: response.policy
            )
            localMinAllowedPrivacyEpoch = max(1, response.policy.privacyEpoch)
            allowedFleetInstanceIds = []
            revokedFleetInstanceIds = []
        }
        saveRecordLoggingFailure(record)
        confirmedPolicy = response.policy
        lastKnownPolicyRevision = response.policy.policyRevision
        lastBindingTokenRevision = response.bindingTokenRevision
        currentBindingIdentity = APNsDeviceIdentity(
            deviceId: record.deviceId, deviceSecret: record.deviceSecret, bindingId: response.bindingId,
            bindingTag: response.bindingTag, accountHash: accountHash,
            bindingEpoch: response.bindingEpoch, serverGeneration: response.serverGeneration
        )
    }

    private func desiredPolicyValues() -> (privacyMode: APNsPrivacyMode, badgeEnabled: Bool, timeSensitiveEnabled: Bool, liveActivityEnabled: Bool, supportsV2: Bool) {
        let mode: APNsPrivacyMode = (appLock.isEnabled || appLock.effectiveIsLocked) ? .redacted : .full
        return (mode, session?.store.pendingBadgeEnabled ?? true, timeSensitiveEnabledProvider(), preferences?.liveActivitiesEnabled ?? true, true)
    }

    private func needsPolicySync(serverPolicy: ConfirmedDevicePolicy, previousConfirmedSummary: ConfirmedDevicePolicy?) -> Bool {
        if serverPolicy.policyRevision == 0 || previousConfirmedSummary == nil || pendingPolicySync { return true }
        if serverPolicy.privacyEpoch < localMinAllowedPrivacyEpoch { return true }
        let d = desiredPolicyValues()
        if serverPolicy.privacyMode != d.privacyMode || serverPolicy.badgeEnabled != d.badgeEnabled
            || serverPolicy.timeSensitiveEnabled != d.timeSensitiveEnabled
            || serverPolicy.liveActivityEnabled != d.liveActivityEnabled
            || serverPolicy.supportsVersionedWorkItemActions != d.supportsV2 { return true }
        if d.privacyMode == .full {
            let nowMs = currentTimeMs()
            guard let leaseUntil = serverPolicy.fullPreviewLeaseUntilMs,
                  leaseUntil - nowMs > Self.serverLeaseRenewalMarginMs else { return true }
        }
        return false
    }

    private func pushPolicyToServer(reason: String) async -> Bool {
        guard !isPreparedForClose, let session, !session.isClosed, let client = session.apiClient else { return false }
        if localMinAllowedPrivacyEpoch > HCFleetLocalPrivacyGate.maxPrivacyEpoch {
            guard await performControlledRebindForEpochCeiling() else { return false }
        }
        guard let identity = currentBindingIdentity else { return false }
        let d = desiredPolicyValues()
        let nextRevision = max(lastKnownPolicyRevision, confirmedPolicy?.policyRevision ?? 0) + 1
        let clampedMinEpoch = min(max(localMinAllowedPrivacyEpoch, HCFleetLocalPrivacyGate.minPrivacyEpoch), HCFleetLocalPrivacyGate.maxPrivacyEpoch)
        let startedEpoch = beginGlobalPrivacyRequest()
        let body = APNsDevicePolicyRequest(
            deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
            policyRevision: nextRevision, minimumPrivacyEpoch: clampedMinEpoch,
            privacyMode: d.privacyMode, badgeEnabled: d.badgeEnabled, timeSensitiveEnabled: d.timeSensitiveEnabled,
            liveActivityEnabled: d.liveActivityEnabled, supportsVersionedWorkItemActions: d.supportsV2
        )
        do {
            let response = try await client.updateAPNsDevicePolicy(body)
            guard !isPreparedForClose, !session.isClosed, session.apiClient === client else { return false }
            observeGlobalHidePreview(response.policy.globalHidePreview, reportsPreviewPolicy: true, startedEpoch: startedEpoch)
            confirmedPolicy = response.policy
            lastKnownPolicyRevision = max(nextRevision, response.policy.policyRevision)
            let converged = response.policy.privacyEpoch >= localMinAllowedPrivacyEpoch && response.policy.privacyMode == d.privacyMode
            pendingPolicySync = !converged
            updatePersistedBindingRecord { record in
                record.confirmedPolicySummary = response.policy
                record.minAllowedPrivacyEpoch = max(record.minAllowedPrivacyEpoch, localMinAllowedPrivacyEpoch)
            }
            lastDiagnosticMessage = converged ? nil : "策略同步待收敛（\(reason)）"
            return converged
        } catch let error as HappyClawAPIError where Self.isRebindRequired(error) {
            if await performControlledRebindForEpochCeiling() {
                return await pushPolicyToServer(reason: "\(reason)_rebound")
            }
            pendingPolicySync = true
            return false
        } catch {
            pendingPolicySync = true
            lastDiagnosticMessage = "设备策略同步失败（\(reason)）：\(error.localizedDescription)"
            return false
        }
    }

    private func performControlledRebindForEpochCeiling() async -> Bool {
        guard !isPreparedForClose, let session, !session.isClosed, let client = session.apiClient,
              let normalizedServerURL,
              let userId = session.store.currentUser?.id.trimmingCharacters(in: .whitespacesAndNewlines),
              !userId.isEmpty else { return false }
        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: normalizedServerURL, userId: userId)
        var record = loadOrCreateRecord(normalizedServerURL: normalizedServerURL)
        record.bindingEpoch += 1
        record.serverGeneration = nil
        saveRecordLoggingFailure(record)
        guard let bindResponse = await performDeviceBind(
            client: client, record: &record, userId: userId, accountHash: accountHash, allowRebindRetry: false
        ) else { return false }
        applyBindResponse(bindResponse, to: &record, userId: userId, accountHash: accountHash)
        if let identity = currentBindingIdentity {
            let baseURL = await client.baseURL
            installTransportSnapshot(for: identity, baseURL: baseURL, session: session)
            await client.setAPNsRegistrationMode(.bound(identity))
        }
        return true
    }

    @discardableResult
    private func bumpLocalMinAllowedPrivacyEpochAndPersist(persistKeychainNow: Bool = true) -> Bool {
        let currentBase = max(localMinAllowedPrivacyEpoch, confirmedPolicy?.privacyEpoch ?? 1)
        let reachedCeiling = currentBase >= HCFleetLocalPrivacyGate.maxPrivacyEpoch
        localMinAllowedPrivacyEpoch = reachedCeiling ? HCFleetLocalPrivacyGate.maxPrivacyEpoch : (currentBase + 1)
        if persistKeychainNow { persistCurrentMinAllowedEpochToKeychain() }
        return reachedCeiling
    }

    private func persistCurrentMinAllowedEpochToKeychain() {
        updatePersistedBindingRecord {
            $0.minAllowedPrivacyEpoch = min(max(localMinAllowedPrivacyEpoch, HCFleetLocalPrivacyGate.minPrivacyEpoch), HCFleetLocalPrivacyGate.maxPrivacyEpoch)
        }
    }

    private func installTransportSnapshot(for identity: APNsDeviceIdentity, baseURL: URL, session: AccountSession) {
        guard let transportProvider else { return }
        let snapshot = DeviceBindingTransportSnapshot(
            sessionGeneration: expectedSessionGeneration, authorizedBaseURL: baseURL,
            deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId
        )
        if transportProvider.install(snapshot), session.store.wsConnected, !didReconnectWebSocketForBinding, let wsClient = session.wsClient {
            didReconnectWebSocketForBinding = true
            session.taskScope.spawnKeyed("apns.ws.rebind") {
                await wsClient.disconnect()
                await wsClient.resume()
            }
        }
    }

    private func transitionAPNsModeAndFlush(client: HappyClawAPIClient, mode: HappyClawAPIClient.APNsRegistrationMode, bindingId: String?) async {
        let pendingToken = await client.pendingOrdinaryAPNsRegistration()?.deviceTokenHex
        inFlightPendingFlushToken = pendingToken
        let flushTask = Task<APNsRegistrationResult?, Never> { await client.setAPNsRegistrationModeAndFlushPending(mode) }
        inFlightPendingFlushTask = flushTask
        let result = await flushTask.value
        inFlightPendingFlushTask = nil
        inFlightPendingFlushToken = nil
        guard !isPreparedForClose else { return }
        if let result, result.serverAccepted, let token = pendingToken,
           let regId = result.registrationId, !regId.isEmpty, let bindingId {
            updatePersistedBindingRecord { $0.setOrdinaryRegistrationId(regId, bindingId: bindingId, token: token) }
            APNsPushCenter.shared.applyRegistrationResult(result)
        }
    }

    @discardableResult
    private func writeRedactedGateOrUnlink() -> Bool {
        let dir = snapshotStoreProvider()?.directory
        let gate = HCFleetLocalPrivacyGate(
            accountHash: currentBindingIdentity?.accountHash ?? "", bindingTag: currentBindingIdentity?.bindingTag ?? "",
            privacyGeneration: localPrivacyGeneration, minAllowedPrivacyEpoch: localMinAllowedPrivacyEpoch,
            redacted: true, allowedFleetInstanceIds: [], revokedFleetInstanceIds: revokedFleetInstanceIds,
            leaseExpiresAtMs: 0, updatedAtMs: currentTimeMs()
        )
        do {
            try privacyGateCache.write(gate, to: dir)
            return true
        } catch {
            privacyGateCache.unlinkAllSensitiveFiles(in: dir)
            return false
        }
    }

    @discardableResult
    private func writeCurrentPrivacyGate() -> Bool {
        let dir = snapshotStoreProvider()?.directory
        let nowMs = currentTimeMs()
        let allowed = canPublishPlaintext(atMs: nowMs)
        let leaseUntil = allowed ? (currentPlaintextLeaseExpiresAtMs(atMs: nowMs) ?? 0) : 0
        let gate = HCFleetLocalPrivacyGate(
            accountHash: currentBindingIdentity?.accountHash ?? "", bindingTag: currentBindingIdentity?.bindingTag ?? "",
            privacyGeneration: localPrivacyGeneration, minAllowedPrivacyEpoch: localMinAllowedPrivacyEpoch,
            redacted: !allowed, allowedFleetInstanceIds: allowed ? allowedFleetInstanceIds : [],
            revokedFleetInstanceIds: revokedFleetInstanceIds, leaseExpiresAtMs: leaseUntil, updatedAtMs: nowMs
        )
        do {
            try privacyGateCache.write(gate, to: dir)
            return true
        } catch {
            if !allowed { privacyGateCache.unlinkAllSensitiveFiles(in: dir) }
            return false
        }
    }

    private func persistPrivacyGateAndSnapshot(tightening: Bool) {
        if tightening {
            let wroteGate = writeRedactedGateOrUnlink()
            if wroteGate, let session, !session.isClosed {
                SystemIntegrationCoordinator.publishSystemSnapshot(
                    for: session.store, appLock: appLock,
                    snapshotStoreProvider: snapshotStoreProvider, reloadWidgetTimelines: reloadWidgetTimelines
                )
            } else {
                reloadWidgetTimelines?()
            }
        } else {
            if let session, !session.isClosed {
                SystemIntegrationCoordinator.publishSystemSnapshot(
                    for: session.store, appLock: appLock,
                    snapshotStoreProvider: snapshotStoreProvider, reloadWidgetTimelines: nil
                )
            }
            _ = writeCurrentPrivacyGate()
            reloadWidgetTimelines?()
        }
    }

    private func updatingPolicy(
        _ base: ConfirmedDevicePolicy,
        fullPreviewLeaseUntilMs: Int64? = nil,
        globalHidePreview: Bool? = nil
    ) -> ConfirmedDevicePolicy {
        ConfirmedDevicePolicy(
            policyRevision: base.policyRevision, privacyEpoch: base.privacyEpoch, privacyMode: base.privacyMode,
            fullPreviewLeaseUntilMs: fullPreviewLeaseUntilMs ?? base.fullPreviewLeaseUntilMs,
            globalHidePreview: globalHidePreview ?? base.globalHidePreview,
            badgeEnabled: base.badgeEnabled, timeSensitiveEnabled: base.timeSensitiveEnabled,
            liveActivityEnabled: base.liveActivityEnabled,
            supportsVersionedWorkItemActions: base.supportsVersionedWorkItemActions
        )
    }

    private func saveRecordLoggingFailure(_ record: APNsPersistedBindingRecord) {
        do { try bindingStore.save(record) } catch {
            HCDiagnosticSink.record(category: .app, level: .warning, title: "Failed to persist APNs device binding record", detail: error.localizedDescription)
        }
    }

    private static func isRebindRequired(_ error: HappyClawAPIError) -> Bool {
        if case let .serverError(status, _, code, _, _) = error, status == 409 { return code?.lowercased() == "rebind_required" }
        return false
    }

    private static func isStaleBindingEpoch(_ error: HappyClawAPIError) -> Bool {
        if case let .serverError(status, _, code, _, _) = error, status == 409 { return code?.lowercased() == "stale_binding_epoch" }
        return false
    }

    private static func isBindingMismatch(_ error: HappyClawAPIError) -> Bool {
        if case let .serverError(status, _, code, _, _) = error, status == 409 { return code?.lowercased() == "binding_mismatch" }
        return false
    }

    private static func isBindingConflict(_ error: HappyClawAPIError) -> Bool {
        isRebindRequired(error) || isStaleBindingEpoch(error) || isBindingMismatch(error)
    }

    private static func extractMinNextEpoch(from error: HappyClawAPIError) -> Int? {
        guard case let .serverError(_, _, _, _, extra) = error, case let .number(value) = extra["min_next_epoch"] else { return nil }
        return Int(value)
    }
}
