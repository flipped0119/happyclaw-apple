import Foundation
import HappyClawKit

extension DemoHub {
    func patchGroup(jid: String, body: [String: Any], url: URL) -> (Data, HTTPURLResponse) {
        let icon = WorkspaceGroup.normalizedIcon(body["icon_emoji"] as? String)
        if let raw = body["icon_emoji"], !(raw is NSNull), !(raw is String) || (icon?.utf16.count ?? 0) > 16 {
            return jsonError(url, status: 400, message: "Invalid icon")
        }
        return lock.withLock {
            guard let idx = state.workspaces.firstIndex(where: { $0.jid == jid }) else {
                return jsonError(url, status: 404, message: "Workspace not found")
            }
            let old = state.workspaces[idx]
            if body["icon_emoji"] != nil && old.readOnly == true {
                return jsonError(url, status: 403, message: "Read-only workspace")
            }
            let updated = WorkspaceGroup(
                jid: jid, name: body["name"] as? String ?? old.name, folder: old.folder, addedAt: old.addedAt,
                interactionMode: old.interactionMode, workMode: body["work_mode"] as? String ?? old.workMode,
                kind: old.kind, isHome: old.isHome, isMyHome: old.isMyHome, executionMode: old.executionMode,
                agentProfileId: old.agentProfileId, agentProfileName: old.agentProfileName,
                agentProfileAvatarEmoji: old.agentProfileAvatarEmoji,
                pinnedAt: (body["is_pinned"] as? Bool).map { $0 ? isoNow() : nil } ?? old.pinnedAt,
                lastMessageTime: old.lastMessageTime, readOnly: old.readOnly,
                customCwd: old.customCwd, canModify: old.canModify, conversationNavMode: old.conversationNavMode,
                conversationSource: old.conversationSource, iconEmoji: body["icon_emoji"] == nil ? old.iconEmoji : icon
            )
            state.workspaces[idx] = updated
            var response: [String: Any] = ["success": true, "icon_emoji": updated.iconEmoji as Any? ?? NSNull()]
            response["pinned_at"] = updated.pinnedAt
            return jsonOK(url, response)
        }
    }
}
