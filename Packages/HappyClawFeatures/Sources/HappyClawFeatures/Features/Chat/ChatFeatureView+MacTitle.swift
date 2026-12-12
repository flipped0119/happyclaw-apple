import SwiftUI
import HappyClawDesignSystem

extension ChatFeatureView {
    /// The macOS window title menu (click the session title in the title bar). It holds what the
    /// iOS title button opens, so session switching is one click away without a custom title pill.
    @ViewBuilder
    var macTitleMenu: some View {
        Button {
            scene.requestOpenQuickSwitcher()
        } label: {
            Label("切换会话…", systemImage: "rectangle.stack")
        }
        if let wsJid = scene.selectedWorkspaceJid {
            Button {
                scene.newSessionWorkspaceJid = wsJid
            } label: {
                Label("在此工作区新建会话", systemImage: "square.and.pencil")
            }
            .disabled(store.isCreatingSession)
        }
        if let wsJid = scene.selectedWorkspaceJid, let session = scene.selectedSession {
            Divider()
            Button {
                Task { await store.togglePinSession(workspaceJid: wsJid, session: session) }
            } label: {
                Label(session.isPinned ? "取消置顶" : "置顶", systemImage: session.isPinned ? "pin.slash" : "pin")
            }
            Button {
                openInspectorFromMenu()
            } label: {
                Label("会话详情", systemImage: "info.circle")
            }
        }
    }
}

/// The macOS window subtitle under the session title.
enum HCMacWindowTitlePolicy {
    static func subtitle(workspaceName: String?, connected: Bool) -> String {
        if !connected { return "正在重新连接…" }
        let trimmed = workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "HappyClaw" : trimmed
    }
}
