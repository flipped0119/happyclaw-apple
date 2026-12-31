import Foundation

/// Pure bidirectional navigation state transitions across compact (iPhone / folded iPhone Duo 5.4")
/// and regular (iPad / unfolded iPhone Duo 7.6" / macOS) size classes.
/// Extracted as pure functions so fold/unfold continuity is 100% unit-tested without UI flakiness.
public enum HCAdaptiveNavigationPolicy: Equatable, Sendable {
    public static func == (lhs: Self, rhs: Self) -> Bool { switch lhs {} }

    public struct ChatRouteKey: Hashable, Sendable {
        public let workspaceJid: String
        public let sessionId: String

        public init(workspaceJid: String, sessionId: String) {
            self.workspaceJid = workspaceJid
            self.sessionId = sessionId
        }
    }

    public static func transitionCompactChatPath(
        fromRegular: Bool,
        toRegular: Bool,
        currentPath: [ChatRouteKey],
        activeRoute: ChatRouteKey?
    ) -> [ChatRouteKey] {
        if !toRegular {
            // Folding (regular -> compact): carry active session into compact NavigationStack so user stays in chat.
            if fromRegular, let activeRoute {
                return [activeRoute]
            }
            return currentPath
        } else {
            // Unfolding (compact -> regular): clear compact NavigationStack so split-view sidebar + detail owns navigation.
            return []
        }
    }

    public static func transitionPlatformState(
        toRegular: Bool,
        compactPath: [PlatformDestination],
        splitSelection: PlatformDestination?,
        detailPath: [PlatformDestination] = []
    ) -> (compactPath: [PlatformDestination], splitSelection: PlatformDestination?, detailPath: [PlatformDestination]) {
        if toRegular {
            if let root = compactPath.first {
                return (compactPath: [], splitSelection: root, detailPath: Array(compactPath.dropFirst()))
            }
            return (compactPath: [], splitSelection: splitSelection ?? .appearance, detailPath: detailPath)
        } else {
            if compactPath.isEmpty {
                if !detailPath.isEmpty {
                    let root = splitSelection ?? .appearance
                    return (compactPath: [root] + detailPath, splitSelection: root, detailPath: [])
                }
                if let splitSelection, splitSelection != .appearance {
                    return (compactPath: [splitSelection], splitSelection: splitSelection, detailPath: [])
                }
            }
            return (compactPath: compactPath, splitSelection: splitSelection, detailPath: [])
        }
    }

    /// Preserves the active Agent profile route across compact ⇄ regular window resizing.
    /// When regular width uses the unified single `NavigationStack` (`usesSingleStackInRegular == true`),
    /// `compactPath` is the single source of truth across both size classes, so an empty stack (user on
    /// the Agents list root or after navigating back) stays empty instead of auto-pushing a detail view.
    public static func transitionAgentSelection(
        toRegular: Bool,
        compactPath: [String],
        selectedProfileId: String?,
        usesSingleStackInRegular: Bool = true
    ) -> (compactPath: [String], selectedProfileId: String?) {
        if toRegular {
            let resolved = compactPath.last ?? selectedProfileId
            return (compactPath: compactPath, selectedProfileId: resolved)
        } else {
            if !usesSingleStackInRegular, compactPath.isEmpty, let selectedProfileId {
                return (compactPath: [selectedProfileId], selectedProfileId: selectedProfileId)
            }
            return (compactPath: compactPath, selectedProfileId: compactPath.last ?? selectedProfileId)
        }
    }

    /// Compact Platform path after a programmatic jump (deep link, ⌘K) to `destination`.
    ///
    /// The jump replaces whatever the user last left on the Platform stack instead of appending to it:
    /// appending made a stale page (e.g. `.settings` → "账号与服务器设置") the back target of the inbox.
    /// When the stack root already renders the selection (macOS detail canvas), the path stays empty so
    /// the destination is not pushed on top of itself.
    public static func platformPath(
        opening destination: PlatformDestination,
        rootShowsSelection: Bool
    ) -> [PlatformDestination] {
        rootShowsSelection ? [] : [destination]
    }

    /// A route on the compact (iPhone) chat `NavigationStack`.
    public enum CompactChatStackRoute: Hashable, Sendable {
        case session(ChatRouteKey)
        /// The pending inbox opened from the conversation list; it stays on the chat stack so
        /// back returns to the conversation list and the tab never changes.
        case inbox
    }

    /// Scene selection and inbox presentation survive both layouts. A rotation
    /// within regular width must not replay a push or dismiss the inspector.
    public static func transitionChatPresentation(
        fromRegular: Bool,
        toRegular: Bool,
        compactPath: [CompactChatStackRoute],
        activeRoute: ChatRouteKey?,
        inboxPresented: Bool,
        inspectorPresented: Bool
    ) -> (compactPath: [CompactChatStackRoute], inspectorPresented: Bool) {
        guard fromRegular != toRegular else { return (compactPath, inspectorPresented) }
        let sessions = transitionCompactChatPath(
            fromRegular: fromRegular,
            toRegular: toRegular,
            currentPath: sessionRoutes(in: compactPath),
            activeRoute: activeRoute
        )
        let path = compactChatPath(
            sessions.map(CompactChatStackRoute.session),
            inboxPresented: !toRegular && inboxPresented
        )
        return (path, toRegular && inspectorPresented)
    }

    /// Applies the chat-inbox presentation flag to the compact chat stack.
    /// Presenting pushes `.inbox` once on top of the current stack; dismissing pops `.inbox` and
    /// anything pushed after it.
    public static func compactChatPath(
        _ path: [CompactChatStackRoute],
        inboxPresented: Bool
    ) -> [CompactChatStackRoute] {
        if inboxPresented {
            if path.last == .inbox { return path }
            return path.filter { $0 != .inbox } + [.inbox]
        }
        guard let index = path.firstIndex(of: .inbox) else { return path }
        return Array(path[..<index])
    }

    /// The inbox flag after the compact chat stack changed under the user (system back button or
    /// edge swipe). Popping `.inbox` off the stack closes the inbox; any other change keeps it.
    public static func inboxPresented(
        afterCompactPathChange path: [CompactChatStackRoute],
        currentlyPresented: Bool
    ) -> Bool {
        currentlyPresented && path.contains(.inbox)
    }

    /// Session routes on the compact chat stack, for the fold/unfold transition.
    public static func sessionRoutes(in path: [CompactChatStackRoute]) -> [ChatRouteKey] {
        path.compactMap { route in
            if case let .session(key) = route { return key }
            return nil
        }
    }
}
