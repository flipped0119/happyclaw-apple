import Foundation
import Observation
import HappyClawCore
import HappyClawDesignSystem

/// 进程级设备偏好由 AppEnvironment 持有，账号和窗口不会复制这份状态。
@MainActor
@Observable
public final class PreferencesStore {
    static let appearanceDefaultsKey = "happyclaw.ios.appearance.v1"
    static let appearanceUpdatedAtDefaultsKey = "happyclaw.ios.appearance_updated_at.v1"
    static let hapticsEnabledKey = "happyclaw.ios.haptics_enabled.v1"

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored var onLocalAppearanceChange: (@MainActor () -> Void)?

    private var storedAppearance: AppearancePreferences
    private(set) var appearanceUpdatedAt: TimeInterval

    public var appearance: AppearancePreferences {
        get { storedAppearance }
        set {
            guard newValue != storedAppearance else { return }
            let wallTime = now().timeIntervalSince1970
            let next = max(wallTime.isFinite ? wallTime : 0, appearanceUpdatedAt.nextUp)
            applyAppearance(newValue, updatedAt: next.isFinite ? next : appearanceUpdatedAt)
            onLocalAppearanceChange?()
        }
    }

    public var hapticsEnabled: Bool {
        didSet {
            guard oldValue != hapticsEnabled else { return }
            userDefaults.set(hapticsEnabled, forKey: Self.hapticsEnabledKey)
            HCHaptics.isEnabled = hapticsEnabled
        }
    }

    public var voicePreferences: HCVoicePreferences {
        didSet {
            if oldValue != voicePreferences { VoicePreferencesPersistence.save(voicePreferences, to: userDefaults) }
        }
    }

    init(userDefaults: UserDefaults, now: @escaping @Sendable () -> Date = Date.init, loadVoicePreferences: Bool = true) {
        self.userDefaults = userDefaults
        self.now = now
        let data = userDefaults.data(forKey: Self.appearanceDefaultsKey)
        self.storedAppearance = data.flatMap { try? JSONDecoder().decode(AppearancePreferences.self, from: $0) }
            ?? AppearancePreferences()
        let stamp = userDefaults.double(forKey: Self.appearanceUpdatedAtDefaultsKey)
        self.appearanceUpdatedAt = stamp.isFinite && stamp > 0 ? stamp : 0
        self.hapticsEnabled = userDefaults.object(forKey: Self.hapticsEnabledKey) == nil
            || userDefaults.bool(forKey: Self.hapticsEnabledKey)
        self.voicePreferences = loadVoicePreferences ? VoicePreferencesPersistence.load(from: userDefaults) : HCVoicePreferences()
    }

    /// 云端已合并的值不视为本地编辑，避免更新时间戳或重新触发上传。
    func applySyncedAppearance(_ value: AppearancePreferences, updatedAt: TimeInterval) {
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
