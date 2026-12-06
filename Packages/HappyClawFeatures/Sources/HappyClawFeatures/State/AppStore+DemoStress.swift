import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension AppStore {
    /// Launch argument that enlarges demo data for scroll-performance measurement.
    static let demoStressLaunchArgument = "--demo-stress"

    /// Replaces demo sessions and the active conversation with large deterministic datasets
    /// (≥150 feed rows, 240 rich messages). Only meaningful in demo mode.
    func applyDemoStressFixtures(
        sessionsPerWorkspace: Int = HappyClawStressFixtures.defaultSessionsPerWorkspace,
        messageCount: Int = HappyClawStressFixtures.defaultMessageCount
    ) {
        guard isDemoMode else { return }
        for (index, workspace) in workspaces.enumerated() {
            sessionsByWorkspace[workspace.jid] = HappyClawStressFixtures.sessions(
                workspaceIndex: index,
                count: sessionsPerWorkspace
            )
        }
        guard let workspaceJid = workspaces.first?.jid,
              let firstSession = sessionsByWorkspace[workspaceJid]?.first else { return }
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = firstSession.id
        if let key = activeSessionKey {
            messagesBySessionKey[key] = HappyClawStressFixtures.messages(chatJid: key, count: messageCount)
        }
    }
}
