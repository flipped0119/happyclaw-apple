import Foundation

/// The list engine that draws the chat timeline.
public enum HCChatListEngine: String, Equatable, Sendable, CaseIterable {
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
public enum HCChatListEnginePolicy {
    public typealias Engine = HCChatListEngine

    public static let overrideDefaultsKey = "HCChatListEngine"
    public static let launchArgumentPrefix = "--chat-list-engine="

    /// Default engine of the platform this build runs on.
    public static var platformDefault: Engine {
        #if canImport(UIKit)
        .collectionView
        #elseif canImport(AppKit)
        .table
        #else
        .swiftUI
        #endif
    }

    /// The engine this process uses; resolved once so a list never switches engines mid-life.
    public static let current: Engine = resolve(
        arguments: ProcessInfo.processInfo.arguments,
        defaultsOverride: UserDefaults.standard.string(forKey: overrideDefaultsKey),
        platformDefault: platformDefault
    )

    /// An explicit `--chat-list-engine=` argument decides (the last one wins), even when it names
    /// the platform default; only without one does the `defaultsOverride` apply. An unknown value,
    /// or an engine the platform cannot host, falls back to `platformDefault`.
    public static func resolve(arguments: [String], defaultsOverride: String? = nil, platformDefault: Engine) -> Engine {
        guard let argument = arguments.last(where: { $0.hasPrefix(launchArgumentPrefix) }) else {
            return resolve(override: defaultsOverride, platformDefault: platformDefault)
        }
        return resolve(override: String(argument.dropFirst(launchArgumentPrefix.count)), platformDefault: platformDefault)
    }

    /// `override` names an engine; unknown values, or an engine the platform cannot host, are ignored.
    public static func resolve(override: String?, platformDefault: Engine) -> Engine {
        guard let override, let engine = Engine(rawValue: override.lowercased()), isSupported(engine) else {
            return platformDefault
        }
        return engine
    }

    public static func isSupported(_ engine: Engine) -> Bool {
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
