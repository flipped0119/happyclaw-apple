import Foundation

/// Pure bidirectional navigation state transitions across compact (iPhone / folded iPhone Duo 5.4")
/// and regular (iPad / unfolded iPhone Duo 7.6" / macOS) size classes.
/// Extracted as pure functions so fold/unfold continuity is 100% unit-tested without UI flakiness.
public enum HCAdaptiveNavigationPolicy {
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
        splitSelection: PlatformDestination?
    ) -> (compactPath: [PlatformDestination], splitSelection: PlatformDestination?) {
        if toRegular {
            let resolved = compactPath.last ?? splitSelection ?? .appearance
            return (compactPath: [], splitSelection: resolved)
        } else {
            if compactPath.isEmpty, let splitSelection, splitSelection != .appearance {
                return (compactPath: [splitSelection], splitSelection: splitSelection)
            }
            return (compactPath: compactPath, splitSelection: splitSelection)
        }
    }
}
