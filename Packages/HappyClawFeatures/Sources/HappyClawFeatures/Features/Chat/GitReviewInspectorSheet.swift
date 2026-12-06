import SwiftUI
import HappyClawDesignSystem
import HappyClawKit

/// Hermex-inspired read-only Workspace Git Status & Single-File Unified Diff Reviewer
/// backed directly by HappyClaw's `/api/groups/:jid/git/status` and `/api/groups/:jid/git/diff`.
struct WorkspaceGitReviewSection: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    /// Explicit workspace/session override so opening the file browser from the workspace list
    /// always inspects THAT workspace's repository rather than the currently active chat's.
    var targetWorkspaceJid: String? = nil
    var targetSessionId: String? = nil

    @State private var status: GitStatusSnapshot?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var selectedFile: HCGitReviewFile?

    private var resolvedWorkspaceJid: String? {
        targetWorkspaceJid ?? store.selectedWorkspaceJid
    }

    private var resolvedSessionId: String? {
        targetWorkspaceJid != nil ? targetSessionId : store.selectedSessionId
    }

    private var taskIdentity: String {
        "\(resolvedWorkspaceJid ?? "")#\(resolvedSessionId ?? "")"
    }

    var body: some View {
        Section {
            if isLoading && status == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取 Git 变更…")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
            } else if let status, status.state == "ok" {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    Text(status.branch ?? "HEAD")
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    if status.ahead > 0 {
                        Text("↑\(status.ahead)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.success)
                    }
                    if status.behind > 0 {
                        Text("↓\(status.behind)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.warning)
                    }
                    Button {
                        Task { await loadStatus() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新 Git 状态")
                }

                if status.files.isEmpty {
                    Label("工作区干净，暂无未提交变更", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(palette.success)
                } else {
                    ForEach(status.files.prefix(25)) { file in
                        Button {
                            HCHaptics.light()
                            selectedFile = file
                        } label: {
                            HStack(spacing: 8) {
                                Text(file.shortStatusLetter)
                                    .font(.caption2.weight(.bold).monospaced())
                                    .foregroundStyle(statusColor(for: file.status))
                                    .frame(width: 18, height: 18)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(statusColor(for: file.status).opacity(0.14))
                                    )

                                Text(file.path)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer(minLength: 4)

                                if let add = file.additions, add > 0 {
                                    Text("+\(add)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(palette.success)
                                }
                                if let del = file.deletions, del > 0 {
                                    Text("-\(del)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(palette.danger)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    let hiddenCount = max(0, max(status.totalFiles, status.files.count) - 25)
                    if hiddenCount > 0 || status.truncated {
                        Text(hiddenCount > 0
                            ? "另有 \(hiddenCount) 个变更文件未展开（共 \(max(status.totalFiles, status.files.count)) 个）"
                            : "变更文件列表已截断，请在桌面端或终端查看完整列表")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                    }
                }
            } else if let status {
                let fallbackText: String = {
                    switch status.state {
                    case "not_git_repo": return "当前工作区目录不是 Git 仓库"
                    case "unavailable": return "当前工作区暂不支持 Git 审阅（仅 Host 模式可用）"
                    case "error": return "读取 Git 状态失败"
                    default: return "当前工作区暂无可审阅的 Git 状态"
                    }
                }()
                Text(status.displayErrorMessage ?? fallbackText)
                    .font(.caption)
                    .foregroundStyle(status.state == "error" ? palette.danger : palette.textMuted)
            } else if let loadError {
                Text(loadError)
                    .font(.caption)
                    .foregroundStyle(palette.danger)
            } else {
                Text("当前工作区未绑定 Git 仓库或暂无代码变更")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
            }
        } header: {
            Text("Git 代码变更审阅")
        }
        .task(id: taskIdentity) {
            status = nil
            loadError = nil
            await loadStatus()
        }
        .sheet(item: $selectedFile) { file in
            GitSingleFileDiffSheet(
                file: file,
                workspaceJid: resolvedWorkspaceJid,
                sessionId: resolvedSessionId
            )
        }
    }

    private func loadStatus() async {
        guard let wsJid = resolvedWorkspaceJid else { return }
        if store.isDemoMode {
            status = GitStatusSnapshot(
                state: "ok",
                branch: "main",
                ahead: 1,
                behind: 0,
                files: [
                    HCGitReviewFile(path: "Sources/ChatFeatureView.swift", status: "modified", additions: 24, deletions: 6),
                    HCGitReviewFile(path: "Sources/RichMarkdownSupport.swift", status: "added", additions: 142, deletions: 0),
                ]
            )
            return
        }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        let result = await store.fetchActiveGitStatus(workspaceJid: wsJid, sessionId: resolvedSessionId)
        guard !Task.isCancelled else { return }
        switch result {
        case let .success(snap):
            status = snap
        case let .failure(err):
            loadError = err.localizedDescription
        }
    }

    private func statusColor(for status: String) -> Color {
        switch status {
        case "added", "untracked": return palette.success
        case "deleted": return palette.danger
        case "renamed", "copied": return palette.accent
        default: return palette.warning
        }
    }
}

private struct GitSingleFileDiffSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    let file: HCGitReviewFile
    let workspaceJid: String?
    let sessionId: String?
    @State private var diffPayload: GitFileDiff?
    @State private var isLoading = true
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在加载文件 Diff…")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorText {
                    ContentUnavailableView("无法读取 Diff", systemImage: "exclamationmark.triangle", description: Text(errorText))
                } else if let diffPayload {
                    if diffPayload.state != "ok" {
                        ContentUnavailableView(
                            diffPayload.state == "error" ? "读取 Diff 失败" : "暂不可审阅 Diff",
                            systemImage: "exclamationmark.triangle",
                            description: Text(diffPayload.displayErrorMessage ?? "服务端返回状态：\(diffPayload.state)")
                        )
                    } else if diffPayload.binary {
                        ContentUnavailableView("二进制文件", systemImage: "doc.zipper", description: Text(diffPayload.diff))
                    } else if diffPayload.diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView("无文本差异", systemImage: "doc.text")
                    } else {
                        VStack(spacing: 0) {
                            if diffPayload.truncated {
                                HStack(spacing: 6) {
                                    Image(systemName: "scissors")
                                        .font(.caption2)
                                    Text("Diff 内容过大已截断，仅展示前段差异")
                                        .font(.caption2)
                                    Spacer()
                                }
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(palette.warning.opacity(0.12))
                            }
                            ScrollView([.vertical, .horizontal]) {
                                LazyVStack(alignment: .leading, spacing: 1) {
                                    ForEach(Array(diffPayload.diff.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, line in
                                        diffLine(line)
                                    }
                                }
                                .padding(12)
                                .textSelection(.enabled)
                            }
                            .background(palette.codeBackground)
                        }
                    }
                }
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle((file.path as NSString).lastPathComponent)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
            }
            .task {
                await loadDiff()
            }
        }
        .presentationDetents([.large])
        .hcAdaptiveSheetFrame(minWidth: 560, idealWidth: 720, minHeight: 480, idealHeight: 620)
    }

    private func loadDiff() async {
        defer { isLoading = false }
        if store.isDemoMode {
            diffPayload = GitFileDiff(
                path: file.path,
                diff: """
                @@ -12,6 +12,9 @@
                 struct DemoDiff {
                -    let oldRendering = true
                +    let syntaxHighlighting = true
                +    let mermaidAndLaTeX = true
                 }
                """
            )
            return
        }
        guard let wsJid = workspaceJid ?? store.selectedWorkspaceJid else { return }
        let res = await store.fetchActiveGitDiff(
            workspaceJid: wsJid,
            sessionId: workspaceJid != nil ? sessionId : store.selectedSessionId,
            filePath: file.path,
            origPath: file.origPath
        )
        switch res {
        case let .success(diff):
            diffPayload = diff
        case let .failure(err):
            errorText = err.localizedDescription
        }
    }

    @ViewBuilder
    private func diffLine(_ line: String) -> some View {
        let isAdd = line.hasPrefix("+") && !line.hasPrefix("+++")
        let isDel = line.hasPrefix("-") && !line.hasPrefix("---")
        let isHunk = line.hasPrefix("@@")
        Text(line.isEmpty ? " " : line)
            .font(palette.codeFont)
            .foregroundStyle(
                isAdd ? palette.success
                    : isDel ? palette.danger
                    : isHunk ? palette.accent
                    : palette.textPrimary
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 1.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isAdd ? palette.success.opacity(palette.isDark ? 0.16 : 0.10)
                    : isDel ? palette.danger.opacity(palette.isDark ? 0.16 : 0.10)
                    : isHunk ? palette.accentSoft
                    : Color.clear
            )
    }
}
