import Foundation

/// The User-Agent every request and the WebSocket send: `HappyClaw-<platform>/<app version> (<OS> <version>)`.
/// It used to say `HappyClaw-iOS/0.4` everywhere, on macOS too and whatever the build; the server does not
/// branch on it, it only shows up in logs and diagnostics.
public enum HCUserAgent {
    public static let value: String = make(
        platform: platformName,
        appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        osVersion: ProcessInfo.processInfo.operatingSystemVersion
    )

    static var platformName: String {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        return "macOS"
        #elseif canImport(UIKit)
        return "iOS"
        #else
        return "Swift"
        #endif
    }

    static func make(platform: String, appVersion: String?, osVersion: OperatingSystemVersion) -> String {
        let version = appVersion.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        let os = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"
        return "HappyClaw-\(platform)/\(version) (\(platform) \(os))"
    }
}
