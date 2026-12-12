import Foundation

/// The list engine that draws the chat timeline.
enum HCChatListEngine: String, Equatable, Sendable {
    /// SwiftUI `ScrollView` + `LazyVStack` (`SwiftUIChatViewportAdapter`).
    case swiftUI = "swiftui"
    /// AppKit `NSScrollView` + `NSTableView` hosting the same SwiftUI rows (`TableChatViewportAdapter`).
    case table
}

/// Picks the chat list engine once per launch.
///
/// The table engine exists only where AppKit does (the native Mac app); everything else keeps the
/// SwiftUI engine. Rolling the Mac back is one line: set `macDefault` to `.swiftUI`. For a single
/// machine, `defaults write <bundle id> HCChatListEngine swiftui` does the same without a rebuild.
enum HCChatListEnginePolicy {
    static let macDefault: HCChatListEngine = .table
    static let overrideDefaultsKey = "HCChatListEngine"

    /// `override` names an engine (`swiftui` / `table`); unknown values are ignored. A platform
    /// without the table engine always gets the SwiftUI one.
    static func resolve(supportsTable: Bool, override: String?) -> HCChatListEngine {
        guard supportsTable else { return .swiftUI }
        if let override, let forced = HCChatListEngine(rawValue: override.lowercased()) { return forced }
        return macDefault
    }

    static var platformSupportsTable: Bool {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }

    static let current = resolve(
        supportsTable: platformSupportsTable,
        override: UserDefaults.standard.string(forKey: overrideDefaultsKey)
    )
}
