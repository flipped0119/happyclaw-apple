import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

/// Isolates sidebar modal sheets, alerts, confirmation dialogs, and web-route handoffs into
/// shallow leaf drivers attached in `.background`. Keeping these out of `SessionsListContentView.body`
/// prevents unoptimized Debug builds from nesting nine multi-branch presentation modifiers around
/// the sidebar `List` / `searchable` / `toolbar` type tree (preserving the 512 KB main-thread stack budget).
struct SessionsListModalsHost: View {
    let store: AppStore
    let scene: SceneSession
    @Binding var workspacePendingDelete: WorkspaceGroup?
    @Binding var workspacePendingRename: WorkspaceGroup?
    @Binding var workspaceRenameDraft: String
    @Binding var workspaceForIconPicker: WorkspaceGroup?
    @Binding var workspaceForFiles: WorkspaceGroup?
    @Binding var settingsWorkspace: WorkspaceGroup?
    @Binding var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @Binding var sessionProtectedFromDelete: (workspaceJid: String, session: SessionInfo, groupName: String)?
    @Binding var sessionPendingCreateGroup: (workspaceJid: String, session: SessionInfo)?
    @Binding var newCustomGroupNameDraft: String
    @Binding var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @Binding var sessionRenameDraft: String

    private var hasAnySidebarModal: Bool {
        workspacePendingDelete != nil
            || workspacePendingRename != nil
            || workspaceForIconPicker != nil
            || workspaceForFiles != nil
            || settingsWorkspace != nil
            || sessionPendingDelete != nil
            || sessionProtectedFromDelete != nil
            || sessionPendingCreateGroup != nil
            || sessionPendingRename != nil
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: hasAnySidebarModal, initial: true) { _, active in
                if scene.sidebarModalPresented != active {
                    scene.sidebarModalPresented = active
                }
            }
            .onDisappear {
                if scene.sidebarModalPresented {
                    scene.sidebarModalPresented = false
                }
            }
            .background {
                SessionsListWorkspaceDialogsDriver(
                    store: store,
                    workspacePendingDelete: $workspacePendingDelete,
                    workspacePendingRename: $workspacePendingRename,
                    workspaceRenameDraft: $workspaceRenameDraft
                )
            }
            .background {
                SessionsListWorkspaceSheetsDriver(
                    scene: scene,
                    workspaceForIconPicker: $workspaceForIconPicker,
                    workspaceForFiles: $workspaceForFiles,
                    settingsWorkspace: $settingsWorkspace
                )
            }
            .background {
                SessionsListSessionDeleteDriver(
                    store: store,
                    scene: scene,
                    sessionPendingDelete: $sessionPendingDelete,
                    sessionProtectedFromDelete: $sessionProtectedFromDelete
                )
            }
            .background {
                SessionsListSessionEditDialogsDriver(
                    store: store,
                    scene: scene,
                    sessionPendingCreateGroup: $sessionPendingCreateGroup,
                    newCustomGroupNameDraft: $newCustomGroupNameDraft,
                    sessionPendingRename: $sessionPendingRename,
                    sessionRenameDraft: $sessionRenameDraft
                )
            }
    }
}

private struct SessionsListWorkspaceDialogsDriver: View {
    let store: AppStore
    @Binding var workspacePendingDelete: WorkspaceGroup?
    @Binding var workspacePendingRename: WorkspaceGroup?
    @Binding var workspaceRenameDraft: String

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .hcConfirmationDialog(
                "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
                item: $workspacePendingDelete,
                titleVisibility: .visible
            ) { target in
                Button("删除工作区", role: .destructive) {
                    Task { await store.deleteWorkspace(jid: target.jid) }
                }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("将永久删除该工作区及其下的全部会话记录，此操作不可撤销。")
            }
            .hcAlert("重命名工作区", item: $workspacePendingRename) { target in
                TextField("工作区名称", text: $workspaceRenameDraft)
                Button("取消", role: .cancel) {}
                Button("保存") {
                    let nextName = workspaceRenameDraft
                    Task { await store.renameWorkspace(jid: target.jid, name: nextName) }
                }
            }
    }
}

private struct SessionsListWorkspaceSheetsDriver: View {
    let scene: SceneSession
    @Binding var workspaceForIconPicker: WorkspaceGroup?
    @Binding var workspaceForFiles: WorkspaceGroup?
    @Binding var settingsWorkspace: WorkspaceGroup?

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .sheet(item: $workspaceForIconPicker) { ws in
                if let account = scene.accountSession, ws.readOnly != true {
                    WorkspaceIconPickerSheet(workspace: ws, account: account)
                }
            }
            .sheet(item: $workspaceForFiles) { ws in
                WorkspaceFilesBrowserSheet(workspace: ws, sessionId: nil)
            }
            .openWebRoute(on: $settingsWorkspace) { HCWebRoute.workspaceSettings(folder: $0.folder) }
    }
}

