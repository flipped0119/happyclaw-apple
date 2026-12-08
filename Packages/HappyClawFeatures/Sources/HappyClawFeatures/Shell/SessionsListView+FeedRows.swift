import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension WorkspaceSessionSidebarView {
    @ViewBuilder
    func folderFilterChip(
        id: String,
        title: String,
        emoji: String?,
        systemImage: String?,
        badgeCount: Int?,
        isRunning: Bool,
        workspace: WorkspaceGroup?
    ) -> some View {
        let selected = effectiveFolderFilter == id
        let isProtectedHome = (workspace?.isHome == true) || (workspace?.isMyHome == true)

        Button {
            HCHaptics.selection()
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                selectedFolderFilter = id
            }
        } label: {
            HStack(spacing: 5) {
                if let emoji, !emoji.isEmpty {
                    Text(emoji).font(.caption)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(selected ? palette.onAccent : (id == "__pinned__" ? .orange : palette.accent))
                }
                Text(title)
                    .font(.subheadline.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? palette.onAccent : palette.textPrimary)
                    .lineLimit(1)
                if isRunning {
                    Circle()
                        .fill(selected ? palette.onAccent : palette.success)
                        .frame(width: 6, height: 6)
                } else if let badgeCount, badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(selected ? palette.onAccent.opacity(0.85) : palette.textMuted)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(selected ? palette.accent : palette.surface)
                    .overlay(
                        Capsule().strokeBorder(
                            selected ? Color.clear : palette.border.opacity(0.75),
                            lineWidth: 0.7
                        )
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let workspace {
                Button {
                    workspaceForFiles = workspace
                } label: {
                    Label("浏览工作区文件与目录", systemImage: "folder")
                }
                Button {
                    store.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Label("新建会话", systemImage: "square.and.pencil")
                }
                if !isProtectedHome {
                    Button {
                        Task { await store.togglePinWorkspace(workspace) }
                    } label: {
                        Label(workspace.isPinned ? "取消置顶工作区" : "置顶工作区", systemImage: workspace.isPinned ? "pin.slash" : "pin")
                    }
                }
                Button {
                    workspaceRenameDraft = workspace.name
                    workspacePendingRename = workspace
                } label: {
                    Label("重命名工作区", systemImage: "pencil")
                }
                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        workspacePendingDelete = workspace
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
                }
            }
        }
    }

    @ViewBuilder
    func telegramConversationRow(_ item: StreamFeedItem) -> some View {
        let workspace = item.workspace
        let session = item.session
        let isSelected = store.selectedWorkspaceJid == workspace.jid && store.selectedSessionId == session.id
        let isRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
        let isStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
        let showWorkspaceTag = selectedFolderFilter == "__all__" || selectedFolderFilter == "__pinned__"
        let relativeTime = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt)
        let previewText: String = {
            if isStopping { return "正在停止当前生成…" }
            if isRunning { return "正在思考与生成回复…" }
            if let p = session.lastMessagePreview?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                return InlineMarkdown.plainPreview(p)
            }
            return "点击进入对话"
        }()

        Button {
            HCHaptics.light()
            openSession(workspaceJid: workspace.jid, sessionId: session.id)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                workspaceAvatarBadge(workspace: workspace, isRunning: isRunning)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(session.name)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)

                        if showWorkspaceTag {
                            Text(workspace.name)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(palette.surface.opacity(0.9))
                                        .overlay(Capsule().strokeBorder(palette.border.opacity(0.65), lineWidth: 0.6))
                                )
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        HStack(spacing: 4) {
                            if session.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.orange)
                            }
                            if let relativeTime {
                                Text(relativeTime)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(palette.textMuted)
                            }
                        }
                    }

                    Text(previewText)
                        .font(.system(size: 14))
                        .foregroundStyle(isStopping ? palette.warning : (isRunning ? palette.accent : palette.textSecondary))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .listRowBackground(
            isSelected
                ? palette.accentSoft.opacity(0.55)
                : (session.isPinned ? palette.accent.opacity(palette.isDark ? 0.07 : 0.045) : palette.canvas)
        )
        .alignmentGuide(.listRowSeparatorLeading) { _ in 60 }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                pinFeedbackTrigger += 1
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            } label: {
                Label(
                    session.isPinned ? "取消置顶" : "置顶",
                    systemImage: session.isPinned ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if isRunning || isStopping {
                Button {
                    HCHaptics.medium()
                    Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                } label: {
                    Label(isStopping ? "停止中" : "中断", systemImage: "stop.circle.fill")
                }
                .tint(.red)
                .disabled(isStopping)
            }
            Button(role: .destructive) {
                sessionPendingDelete = (workspace.jid, session)
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                sessionRenameDraft = session.name
                sessionPendingRename = (workspace.jid, session)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.indigo)
        }
        .contextMenu {
            if isRunning || isStopping {
                Button {
                    HCHaptics.medium()
                    Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                } label: {
                    Label(isStopping ? "正在停止…" : "中断当前生成", systemImage: "stop.circle")
                }
                .disabled(isStopping)
                Divider()
            }
            Button {
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            } label: {
                Label(session.isPinned ? "取消置顶会话" : "置顶会话", systemImage: session.isPinned ? "pin.slash" : "pin")
            }
            Button {
                sessionRenameDraft = session.name
                sessionPendingRename = (workspace.jid, session)
            } label: {
                Label("重命名会话", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                sessionPendingDelete = (workspace.jid, session)
            } label: {
                Label("删除会话", systemImage: "trash")
            }
        }
    }

    /// Distinct, soft Telegram/Mew-inspired 46×46 avatar for each workspace:
    /// - Home keeps the official HappyClaw emblem
    /// - Workspaces with an emoji render it centered on a soft tinted squircle
    /// - All other workspaces derive a deterministic soft gradient + clean monogram (eliminating repeated identical icons)
    func workspaceAvatarBadge(workspace: WorkspaceGroup, isRunning: Bool) -> some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let tint = Self.workspaceAvatarTint(for: workspace.name)
        let monogram = String(workspace.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()

        return ZStack(alignment: .bottomTrailing) {
            if isProtectedHome {
                HCBrandMark(size: 46)
            } else if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(tint.opacity(palette.isDark ? 0.26 : 0.14))
                    Text(emoji)
                        .font(.system(size: 24))
                }
                .frame(width: 46, height: 46)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.88), tint.opacity(0.62)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(monogram.isEmpty ? "H" : monogram)
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: 46, height: 46)
            }

            if isRunning {
                Circle()
                    .fill(palette.success)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(palette.canvas, lineWidth: 2))
                    .offset(x: 2, y: 2)
            }
        }
    }

    static func workspaceAvatarTint(for name: String) -> Color {
        let swatches: [Color] = [
            Color(red: 0.24, green: 0.56, blue: 0.96), // Sky Blue
            Color(red: 0.16, green: 0.70, blue: 0.52), // Emerald
            Color(red: 0.56, green: 0.40, blue: 0.92), // Violet
            Color(red: 0.92, green: 0.44, blue: 0.30), // Coral
            Color(red: 0.88, green: 0.60, blue: 0.16), // Amber
            Color(red: 0.14, green: 0.64, blue: 0.72), // Teal
            Color(red: 0.86, green: 0.34, blue: 0.56), // Rose
        ]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return swatches[Int(hash.magnitude % UInt(swatches.count))]
    }

}
