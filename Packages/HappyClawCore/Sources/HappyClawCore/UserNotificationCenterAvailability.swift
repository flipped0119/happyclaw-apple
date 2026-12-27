import Foundation

/// `UNUserNotificationCenter.current()` raises an Objective-C `NSInternalInconsistencyException`
/// ("bundleProxyForCurrentProcess is nil") when the process is not an app or app extension bundle,
/// e.g. a hostless `xctest` runner on the iOS simulator. Swift cannot catch it, so every call site
/// must check this first.
public enum UserNotificationCenterAvailability {
    public static func isAvailable(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let ext = bundleURL.standardizedFileURL.pathExtension.lowercased()
        return ext == "app" || ext == "appex"
    }
}