private struct SessionsListSessionDeleteDriver: View {
    let store: AppStore
    let scene: SceneSession
    @Binding var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @Binding var sessionProtectedFromDelete: (workspaceJid: String, session: SessionInfo, groupName: String)?

    private var workspaceSidebarPrefs: WorkspaceSidebarPrefsStore? {
        scene.accountSession?.workspaceSidebarPrefs
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .hcConfirmationDialog(
                "删除会话「\(sessionPendingDelete?.session.name ?? "")」？",
                item: $sessionPendingDelete,
                titleVisibility: .visible
            ) { target in
                Button("删除会话", role: .destructive) {
                    let latestSession = store.sessionsByWorkspace[target.workspaceJid]?.first { $0.id == target.session.id } ?? target.session
                    switch SidebarCustomGroupCoordinator.deleteEligibility(
                        workspaceJid: target.workspaceJid,
                        session: latestSession,
                        prefs: workspaceSidebarPrefs
                    ) {
                    case .allowed:
                        Task { await store.deleteSession(workspaceJid: target.workspaceJid, sessionId: target.session.id) }
                    case let .protectedInCustomGroup(groupName):
                        HCHaptics.warning()
                        sessionProtectedFromDelete = (target.workspaceJid, latestSession, groupName)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("该会话的对话记录将被删除，不会影响工作区文件与持久记忆。")
            }
            .hcAlert("无法删除会话", item: $sessionProtectedFromDelete) { target in
                Button("移出分组") {
                    guard let prefs = workspaceSidebarPrefs else { return }
                    Task {
                        await SidebarCustomGroupCoordinator.moveSessionToGroup(
                            workspaceJid: target.workspaceJid,
                            session: target.session,
                            groupId: nil,
                            store: store,
                            prefs: prefs
                        )
                    }
                }
                Button("归档会话") {
                    let key = SessionAddress.runtimeJid(workspaceJid: target.workspaceJid, sessionId: target.session.id)
                    workspaceSidebarPrefs?.setSessionArchived(true, for: key)
                    store.showToast("已归档会话「\(target.session.name)」")
                }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text(HCSidebarSessionRemovalPolicy.protectionMessage(groupName: target.groupName))
            }
    }
}

private struct SessionsListSessionEditDialogsDriver: View {
    let store: AppStore
    let scene: SceneSession
    @Binding var sessionPendingCreateGroup: (workspaceJid: String, session: SessionInfo)?
    @Binding var newCustomGroupNameDraft: String
    @Binding var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @Binding var sessionRenameDraft: String

    private var workspaceSidebarPrefs: WorkspaceSidebarPrefsStore? {
        scene.accountSession?.workspaceSidebarPrefs
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .hcAlert("新建分组", item: $sessionPendingCreateGroup) { target in
                TextField("分组名称（最多 32 字）", text: $newCustomGroupNameDraft)
                Button("取消", role: .cancel) {}
                Button("创建并移入") {
                    guard let prefs = workspaceSidebarPrefs,
                          let group = prefs.createCustomGroup(named: newCustomGroupNameDraft) else { return }
                    Task {
                        await SidebarCustomGroupCoordinator.moveSessionToGroup(
                            workspaceJid: target.workspaceJid,
                            session: target.session,
                            groupId: group.id,
                            store: store,
                            prefs: prefs
                        )
                    }
                }
            } message: { _ in
                Text("创建自定义分组并将该会话直接移入其中（若原已置顶将自动取消置顶）。")
            }
            .hcAlert("重命名会话", item: $sessionPendingRename) { target in
                TextField("会话名称（最多 40 字）", text: $sessionRenameDraft)
                    .onChange(of: sessionRenameDraft) { _, value in
                        let clamped = SessionNameLimit.clamped(value)
                        if clamped != value { sessionRenameDraft = clamped }
                    }
                Button("取消", role: .cancel) {}
                Button("保存") {
                    let nextName = sessionRenameDraft
                    Task {
                        await store.renameSession(
                            workspaceJid: target.workspaceJid,
                            sessionId: target.session.id,
                            name: nextName
                        )
                    }
                }
            } message: { _ in
                Text("会话名称最多 \(SessionNameLimit.maxLength) 字，输入到上限后不能再继续输入。")
            }
    }
}
