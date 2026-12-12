import Foundation

/// The list engine that draws the chat timeline.
enum HCChatListEngine: String, Equatable, Sendable, CaseIterable {
    /// SwiftUI `ScrollView` + `LazyVStack` (`SwiftUIChatViewportAdapter`).
    case swiftUI = "swiftui"
    /// AppKit `NSScrollView` + `NSTableView` hosting the same SwiftUI rows (`TableChatViewportAdapter`); native Mac.
    case table
    /// UIKit `UICollectionView` with hosted SwiftUI rows (`CollectionChatViewportAdapter`); iOS / iPadOS.
    case collectionView = "collection"
}

/// Picks the chat list engine once per process.
///
/// `ChatScrollController` is engine-agnostic (it only talks to `ChatListViewportAdapter`). Each platform has
/// its own native engine by default; rolling one back is a one-line change to `platformDefault`. Per machine:
/// `--chat-list-engine=<raw value>` (QA and A/B checks) or `defaults write <bundle id> HCChatListEngine swiftui`.
enum HCChatListEnginePolicy {
    typealias Engine = HCChatListEngine

    static let overrideDefaultsKey = "HCChatListEngine"
    static let launchArgumentPrefix = "--chat-list-engine="

    /// Default engine of the platform this build runs on.
    static var platformDefault: Engine {
        #if canImport(UIKit)
        .collectionView
        #elseif canImport(AppKit)
        .table
        #else
        .swiftUI
        #endif
    }

    /// The engine this process uses; resolved once so a list never switches engines mid-life.
    static let current: Engine = {
        let fromArguments = resolve(arguments: ProcessInfo.processInfo.arguments, platformDefault: platformDefault)
        if fromArguments != platformDefault { return fromArguments }
        return resolve(override: UserDefaults.standard.string(forKey: overrideDefaultsKey), platformDefault: platformDefault)
    }()

    /// The last `--chat-list-engine=` argument wins; an unknown value, or an engine the platform cannot host,
    /// falls back to `platformDefault`.
    static func resolve(arguments: [String], platformDefault: Engine) -> Engine {
        let raw = arguments.last(where: { $0.hasPrefix(launchArgumentPrefix) })?.dropFirst(launchArgumentPrefix.count)
        return resolve(override: raw.map(String.init), platformDefault: platformDefault)
    }

    /// `override` names an engine; unknown values, or an engine the platform cannot host, are ignored.
    static func resolve(override: String?, platformDefault: Engine) -> Engine {
        guard let override, let engine = Engine(rawValue: override.lowercased()), isSupported(engine) else {
            return platformDefault
        }
        return engine
    }

    /// Mac engine's original entry point: a platform without the table engine always gets SwiftUI.
    static func resolve(supportsTable: Bool, override: String?) -> Engine {
        guard supportsTable else { return .swiftUI }
        if let override, let forced = Engine(rawValue: override.lowercased()), forced != .collectionView { return forced }
        return .table
    }

    static var platformSupportsTable: Bool { isSupported(.table) }

    static func isSupported(_ engine: Engine) -> Bool {
        switch engine {
        case .swiftUI:
            return true
        case .table:
            #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            return true
            #else
            return false
            #endif
        case .collectionView:
            #if canImport(UIKit)
            return true
            #else
            return false
            #endif
        }
    }
}
