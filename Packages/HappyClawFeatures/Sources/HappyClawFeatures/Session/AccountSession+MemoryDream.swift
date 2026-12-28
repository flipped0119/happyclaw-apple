import HappyClawKit

@MainActor
extension AccountSession {
    func canManageWorkspaceMemoryDream(workspaceJid: String) -> Bool {
        guard !isClosed, let user = store.currentUser, user.role != "guest" else { return false }
        let workspace = store.workspaces.first { $0.jid == workspaceJid }
        return workspace?.canModify != false && workspace?.readOnly != true
    }

    func updateWorkspaceMemoryDreamConfig(
        workspaceJid: String,
        enabled: Bool? = nil,
        mode: MemoryDreamMode? = nil,
        merging existing: MemoryDreamConfig = MemoryDreamConfig()
    ) async throws -> MemoryDreamConfig {
        try await withManagementClient {
            try await $0.updateMemoryDreamConfig(workspaceJid: workspaceJid, enabled: enabled, mode: mode, merging: existing)
        }
    }

    func runWorkspaceMemoryDream(workspaceJid: String, dryRun: Bool = false, force: Bool = true,
                                 allowHighChurn: Bool = false) async throws -> MemoryDreamRunResult {
        try await withManagementClient {
            try await $0.runMemoryDream(workspaceJid: workspaceJid, dryRun: dryRun, force: force, allowHighChurn: allowHighChurn)
        }
    }

    func undoWorkspaceMemoryDreamRun(workspaceJid: String, runId: String) async throws -> MemoryDreamUndoResult {
        try await withManagementClient {
            try await $0.undoMemoryDreamRun(workspaceJid: workspaceJid, runId: runId)
        }
    }
}
