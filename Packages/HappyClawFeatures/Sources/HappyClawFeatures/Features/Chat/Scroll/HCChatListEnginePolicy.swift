import Foundation

/// Which list engine draws the chat message list.
///
/// `ChatScrollController` is engine-agnostic (it only talks to `ChatListViewportAdapter`), so an
/// engine is chosen once per process. Each platform has its own default; rolling an engine back
/// is a one-line change to that platform's default below.
enum HCChatListEnginePolicy {
    enum Engine: String, Equatable, Sendable, CaseIterable {
        /// SwiftUI `ScrollView` + `LazyVStack` (`SwiftUIChatViewportAdapter`).
        case swiftUI = "swiftui"
        /// UIKit `UICollectionView` with hosted SwiftUI rows (`CollectionChatViewportAdapter`); iOS / iPadOS.
        case collectionView = "collection"
    }

    /// Default engine of the platform this build runs on.
    static var platformDefault: Engine {
        #if canImport(UIKit)
        .collectionView
        #else
        .swiftUI
        #endif
    }

    /// `--chat-list-engine=<raw value>` overrides the platform default (QA and A/B checks).
    static let launchArgumentPrefix = "--chat-list-engine="

    /// The engine this process uses; resolved once so a list never switches engines mid-life.
    static let current: Engine = resolve(arguments: ProcessInfo.processInfo.arguments, platformDefault: platformDefault)

    /// The last `--chat-list-engine=` argument wins; an unknown value, or an engine the platform
    /// cannot host, falls back to `platformDefault`.
    static func resolve(arguments: [String], platformDefault: Engine) -> Engine {
        guard let raw = arguments.last(where: { $0.hasPrefix(launchArgumentPrefix) })?.dropFirst(launchArgumentPrefix.count),
              let engine = Engine(rawValue: String(raw).lowercased()),
              isSupported(engine) else { return platformDefault }
        return engine
    }

    static func isSupported(_ engine: Engine) -> Bool {
        switch engine {
        case .swiftUI:
            return true
        case .collectionView:
            #if canImport(UIKit)
            return true
            #else
            return false
            #endif
        }
    }
}
