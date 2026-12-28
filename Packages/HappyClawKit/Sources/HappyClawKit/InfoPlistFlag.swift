import Foundation

/// Canonical evaluation of build-injected Info.plist capability flags (`String` xcconfig expansions or `Bool`).
public enum HCInfoPlistFlag {
    /// Evaluates a single Info.plist capability key (`"YES"` / `"true"` / `"1"` case-insensitively, or `Bool`).
    /// Unexpanded Xcode build variables (for example `"$(HAPPYCLAW_APNS_ENABLED)"`) evaluate to `false`.
    public static func isEnabled(_ key: String, in infoDictionary: [String: Any]?) -> Bool {
        guard let rawValue = infoDictionary?[key] else { return false }
        if let stringValue = rawValue as? String {
            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.contains("$(") {
                return false
            }
            switch trimmed.lowercased() {
            case "yes", "true", "1":
                return true
            default:
                return false
            }
        }
        if let boolValue = rawValue as? Bool {
            return boolValue
        }
        return false
    }

    public static func isEnabled(_ key: String, in bundle: Bundle = .main) -> Bool {
        isEnabled(key, in: bundle.infoDictionary)
    }

    /// Evaluates whether APNs push notifications are signed into the current app bundle.
    /// Non-app test bundles or legacy plists that omit `HappyClawAPNsEnabled` default to `true`
    /// so runtime `UNUserNotificationCenter` / `NSError` handling remains authoritative there.
    public static func isAPNsBuildEnabled(in infoDictionary: [String: Any]?) -> Bool {
        guard let infoDictionary, infoDictionary["HappyClawAPNsEnabled"] != nil else {
            return true
        }
        return isEnabled("HappyClawAPNsEnabled", in: infoDictionary)
    }

    /// Evaluates whether Live Activities are enabled in the current iOS build Info.plist.
    /// Requires `NSSupportsLiveActivities` to be enabled and, when present, `HappyClawLiveActivitiesEnabled`
    /// to also be enabled (unexpanded `$(...)` build variables fail closed to `false`).
    public static func isLiveActivitiesBuildEnabled(in infoDictionary: [String: Any]?) -> Bool {
        guard let infoDictionary else { return false }
        if infoDictionary["HappyClawLiveActivitiesEnabled"] != nil,
           !isEnabled("HappyClawLiveActivitiesEnabled", in: infoDictionary) {
            return false
        }
        return isEnabled("NSSupportsLiveActivities", in: infoDictionary)
    }

    public static func isLiveActivitiesBuildEnabled(in bundle: Bundle = .main) -> Bool {
        isLiveActivitiesBuildEnabled(in: bundle.infoDictionary)
    }

    /// Evaluates whether frequent Live Activity push updates are enabled in Info.plist.
    public static func isLiveActivitiesFrequentUpdatesEnabled(in infoDictionary: [String: Any]?) -> Bool {
        isLiveActivitiesBuildEnabled(in: infoDictionary)
            && isEnabled("NSSupportsLiveActivitiesFrequentUpdates", in: infoDictionary)
    }

    public static func isLiveActivitiesFrequentUpdatesEnabled(in bundle: Bundle = .main) -> Bool {
        isLiveActivitiesFrequentUpdatesEnabled(in: bundle.infoDictionary)
    }

    /// Evaluates the macOS independent APNs capability flag (`HAPPYCLAW_MAC_APNS` → `HappyClawAPNsEnabled`).
    /// Unlike iOS legacy fallback, macOS APNs defaults to `false` (fail-closed) when absent or unexpanded.
    public static func isMacOSAPNsBuildEnabled(in infoDictionary: [String: Any]?) -> Bool {
        isEnabled("HappyClawAPNsEnabled", in: infoDictionary)
    }

    public static func isMacOSAPNsBuildEnabled(in bundle: Bundle = .main) -> Bool {
        isMacOSAPNsBuildEnabled(in: bundle.infoDictionary)
    }
}
