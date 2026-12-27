import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct WorkspaceArchivedSectionView<Children: View>: View {
    @Environment(\.hcPalette) private var palette
    let workspaces: [WorkspaceGroup]
    let avatarJids: Set<String>
    let isSearching: Bool
    @Binding var expanded: Bool
    let prefs: WorkspaceSidebarPrefsStore
    let isWorkspaceExpanded: (String) -> Bool
    let toggleWorkspace: (String) -> Void
    let onSetIcon: (WorkspaceGroup) -> Void
    @ViewBuilder let children: (WorkspaceGroup) -> Children

    var body: some View {
        if !workspaces.isEmpty {
            Section {
                Button {
                    HCHaptics.light()
                    expanded.toggle()
                } label: {
                    HStack {
                        Label(isSearching ? "已归档中匹配 \(workspaces.count) 个" : "已归档（\(workspaces.count)）",
                              systemImage: "archivebox")
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").hcFont(.caption)
                    }
                    .hcFont(.meta)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.textSecondary)
                if expanded {
                    ForEach(workspaces) { workspace in
                        archivedRow(workspace)
                        if isWorkspaceExpanded(workspace.jid) {
                            children(workspace)
                        }
                    }
                }
            }
        }
    }

    private func archivedRow(_ workspace: WorkspaceGroup) -> some View {
        HStack(spacing: 6) {
            Button {
                HCHaptics.light()
                toggleWorkspace(workspace.jid)
            } label: {
                HStack(spacing: 8) {
                    WorkspaceSidebarIcon(
                        workspace: workspace, showsAgentAvatar: avatarJids.contains(workspace.jid),
                        customIcon: prefs.customIcon(for: workspace.jid)
                    )
                    Text(workspace.name).hcFont(.meta).foregroundStyle(palette.textPrimary).lineLimit(1)
                    Spacer(minLength: 2)
                    Image(systemName: isWorkspaceExpanded(workspace.jid) ? "chevron.down" : "chevron.right")
                        .hcFont(.caption)
                }
                .foregroundStyle(palette.textSecondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button("取消归档") { restore(workspace) }
                .buttonStyle(.borderless)
                .hcFont(.caption)
        }
        .contextMenu {
            if workspace.readOnly != true {
                Button("设置图标", systemImage: "face.smiling") { onSetIcon(workspace) }
            }
            Button("取消归档", systemImage: "tray.and.arrow.up") { restore(workspace) }
        }
    }

    private func restore(_ workspace: WorkspaceGroup) {
        HCHaptics.light()
        prefs.setArchived(false, for: workspace.jid)
    }
}
