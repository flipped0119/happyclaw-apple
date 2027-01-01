import Foundation
import HappyClawCore
import HappyClawSession
import HappyClawFeatureSupport
import HappyClawKit
import Observation

public enum HCDevicePolicyActivationState: String, Equatable, Sendable, Codable {
    case created
    case authenticated
    case policyApplied
    case registered
    case revoked
}

public struct HCLiveActivityDiagnosticSnapshot: Equatable, Sendable {
    public let isSupportedOnPlatform: Bool
    public let areActivitiesEnabled: Bool
    public let isFeatureEnabled: Bool
    public let activeActivityCount: Int
    public let primaryActivityID: String?
    public let fleetInstanceID: String?
    public let hasPushToStartToken: Bool
    public let hasActivityPushToken: Bool
    public let lastReconcileAt: Date?
    public let lastStatusMessage: String?
    public let activationState: HCDevicePolicyActivationState

    public init(
        isSupportedOnPlatform: Bool = false,
        areActivitiesEnabled: Bool = false,
        isFeatureEnabled: Bool = false,
        activeActivityCount: Int = 0,
        primaryActivityID: String? = nil,
        fleetInstanceID: String? = nil,
        hasPushToStartToken: Bool = false,
        hasActivityPushToken: Bool = false,
        lastReconcileAt: Date? = nil,
        lastStatusMessage: String? = nil,
        activationState: HCDevicePolicyActivationState = .created
    ) {
        self.isSupportedOnPlatform = isSupportedOnPlatform
        self.areActivitiesEnabled = areActivitiesEnabled
        self.isFeatureEnabled = isFeatureEnabled
        self.activeActivityCount = activeActivityCount
        self.primaryActivityID = primaryActivityID
        self.fleetInstanceID = fleetInstanceID
        self.hasPushToStartToken = hasPushToStartToken
        self.hasActivityPushToken = hasActivityPushToken
        self.lastReconcileAt = lastReconcileAt
        self.lastStatusMessage = lastStatusMessage
        self.activationState = activationState
    }

    public static let unavailable = HCLiveActivityDiagnosticSnapshot()
}

@MainActor
public protocol FleetActivityDriver: AnyObject {
    var enabled: Bool { get }
    var foreground: Bool { get }
    var activities: [HCFleetExistingActivity] { get }
    var startToken: String? { get }
    func observe(_ controller: LiveActivityController, scope: AccountTaskScope)
    func start(_ state: HCFleetState, gate: HCWidgetPrivacyGate)
    func update(_ id: String, state: HCFleetState) async
    func end(_ id: String) async
}

@MainActor @Observable
public final class LiveActivityController {
    public static var makeDriver: (@MainActor () -> any FleetActivityDriver)?
    private weak var store: AppStore?
    private let server: String
    private let identityStore: APNsIdentityStore
    private let driver: (any FleetActivityDriver)?
    let privacyStore: HCWidgetPrivacyStore
    private(set) var identity: APNsDeviceIdentity?
    private(set) var gate: HCWidgetPrivacyGate
    private var locked: Bool
    private var closed = false
    private var dirty = true
    private var pendingRegistrationToken: String?
    private var observing = false
    private var generations: [String: Int] = [:]
    private var lastRefresh: Date?
    private var errorMessage: String?
    private var policyVersion = 0
    private var globalHidden = false
    private var globalPolicyConfirmed = false
    private var lastSyncedLiveEnabled: Bool?
    private var lastFleet: (rev: Int64, eventTs: Int64)?
    private(set) var wsBoundSessionTag: String?
    private let pendingBumpKey: String
    private var needsInteractiveBump: Bool
    private enum Upload: Hashable { case start, activity(String) }
    private var pending: [Upload: (change: ActivityTokenChange, sequence: Int?)] = [:]
    private(set) var uploadTask: Task<Void, Never>?
    private var lastStartToken: String?
    private var liveEnabled: Bool {
        !locked && store?.sharedData.preferences.liveActivitiesEnabled == true && driver?.enabled == true
    }
    var accountHash: String? {
        guard let id = store?.currentUser?.id, !id.isEmpty else { return nil }
        return APNsIdentityHashing.accountHash(normalizedServerURL: server, userId: id)
    }

