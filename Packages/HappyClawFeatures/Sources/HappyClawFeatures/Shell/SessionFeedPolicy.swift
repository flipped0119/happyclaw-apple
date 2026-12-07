import Foundation
import HappyClawKit

/// Pure sorting policy for unified cross-workspace conversation feeds (iOS & macOS).
///
/// Used by both `HappyClawRootView` (iOS/iPadOS) and `MacTelegramShellView` (macOS) so
/// sessions with equal timestamps deterministically rank the user's Home workspace ahead
/// of secondary workspaces rather than falling through to arbitrary JID alphabetical order.
public enum HCSessionFeedPolicy {
    /// Deterministic ordering for unified conversation feeds:
    /// 1. Pinned sessions first (most recently pinned first).
    /// 2. Most recently active (or created) sessions first.
    /// 3. Home workspace before secondary workspaces when timestamps tie.
    /// 4. Stable identifier tie-breaker.
    public static func isOrderedBefore(
        lhsWorkspace: WorkspaceGroup,
        lhsSession: SessionInfo,
        lhsId: String,
        rhsWorkspace: WorkspaceGroup,
        rhsSession: SessionInfo,
        rhsId: String
    ) -> Bool {
        if lhsSession.isPinned != rhsSession.isPinned {
            return lhsSession.isPinned
        }
        if lhsSession.isPinned && rhsSession.isPinned {
            let lp = lhsSession.pinnedAt ?? ""
            let rp = rhsSession.pinnedAt ?? ""
            if lp != rp { return lp > rp }
        }
        let lt = lhsSession.lastActiveAt ?? lhsSession.createdAt
        let rt = rhsSession.lastActiveAt ?? rhsSession.createdAt
        if lt != rt { return lt > rt }
        let lhsIsHome = lhsWorkspace.isHome == true
        let rhsIsHome = rhsWorkspace.isHome == true
        if lhsIsHome != rhsIsHome {
            return lhsIsHome
        }
        return lhsId < rhsId
    }
}
