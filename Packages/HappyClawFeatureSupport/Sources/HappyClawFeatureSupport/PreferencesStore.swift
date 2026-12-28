import Foundation
import Observation
import HappyClawCore
import HappyClawDesignSystem

/// 进程级设备偏好由 AppEnvironment 持有，账号和窗口不会复制这份状态。
@MainActor
@Observable
public final class PreferencesStore {
    public enum KeychainSyncChangeError: LocalizedError {
        case unavailableInCurrentSession

        public var errorDescription: String? { "当前会话不能修改 iCloud 钥匙串同步设置" }
    }

    public static let appearanceDefaultsKey = "happyclaw.ios.appearance.v1"
    public static let appearanceUpdatedAtDefaultsKey = "happyclaw.ios.appearance_updated_at.v1"
    public static let hapticsEnabledKey = "happyclaw.ios.haptics_enabled.v1"
    public static let iCloudSyncEnabledKey = "happyclaw.ios.icloud_sync_enabled.v1"
    public static let iCloudKeychainEnabledKey = "happyclaw.ios.icloud_keychain_enabled.v1"
    public static let liveActivitiesEnabledKey = "happyclaw.ios.live_activities_enabled.v1"
    public static let bookmarksDefaultsKey = "happyclaw.ios.server_bookmarks.v1"

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let cloudStore: (any KeyValueCloudStoring)?
    @ObservationIgnored public var onLocalChange: (@MainActor () -> Void)?
    @ObservationIgnored public var onCloudSyncRequested: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var changeKeychainSync: (@MainActor (Bool) throws -> Void)?
    @ObservationIgnored public var onKeychainSyncError: (@MainActor (String) -> Void)?
    @ObservationIgnored public var onLiveActivitiesEnabledChanged: (@MainActor (Bool) -> Void)?

    private var storedAppearance: AppearancePreferences
    private var cloudSyncPreference: Bool
    private var keychainSyncPreference: Bool
    public private(set) var appearanceUpdatedAt: TimeInterval
    public private(set) var lastCloudSyncAt: Date?
    public private(set) var savedServerBookmarks: [SavedServerBookmark]
    public private(set) var bookmarkDeletions: [String: TimeInterval]

    public var appearance: AppearancePreferences {
        get { storedAppearance }
        set {
            guard newValue != storedAppearance else { return }
            let wallTime = now().timeIntervalSince1970
            let next = max(wallTime.isFinite ? wallTime : 0, appearanceUpdatedAt.nextUp)
            applyAppearance(newValue, updatedAt: next.isFinite ? next : appearanceUpdatedAt)
            onLocalChange?()
        }
    }

    public var hapticsEnabled: Bool {
        didSet {
            guard oldValue != hapticsEnabled else { return }
            userDefaults.set(hapticsEnabled, forKey: Self.hapticsEnabledKey)
            HCHaptics.isEnabled = hapticsEnabled
        }
    }

    /// Whether Fleet Live Activities (Dynamic Island / Lock Screen) are enabled on this device (default `true`).
    public var liveActivitiesEnabled: Bool {
        didSet {
            guard oldValue != liveActivitiesEnabled else { return }
            userDefaults.set(liveActivitiesEnabled, forKey: Self.liveActivitiesEnabledKey)
            onLiveActivitiesEnabledChanged?(liveActivitiesEnabled)
        }
    }

    public var voicePreferences: HCVoicePreferences {
        didSet {
            if oldValue != voicePreferences { VoicePreferencesPersistence.save(voicePreferences, to: userDefaults) }
        }
    }

    public var isCloudSyncAvailable: Bool { cloudStore?.isAvailable == true }

    public var iCloudSyncEnabled: Bool {
        get { cloudSyncPreference && isCloudSyncAvailable }
        set {
            guard cloudSyncPreference != newValue else { return }
            cloudSyncPreference = newValue
            userDefaults.set(newValue, forKey: Self.iCloudSyncEnabledKey)
            if iCloudSyncEnabled { onCloudSyncRequested?(false) }
        }
    }

    public var iCloudKeychainEnabled: Bool {
        get { keychainSyncPreference }
        set {
            guard keychainSyncPreference != newValue else { return }
            do {
                guard let changeKeychainSync else { throw KeychainSyncChangeError.unavailableInCurrentSession }
                try changeKeychainSync(newValue)
                keychainSyncPreference = newValue
                userDefaults.set(newValue, forKey: Self.iCloudKeychainEnabledKey)
            } catch {
                onKeychainSyncError?("iCloud 钥匙串同步切换失败：\(error.localizedDescription)")
            }
        }
    }

    public func syncWithCloudNow() {
        guard iCloudSyncEnabled else { return }
        onCloudSyncRequested?(true)
    }

    public func markCloudSync(at date: Date) {
        lastCloudSyncAt = date
    }

