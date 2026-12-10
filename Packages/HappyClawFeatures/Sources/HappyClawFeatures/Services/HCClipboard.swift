import SwiftUI
#if os(iOS)
import UIKit

extension HCClipboard {
    /// Cross-process IPC; never read from a view `body` (RFC-0003 P0-2).
    static var hasImages: Bool { UIPasteboard.general.hasImages }
    /// When a cached `hasImages` may be stale: in-app pasteboard changes and returning to the
    /// foreground (another app may have copied an image meanwhile).
    static let imageAvailabilityTriggers: [Notification.Name] = [
        UIPasteboard.changedNotification,
        UIApplication.didBecomeActiveNotification,
    ]
}
#elseif os(macOS)
import AppKit

extension HCClipboard {
    static var hasImages: Bool { false }
    static let imageAvailabilityTriggers: [Notification.Name] = []
}
#endif

@MainActor
enum HCClipboard {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    static var text: String? {
        #if os(iOS)
        UIPasteboard.general.string
        #elseif os(macOS)
        NSPasteboard.general.string(forType: .string)
        #else
        nil
        #endif
    }
}
