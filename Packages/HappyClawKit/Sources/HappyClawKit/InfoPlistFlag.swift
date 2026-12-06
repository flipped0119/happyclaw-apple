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

    /// Evaluates whether Live Activities are compiled and embedded in the current app bundle
    /// (`HappyClawLiveActivitiesEnabled` standalone overlay or full `HappyClawExtensionsEnabled` overlay).
    public static func isLiveActivitiesBuildEnabled(in infoDictionary: [String: Any]?) -> Bool {
        isEnabled("HappyClawLiveActivitiesEnabled", in: infoDictionary)
            || isEnabled("HappyClawExtensionsEnabled", in: infoDictionary)
    }

    /// Evaluates whether the paired Watch companion app is embedded in the current app bundle.
    /// Falls back to `HappyClawExtensionsEnabled` only when legacy plists omit `HappyClawWatchEnabled`.
    public static func isWatchBuildEnabled(in infoDictionary: [String: Any]?) -> Bool {
        if infoDictionary?["HappyClawWatchEnabled"] != nil {
            return isEnabled("HappyClawWatchEnabled", in: infoDictionary)
        }
        return isEnabled("HappyClawExtensionsEnabled", in: infoDictionary)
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
}