    public init(
        userDefaults: UserDefaults,
        now: @escaping @Sendable () -> Date = Date.init,
        cloudStore: (any KeyValueCloudStoring)? = nil,
        defaultKeychainSync: @autoclosure () -> Bool = false,
        loadVoicePreferences: Bool = true
    ) {
        self.userDefaults = userDefaults
        self.now = now
        self.cloudStore = cloudStore
        self.cloudSyncPreference = userDefaults.object(forKey: Self.iCloudSyncEnabledKey) == nil
            || userDefaults.bool(forKey: Self.iCloudSyncEnabledKey)
        self.keychainSyncPreference = userDefaults.object(forKey: Self.iCloudKeychainEnabledKey) == nil
            ? defaultKeychainSync() : userDefaults.bool(forKey: Self.iCloudKeychainEnabledKey)
        let data = userDefaults.data(forKey: Self.appearanceDefaultsKey)
        self.storedAppearance = data.flatMap { try? JSONDecoder().decode(AppearancePreferences.self, from: $0) }
            ?? AppearancePreferences()
        let stamp = userDefaults.double(forKey: Self.appearanceUpdatedAtDefaultsKey)
        self.appearanceUpdatedAt = stamp.isFinite && stamp > 0 ? stamp : 0
        self.hapticsEnabled = userDefaults.object(forKey: Self.hapticsEnabledKey) == nil
            || userDefaults.bool(forKey: Self.hapticsEnabledKey)
        self.liveActivitiesEnabled = userDefaults.object(forKey: Self.liveActivitiesEnabledKey) == nil
            || userDefaults.bool(forKey: Self.liveActivitiesEnabledKey)
        self.voicePreferences = loadVoicePreferences ? VoicePreferencesPersistence.load(from: userDefaults) : HCVoicePreferences()
        self.savedServerBookmarks = userDefaults.data(forKey: Self.bookmarksDefaultsKey)
            .flatMap { try? JSONDecoder().decode([SavedServerBookmark].self, from: $0) } ?? []
        self.bookmarkDeletions = userDefaults.dictionary(forKey: PersistenceDefaultsKeys.bookmarkDeletions) as? [String: TimeInterval] ?? [:]
        HCHaptics.isEnabled = hapticsEnabled
    }

    /// 登录入口会在对应账号上下文内发起同步；这里仅更新设备书签。
    public func recordServerBookmark(serverURL: String, username: String) {
        let key = serverURL.lowercased()
        let lastSaved = savedServerBookmarks.first { $0.id == key }?.lastUsedAt ?? 0
        let stamp = max(now().timeIntervalSince1970, lastSaved.nextUp, (bookmarkDeletions[key] ?? 0).nextUp)
        let entry = SavedServerBookmark(serverURL: serverURL, username: username, lastUsedAt: stamp)
        let next = [entry] + savedServerBookmarks.filter { $0.id != entry.id }
        applySyncedBookmarks(next, deletions: bookmarkDeletions)
    }

    public func removeServerBookmark(_ bookmark: SavedServerBookmark) {
        let lastSaved = savedServerBookmarks.first { $0.id == bookmark.id }?.lastUsedAt ?? bookmark.lastUsedAt
        var deletions = bookmarkDeletions
        deletions[bookmark.id] = max(now().timeIntervalSince1970, lastSaved.nextUp, deletions[bookmark.id] ?? 0)
        applySyncedBookmarks(savedServerBookmarks.filter { $0.id != bookmark.id }, deletions: deletions)
        onLocalChange?()
    }

    public func applySyncedBookmarks(_ bookmarks: [SavedServerBookmark], deletions: [String: TimeInterval]) {
        let bounded = CloudSyncEngine.normalize(CloudSyncSnapshot(bookmarks: bookmarks, bookmarkDeletions: deletions),
                                               now: now().timeIntervalSince1970)
        savedServerBookmarks = bounded.bookmarks
        bookmarkDeletions = bounded.bookmarkDeletions ?? [:]
        userDefaults.set(bookmarkDeletions, forKey: PersistenceDefaultsKeys.bookmarkDeletions)
        if let bytes = try? JSONEncoder().encode(savedServerBookmarks) {
            userDefaults.set(bytes, forKey: Self.bookmarksDefaultsKey)
        }
    }

    /// 云端已合并的值不视为本地编辑，避免更新时间戳或重新触发上传。
    public func applySyncedAppearance(_ value: AppearancePreferences, updatedAt: TimeInterval) {
        guard updatedAt.isFinite, updatedAt >= appearanceUpdatedAt else { return }
        if updatedAt == appearanceUpdatedAt && value == storedAppearance { return }
        applyAppearance(value, updatedAt: updatedAt)
    }

    private func applyAppearance(_ value: AppearancePreferences, updatedAt: TimeInterval) {
        storedAppearance = value
        appearanceUpdatedAt = updatedAt
        if let data = try? JSONEncoder().encode(value) {
            userDefaults.set(data, forKey: Self.appearanceDefaultsKey)
        }
        if updatedAt > 0 {
            userDefaults.set(updatedAt, forKey: Self.appearanceUpdatedAtDefaultsKey)
        }
    }
}
