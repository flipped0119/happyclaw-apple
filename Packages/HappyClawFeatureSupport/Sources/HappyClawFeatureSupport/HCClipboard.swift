import SwiftUI
#if os(iOS)
import UIKit

public extension HCClipboard {
    /// Cross-process IPC; never read from a view `body` (RFC-0003 P0-2).
    static var hasImages: Bool { UIPasteboard.general.hasImages }
    /// When a cached `hasImages` may be stale: in-app pasteboard changes and returning to the
    /// foreground (another app may have copied an image meanwhile).
    static let imageAvailabilityTriggers: [Notification.Name] = [
        UIPasteboard.changedNotification,
        UIScene.didActivateNotification,
        UIApplication.didBecomeActiveNotification,
    ]
}
#elseif os(macOS)
import AppKit

public extension HCClipboard {
    static var hasImages: Bool { false }
    static let imageAvailabilityTriggers: [Notification.Name] = []
}
#endif

@MainActor
public enum HCClipboard {
    public static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    public static var text: String? {
        #if os(iOS)
        UIPasteboard.general.string
        #elseif os(macOS)
        NSPasteboard.general.string(forType: .string)
        #else
        nil
        #endif
    }
}

public extension HCClipboard {
    /// 剪贴板可能变化（含回到前台）时发一次事件；流结束时移除观察者。
    static func imageAvailabilityChanges() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let center = NotificationCenter.default
            let tokens = imageAvailabilityTriggers.map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { _ in continuation.yield() }
            }
            nonisolated(unsafe) let held = tokens
            continuation.onTermination = { _ in held.forEach(center.removeObserver) }
        }
    }
}