    init(store: AppStore, server: String, interactive: Bool, identityStore: APNsIdentityStore,
         driver: (any FleetActivityDriver)? = nil, privacyStore: HCWidgetPrivacyStore = .shared,
         lockEnabled: Bool = AppLockCoordinator.shared.isEnabled) {
        self.store = store
        self.server = server
        self.identityStore = identityStore
        self.driver = driver
        self.privacyStore = privacyStore
        locked = lockEnabled
        let key = "happyclaw.apns.pending_owner_bump." + APNsIdentityHashing.sha256PrefixHex(server, byteCount: 16)
        pendingBumpKey = key
        if interactive { store.userDefaults.set(true, forKey: key) }
        let pendingBump = interactive || store.userDefaults.bool(forKey: key)
        needsInteractiveBump = pendingBump
        gate = pendingBump ? HCWidgetPrivacyGate() : privacyStore.currentGate() ?? HCWidgetPrivacyGate()
        if locked && !gate.hidePreview { gate.tighten() }
        if needsInteractiveBump || locked { privacyStore.write(gate) }
        _ = ensureIdentity()
        store.sharedData.preferences.onLiveActivitiesEnabledChanged = { [weak self] _ in self?.preferencesChanged() }
    }

    var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot {
        let active = driver?.activities ?? []
        return .init(isSupportedOnPlatform: driver != nil, areActivitiesEnabled: driver?.enabled == true,
                     isFeatureEnabled: liveEnabled, activeActivityCount: active.count,
                     primaryActivityID: active.first?.activityId, fleetInstanceID: active.first?.fleetInstanceId,
                     hasPushToStartToken: driver?.startToken != nil, hasActivityPushToken: !generations.isEmpty,
                     lastReconcileAt: lastRefresh, lastStatusMessage: errorMessage,
                     activationState: closed ? .revoked : (dirty ? .authenticated : .registered))
    }

