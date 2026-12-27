import Foundation
import HappyClawKit

/// Pure selection & priority policy for the floating approval banner docked above the chat composer
/// (Alma `6d726b29` parity).
public enum WorkItemApprovalBannerPolicy {
    public enum ScopeMatch: Int, Comparable, Sendable, Equatable {
        /// Directly belongs to the open session (`agentId` or `originAgentId` matches `activeSessionId`).
        case currentSession = 0
        /// Belongs to another session / delegated worker inside the same workspace.
        case currentWorkspace = 1

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public struct Candidate: Equatable, Sendable {
        public let item: WorkItem
        public let scope: ScopeMatch

        public init(item: WorkItem, scope: ScopeMatch) {
            self.item = item
            self.scope = scope
        }
    }

    /// Selects open `needsApproval` work items relevant to `(workspaceJid, sessionId)`:
    /// - Excludes ended items and non-approval stages (`working`, `answer`, `blocked`, `ready`, etc.).
    /// - Deduplicates by `id`, keeping the newest detail via `WorkItemPolicy.isStrictlyNewer`.
    /// - Ranks current-session items ahead of workspace-level items, and within each tier sorts by
    ///   `updatedAt` descending (matching `WorkItemPolicy.sortByUpdatedAtDescending`).
    public static func candidates(
        needsMeItems: [WorkItem],
        workspaceItems: [WorkItem] = [],
        activeWorkspaceJid: String?,
        activeSessionId: String?
    ) -> [Candidate] {
        guard let rawWorkspace = activeWorkspaceJid?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawWorkspace.isEmpty else {
            return []
        }
        let activeSession = activeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validSession = activeSession?.isEmpty == false ? activeSession : nil

        // Deduplicate across both feeds, keeping the freshest copy per item ID.
        var freshestByID: [String: WorkItem] = [:]
        for item in workspaceItems + needsMeItems {
            if let existing = freshestByID[item.id] {
                if WorkItemPolicy.isStrictlyNewer(item, than: existing) {
                    freshestByID[item.id] = item
                }
            } else {
                freshestByID[item.id] = item
            }
        }

        let eligible = freshestByID.values.filter { item in
            guard !WorkItemPolicy.isEnded(item), item.needsApproval else { return false }
            return item.workspaceJid?.trimmingCharacters(in: .whitespacesAndNewlines) == rawWorkspace
        }
        guard !eligible.isEmpty else { return [] }

        let sorted = WorkItemPolicy.sortByUpdatedAtDescending(Array(eligible))
        var sessionMatches: [Candidate] = []
        var workspaceMatches: [Candidate] = []
        for item in sorted {
            let matchesSession: Bool = {
                guard let validSession else { return false }
                let exec = item.agentId?.trimmingCharacters(in: .whitespacesAndNewlines)
                let origin = item.originAgentId?.trimmingCharacters(in: .whitespacesAndNewlines)
                return exec == validSession || origin == validSession
            }()
            if matchesSession {
                sessionMatches.append(Candidate(item: item, scope: .currentSession))
            } else {
                workspaceMatches.append(Candidate(item: item, scope: .currentWorkspace))
            }
        }
        return sessionMatches + workspaceMatches
    }

    /// Short origin caption rendered on the banner header.
    public static func originLabel(for item: WorkItem, scope: ScopeMatch) -> String {
        if scope == .currentSession {
            return "当前会话"
        }
        switch item.origin?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "delegated":
            return "委派任务"
        case "team":
            return "团队任务"
        default:
            return "当前工作区"
        }
    }
}