    private func ensureIdentity() -> APNsDeviceIdentity? {
        guard !closed, let store else { return nil }
        if let identity { return identity }
        do {
            let loaded = try identityStore.load(interactive: needsInteractiveBump)
            identity = loaded
            if needsInteractiveBump {
                store.userDefaults.removeObject(forKey: pendingBumpKey)
                needsInteractiveBump = false
            }
            if let socket = store.wsClient {
                store.taskScope.spawn { await socket.setDeviceId(loaded.deviceId, rebind: false) }
            }
            return loaded
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func confirmOwnership(_ result: APNsResponse) async {
        guard let tag = result.session_tag, !tag.isEmpty, tag != wsBoundSessionTag,
              let socket = store?.wsClient, let identity else { return }
        wsBoundSessionTag = tag
        await socket.setDeviceId(identity.deviceId, rebind: true)
    }

    private func advance(_ counter: WritableKeyPath<APNsDeviceIdentity, Int>) -> APNsDeviceIdentity? {
        guard var next = ensureIdentity(), next[keyPath: counter] < Int.max else { return nil }
        next[keyPath: counter] += 1
        do {
            try identityStore.save(next)
            identity = next
            return next
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private var environment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    private func isAPNsTokenSyncPermitted() -> Bool {
        guard !closed,
              let store,
              store.persistsSessionState,
              store.currentUser?.role != "guest" else {
            return false
        }
        if let env = store.appEnvironment,
           let session = store.accountSession {
            if !env.allowsAPNsTokenSync(for: session) {
                env.deferAPNsSyncUntilUnlockIfLocked(for: session)
                return false
            }
        }
        return true
    }

    func syncToken(_ token: String) async {
        guard !token.isEmpty, isAPNsTokenSyncPermitted() else {
            pendingRegistrationToken = nil
            return
        }
        pendingRegistrationToken = token
        await submitRegistration(token, scheduleResume: true)
    }

    private func submitRegistration(_ token: String, scheduleResume: Bool) async {
        guard let store else { return }
        let scope = store.taskScope
        await store.identityCleanupTask?.value
        guard isAPNsTokenSyncPermitted() else {
            if pendingRegistrationToken == token { pendingRegistrationToken = nil }
            return
        }
        guard !closed, scope.isActive, store.currentUser != nil, pendingRegistrationToken == token else { return }
        let data = store.sharedData
        let task: Task<APNsRegistrationResult, Never>
        if data.apnsRegistrationToken == token, let existing = store.apnsRegistrationTask {
            task = existing
        } else {
            let previous = store.apnsRegistrationTask
            data.apnsRegistrationRequest = UUID()
            task = Task {
                _ = await previous?.value
                return await register(token)
            }
            data.apnsRegistrationToken = token
            store.apnsRegistrationTask = task
        }
        let request = data.apnsRegistrationRequest
        let result = await task.value
        guard !closed, scope.isActive, request == data.apnsRegistrationRequest, pendingRegistrationToken == token else { return }
        store.apnsRegistrationTask = nil
        data.apnsRegistrationToken = nil
        guard isAPNsTokenSyncPermitted() else {
            pendingRegistrationToken = nil
            return
        }
        APNsPushCenter.shared.applyRegistrationResult(result)
        if result.serverAccepted {
            pendingRegistrationToken = nil
            store.registeredAPNsToken = token
            dirty = true
            if scheduleResume { resume() }
            if result.serverConfigured == false {
                store.showToast("令牌已同步，但服务端未配置 APNs 密钥")
            }
        }
    }

    private func register(_ token: String) async -> APNsRegistrationResult {
        guard isAPNsTokenSyncPermitted() else {
            if pendingRegistrationToken == token { pendingRegistrationToken = nil }
            return .init(serverAccepted: false, message: "当前会话未授权同步 APNs 令牌")
        }
        guard !closed, let client = store?.apiClient, let identity = ensureIdentity(), let accountHash else {
            return .init(serverAccepted: false, message: "设备身份不可用")
        }
        let version = policyVersion
        do {
            let result = try await client.registerAPNsDeviceToken(token,
                bundleId: Bundle.main.bundleIdentifier ?? "io.happyclaw.ios", environment: environment,
                platform: APNsPushCenter.currentPlatform, identity: identity, accountHash: accountHash)
            guard !closed, result.success == true else {
                return .init(serverAccepted: false, message: "服务端拒绝注册")
            }
            if version == policyVersion && pendingRegistrationToken == token {
                apply(result, from: .register)
            }
            await confirmOwnership(result)
            return .init(serverAccepted: true, serverConfigured: result.configured, mode: result.mode,
                         hidePreview: result.hide_preview, message: result.configured == false ? "服务端尚未配置 APNs" : "令牌已同步")
        } catch {
            return .init(serverAccepted: false, message: error.localizedDescription)
        }
    }

    func canPublishPlaintext() -> Bool {
        guard !closed, !locked, let store else { return false }
        return gate.allowsPlaintext(contentRedacted: false, accountHash: accountHash,
            bindingTag: gate.activeSessionTag, privacyEpoch: gate.minPrivacyEpoch,
            nowMs: HCWidgetPrivacyStore.currentTimeMs(now: store.now()))
    }

    private enum APNsResponseSource { case register, prefs, fleet }

    private func apply(_ result: APNsResponse, from source: APNsResponseSource) {
        guard !closed, let accountHash else { return }
        let tag = result.session_tag ?? ""
        let epoch = max(1, result.privacy_epoch ?? 1)
        let hidden = result.hide_preview != false
        if !tag.isEmpty && tag != gate.activeSessionTag {
            lastFleet = nil
            globalPolicyConfirmed = false
            globalHidden = false
            gate = HCWidgetPrivacyGate(activeAccountHash: accountHash, activeSessionTag: tag, minPrivacyEpoch: epoch)
        }
        defer {
            privacyStore.write(gate)
            store?.publishSystemSnapshot()
        }
        guard !tag.isEmpty else {
            globalPolicyConfirmed = false
            gate.hidePreview = true
            gate.fullPreviewLeaseUntilMs = nil
            return
        }
        switch source {
        case .prefs:
            globalPolicyConfirmed = true
            globalHidden = result.global_hide_preview == true
            gate.apply(account: accountHash, tag: tag, epoch: epoch, hidden: locked || globalHidden || hidden,
                       lease: result.full_preview_lease_until_ms)
        case .fleet:
            if hidden { globalPolicyConfirmed = false }
            gate.apply(account: accountHash, tag: tag, epoch: epoch, hidden: locked || hidden,
                       lease: result.full_preview_lease_until_ms)
        case .register:
            // Registration can renew an already visible preview, but cannot authorize one.
            // Waiting for global policy is temporary and must not invalidate existing islands.
            let tighten = locked || globalHidden || hidden
            if tighten && !gate.hidePreview { gate.tighten(epoch: epoch) }
            gate.activeAccountHash = accountHash
            gate.minPrivacyEpoch = max(gate.minPrivacyEpoch, epoch)
            gate.hidePreview = gate.hidePreview || tighten || !globalPolicyConfirmed
            gate.fullPreviewLeaseUntilMs = gate.hidePreview ? nil : result.full_preview_lease_until_ms
        }
    }

    func resume() {
        guard !closed, accountHash != nil else { return }
        store?.taskScope.spawnKeyed("apns.resume") { [weak self] in await self?.startAndReconcile() }
    }

    func startAndReconcile() async {
        guard ensureIdentity() != nil else { return }
        if let token = pendingRegistrationToken {
            if isAPNsTokenSyncPermitted() {
                // Only register can transfer an existing device from the previous session,
                // but enabling App Lock must still deliver restrictive /prefs to an owned device.
                await submitRegistration(token, scheduleResume: false)
                guard !closed, !Task.isCancelled else { return }
                if pendingRegistrationToken != nil && !locked { return }
            } else {
                // Drop stale queued registration retries once authorization/ownership is revoked or
                // paused by App Lock so a later resume cannot bypass notification eligibility gates.
                pendingRegistrationToken = nil
            }
        }
        if lastSyncedLiveEnabled != liveEnabled {
            if !liveEnabled { endAll() }
            policyVersion += 1
            dirty = true
        }
        if dirty { await syncPreferences() }
        guard !closed, !Task.isCancelled, !dirty else { return }
        reconcileUploads()
        await refresh()
    }

    func preferencesChanged(lockEnabled: Bool? = nil) {
        guard !closed, let store else { return }
        policyVersion += 1
        dirty = true
        if let lockEnabled {
            locked = lockEnabled
            if locked {
                gate.tighten()
                privacyStore.write(gate)
            }
        }
        if !liveEnabled { endAll() }
        store.taskScope.spawn { [weak self] in await self?.startAndReconcile() }
    }

    private func syncPreferences() async {
        guard !closed, let store, let client = store.apiClient, let accountHash,
              let request = advance(\.prefsRev) else { return }
        let version = policyVersion
        let enabled = liveEnabled
        do {
            let result = try await client.updateAPNsPreferences(request, accountHash: accountHash,
                hidePreview: locked, badge: store.pendingBadgeEnabled,
                timeSensitive: HCInfoPlistFlag.isEnabled("HappyClawTimeSensitiveEnabled"),
                liveActivity: enabled, bundleId: Bundle.main.bundleIdentifier,
                environment: environment, platform: APNsPushCenter.currentPlatform)
            guard !closed, version == policyVersion, request.prefsRev == identity?.prefsRev,
                  result.ok == true, !Task.isCancelled else { return }
            if let rev = result.prefs_rev, rev > request.prefsRev, var next = identity {
                next.prefsRev = rev
                try identityStore.save(next)
                identity = next
                return
            }
            guard result.ignored != true else { return }
            apply(result, from: .prefs)
            lastSyncedLiveEnabled = enabled
            dirty = false
            errorMessage = nil
            if let driver, !observing {
                observing = true
                driver.observe(self, scope: store.taskScope)
            }
            await confirmOwnership(result)
        } catch { errorMessage = error.localizedDescription }
    }

    func refresh() async {
        guard !closed, !locked, let client = store?.apiClient, let identity = ensureIdentity() else { return }
        let version = policyVersion
        let tag = gate.activeSessionTag
        do {
            let result = try await client.fetchAPNsFleet(deviceId: identity.deviceId)
            guard !Task.isCancelled, !closed, version == policyVersion,
                  identity.prefsRev == self.identity?.prefsRev, tag == gate.activeSessionTag else { return }
            let newSession = result.session_tag.map { !$0.isEmpty && $0 != tag } ?? false
            let staleContent = result.fleet.map { !newSession && isOlder($0.rev, $0.eventTs) } ?? false
            let restrictive = result.hide_preview != false
            if staleContent && !restrictive { return }
            apply(result, from: .fleet)
            // A first fleet response can establish the session of an already running island.
            guard !staleContent, let fleet = result.fleet, !newSession || !isOlder(fleet.rev, fleet.eventTs) else { return }
            render(fleet, epoch: result.privacy_epoch)
        } catch { errorMessage = error.localizedDescription }
    }

    func receive(_ frame: FleetSnapshotWireFrame) {
        guard !closed, frame.bindingTag == gate.activeSessionTag, !frame.bindingTag.isEmpty,
              let store, accountHash == gate.activeAccountHash else { return }
        let rev = frame.contentState.rev == 0 ? frame.rev : frame.contentState.rev
        let ts = frame.contentState.eventTs == 0 ? frame.eventTs : frame.contentState.eventTs
        guard !isOlder(rev, ts) else { return }
        let newlyRestricted = frame.globalHidePreview && (!globalPolicyConfirmed || !globalHidden || !gate.hidePreview)
        globalPolicyConfirmed = true
        globalHidden = frame.globalHidePreview
        if newlyRestricted {
            policyVersion += 1
            if !gate.hidePreview {
                gate.tighten(epoch: frame.createdPrivacyEpoch)
                privacyStore.write(gate)
            } else if frame.createdPrivacyEpoch > gate.minPrivacyEpoch {
                gate.minPrivacyEpoch = frame.createdPrivacyEpoch
                privacyStore.write(gate)
            }
        }
        SystemIntegrationCoordinator.noteActivityFreshness(for: store, at: store.now())
        store.publishSystemSnapshot()
        render(frame.contentState, epoch: frame.createdPrivacyEpoch, cursor: (rev, ts))
    }

    private func isOlder(_ rev: Int64, _ ts: Int64) -> Bool {
        let incoming = (rev, ts)
        if let lastFleet, incoming < lastFleet { return true }
        // ActivityKit outlives this process. Any newer matching island raises the high-water mark.
        return driver?.activities.contains { activity in
            activity.accountHash == gate.activeAccountHash && activity.bindingTag == gate.activeSessionTag
                && activity.privacyEpoch >= gate.minPrivacyEpoch
                && (activity.lastRev != 0 || activity.lastEventTs != 0)
                && incoming < (activity.lastRev, activity.lastEventTs)
        } == true
    }

    private func render(_ wire: HCFleetWireState, epoch: Int?, cursor: (Int64, Int64)? = nil) {
        lastFleet = cursor ?? (wire.rev, wire.eventTs)
        guard let store, let driver, liveEnabled, !gate.activeSessionTag.isEmpty else { return }
        lastRefresh = store.now()
        let raw = HCFleetState(wire: wire)
        let allowed = canPublishPlaintext() && !raw.effectiveRedacted && (epoch ?? gate.minPrivacyEpoch) >= gate.minPrivacyEpoch
        let state = allowed ? raw : raw.redactedCopy()
        if allowed, let look = wire.avatarLook {
            HCFleetAvatarLookCache.shared.write(look, forAccountHash: gate.activeAccountHash)
        }
        let plan = HCFleetLifecyclePlanner.plan(existingActivities: driver.activities,
            expectedAccountHash: gate.activeAccountHash, expectedBindingTag: gate.activeSessionTag,
            minAllowedPrivacyEpoch: gate.minPrivacyEpoch, authoritativeInstanceId: nil,
            authoritativeState: .active, desiredContentState: state, isLiveActivityEnabled: liveEnabled,
            isForeground: driver.foreground, isTransientlyDisconnected: false)
        for action in plan.actions {
            switch action {
            case .startLocal(let state): driver.start(state, gate: gate)
            case .update(let id, let state):
                store.taskScope.spawnKeyed("activity.update." + id) { await driver.update(id, state: state) }
            case .end(let id, _, _): store.taskScope.spawn { await driver.end(id) }
            case .noOp: break
            }
        }
    }

    public func startTokenChanged(_ token: String) {
        guard !closed, liveEnabled || token.isEmpty, token != lastStartToken else { return }
        send(.start(token), for: .start)
    }

    public func discovered(_ activity: HCFleetExistingActivity) {
        let id = activity.activityId
        guard !closed, generations[id] == nil else { return }
        guard liveEnabled, activity.accountHash == gate.activeAccountHash,
              activity.bindingTag == gate.activeSessionTag, activity.privacyEpoch >= gate.minPrivacyEpoch else {
            store?.taskScope.spawn { [driver] in await driver?.end(id) }
            return
        }
        guard let next = advance(\.activityGen) else { return }
        generations[id] = next.activityGen
    }

    public func tokenChanged(id: String, token: String) {
        guard liveEnabled, !token.isEmpty, let gen = generations[id] else { return }
        send(.token(id: id, generation: gen, token: token), for: .activity(id))
    }

    public func ended(id: String) {
        guard let gen = generations.removeValue(forKey: id) else { return }
        send(.ended(id: id, generation: gen), for: .activity(id))
    }

    private func reconcileUploads() {
        if let driver, let token = liveEnabled ? driver.startToken : "" { startTokenChanged(token) }
        for (key, op) in pending where op.sequence == nil {
            if case let .token(id, generation, _) = op.change {
                guard liveEnabled, generations[id] == generation else { continue }
            }
            send(op.change, for: key)
        }
    }

    // Only the newest operation for a key can be retried. Already queued requests
    // still run in order so the server sees registration before its matching end.
    private func send(_ change: ActivityTokenChange, for key: Upload) {
        guard !closed, let store, let client = store.apiClient else { return }
        if case .start(let token) = change { lastStartToken = token }
        let counter: WritableKeyPath<APNsDeviceIdentity, Int> = key == .start ? \.startTokenSeq : \.activityTokenSeq
        pending[key] = (change, nil)
        guard let next = advance(counter) else { return }
        let sequence = next[keyPath: counter]
        pending[key] = (change, sequence)
        let previous = uploadTask
        uploadTask = store.taskScope.spawn { [weak self] in
            await previous?.value
            guard let self, !closed, !Task.isCancelled else { return }
            let accepted: Bool
            do {
                let result = try await client.updateLiveActivity(next, change: change)
                accepted = result.ok == true && result.ignored != true
            } catch {
                errorMessage = error.localizedDescription
                accepted = false
            }
            guard pending[key]?.sequence == sequence else { return }
            pending[key] = accepted ? nil : (change, nil)
        }
    }

    @discardableResult
    private func endAll() -> Task<Void, Never>? {
        guard let driver else { return nil }
        let ids = driver.activities.map(\.activityId)
        return Task { for id in ids { await driver.end(id) } }
    }

    func close() -> Task<Void, Never>? {
        closed = true
        pendingRegistrationToken = nil
        lastFleet = nil
        pending.removeAll()
        gate = HCWidgetPrivacyGate()
        privacyStore.write(gate)
        return endAll()
    }
}
