import SwiftUI
import HappyClawChatUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport

/// 导出整段会话的入口。单独成一个视图：读取 `activeMessages`（过滤 + 排序整段历史）只让这一行
/// 依赖消息列表，检查器其余部分不会在打开时、以及流式回复的每个增量上跟着重算。
private struct SessionInspectorExportRow: View {
    @Environment(SceneSession.self) private var scene

    var body: some View {
        let messages = scene.activeMessages
        if !messages.isEmpty {
            let title = scene.selectedSession?.name ?? "HappyClaw 对话"
            ShareLink(
                item: HCConversationMarkdownExport(
                    title: title,
                    workspaceName: scene.selectedWorkspace?.name ?? "HappyClaw",
                    messages: messages
                ),
                preview: SharePreview("\(title).txt")
            ) {
                Label("导出完整会话为文本", systemImage: "square.and.arrow.up")
            }
        }
    }
}

// MARK: - Native Adaptive Session Inspector (Trailing Column on iPhone Duo Unfolded / Sheet on Compact)

struct SessionInspectorView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var previewTarget: WorkspaceReviewTarget?
    @State private var deleteTarget: WorkspaceReviewTarget?
    @State private var showDeleteFile = false
    @State private var showNewDirectory = false
    @State private var newDirectoryName = ""
    @State private var directoryTarget: WorkspaceReviewTarget?
    @State private var showModelPicker = false
    @State private var showFileImporter = false
    @State private var fileSearchText = ""
    @State private var showResetContextConfirm = false
    @State private var resetContextTarget: String?

    private var showsDismissButton: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private var currentSubpath: String {
        guard let wsJid = scene.selectedWorkspaceJid else { return "" }
        return store.currentFilesSubpath(for: wsJid)
    }

    private var filteredFiles: [WorkspaceFileEntry] {
        InspectorFileFilter.apply(fileSearchText, to: scene.activeFiles)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("上下文窗口") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("当前占用")
                                .font(.subheadline)
                            Spacer()
                            Text(usagePercentText)
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palette.accent)
                        }
                        ProgressView(value: min(1.0, max(0.0, (scene.activeContextUsage?.percentage ?? 0) / 100.0)))
                            .tint(palette.accent)
                        HStack {
                            Text("已用 \((scene.activeContextUsage?.usedTokens ?? 0).formatted())")
                            Spacer()
                            Text("上限 \((scene.activeContextUsage?.contextWindow ?? 200_000).formatted())")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                Section("模型与推理强度") {
                    Button {
                        showModelPicker = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(scene.activeModelSelection?.triggerLabel ?? scene.activeModelSummary.model)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                Text(
                                    scene.activeModelSelection?.isCustomSelection == true
                                        ? (scene.activeModelSelection?.activeConnection?.name ?? scene.activeModelSummary.connectionName ?? "自定义连接")
                                        : (scene.activeModelSelection?.defaultDescription ?? "跟随工作区默认模型")
                                )
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(2)
                            }
                            Spacer()
                            Text("切换")
                                .font(.subheadline)
                                .foregroundStyle(palette.accent)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    if let selection = scene.activeModelSelection, !selection.availableEfforts.isEmpty {
                        Picker("推理强度", selection: inspectorEffortBinding(for: selection)) {
                            ForEach(selection.availableEfforts, id: \.self) { effort in
                                Text(ModelEffortLabels.display(for: effort)).tag(effort)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section {
                    // 筛选框紧挨着结果，空结果提示不会被键盘和上方分区挤到屏幕外。
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                            .accessibilityHidden(true)
                        TextField("筛选当前目录文件", text: $fileSearchText)
                            .font(.subheadline)
                            .textFieldStyle(.plain)
                            .submitLabel(.search)
                            .accessibilityLabel("筛选当前目录文件")
                        if !fileSearchText.isEmpty {
                            Button {
                                fileSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除筛选")
                        }
                    }
                    Label("当前目录：/\(currentSubpath)", systemImage: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !currentSubpath.isEmpty {
                        Button {
                            let parent = (currentSubpath as NSString).deletingLastPathComponent
                            let target = (parent == "." || parent == "/") ? "" : parent
                            Task { await scene.browseWorkspaceFiles(subpath: target) }
                        } label: {
                            Label("返回上级（/\(currentSubpath)）", systemImage: "arrow.turn.up.left")
                                .font(.subheadline)
                                .foregroundStyle(palette.accent)
                        }
                    }

                    // 有缓存时直接显示列表，刷新只在标题栏转圈；只有还没有任何结果时才占位。
                    if scene.isLoadingFiles && scene.activeFiles.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在读取工作区文件…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if filteredFiles.isEmpty {
                        Text(fileSearchText.isEmpty ? "当前目录暂无文件" : "当前目录没有匹配「\(fileSearchText)」的文件")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredFiles) { file in
                            fileRow(file)
                        }
                    }

                    Button {
                        showFileImporter = true
                    } label: {
                        Label(
                            store.isUploadingFile ? "正在上传文件…" : "上传文件到当前目录",
                            systemImage: "doc.badge.plus"
                        )
                    }
                    .disabled(store.isUploadingFile)
                } header: {
                    HStack {
                        Text("工作区文件（\(filteredFiles.count)）")
                        if scene.isLoadingFiles && !scene.activeFiles.isEmpty {
                            ProgressView().controlSize(.mini)
                                .accessibilityLabel("正在刷新文件列表")
                        }
                        Spacer()
                        Button {
                            Task { await scene.browseWorkspaceFiles(subpath: currentSubpath) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("刷新文件列表")
                    }
                    .textCase(nil)
                }

                Section("阅读与审阅") {
                    if let target = scene.reviewTarget() {
                        NavigationLink { GitChangesView(target: target) } label: {
                            Label("变更", systemImage: "point.3.connected.trianglepath.dotted").frame(minHeight: 44)
                        }
                    }
                    Button("新建目录", systemImage: "folder.badge.plus") {
                        directoryTarget = scene.reviewTarget(path: currentSubpath)
                        newDirectoryName = ""; showNewDirectory = true
                    }.frame(minHeight: 44)
                    if let directoryTarget, let error = store.domainErrors[directoryTarget.id] { Text(error).foregroundStyle(.red) }
                    if let deleteTarget, let error = store.domainErrors[deleteTarget.id] { Text(error).foregroundStyle(.red) }
                    if let error = store.chatError { Text(error).foregroundStyle(.red) }
                }

                Section("会话维护与导出") {
                    SessionInspectorExportRow()
                    Button(role: .destructive) {
                        guard let key = scene.activeSessionKey else { return }
                        resetContextTarget = key
                        showResetContextConfirm = true
                    } label: {
                        Label("重置当前会话上下文", systemImage: "arrow.counterclockwise")
                    }
                }
            }
            .hcGroupedListStyle()
            .navigationTitle("会话详情")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if showsDismissButton {
                    HCSheetClose {
                        scene.inspectorPresented = false
                        dismiss()
                    }
                }
            }
            .onAppear { HCInteractionTiming.endAfterFirstFrame(.inspectorOpen, scope: scene.timingScope) }
            .task(id: scene.activeSessionKey) { await scene.browseWorkspaceFiles(subpath: currentSubpath) }
            // 筛选只作用于当前目录：换目录后清空，免得旧关键字把新目录筛空。
            .onChange(of: currentSubpath) { _, _ in fileSearchText = "" }
            .sheet(item: $previewTarget) { WorkspaceFilePreview(target: $0) }
            .alert("新建目录", isPresented: $showNewDirectory) {
                TextField("目录名", text: $newDirectoryName)
                Button("创建") {
                    guard let directoryTarget else { return }
                    let name = newDirectoryName
                    Task { _ = await store.createReviewDirectory(directoryTarget, name: name) }
                }
                Button("取消", role: .cancel) { }
            }
            .confirmationDialog("删除此文件或目录？", isPresented: $showDeleteFile, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    guard let target = deleteTarget else { return }
                    Task { _ = await store.deleteReviewFile(target) }
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: { Text("将删除 \(deleteTarget?.path ?? "") 及目录中的内容，此操作不可撤销。") }
            .confirmationDialog("清空当前会话上下文？", isPresented: $showResetContextConfirm, titleVisibility: .visible) {
                Button("删除当前会话消息并清空上下文", role: .destructive) {
                    let target = resetContextTarget
                    resetContextTarget = nil
                    if let target {
                        Task { await scene.clearActiveHistory(sessionKey: target) }
                    }
                }
                Button("取消", role: .cancel) { resetContextTarget = nil }
            } message: {
                Text("会删除当前会话消息并清空模型上下文。工作区文件和持久记忆会保留。")
            }
            .sheet(isPresented: $showModelPicker) {
                ModelPickerSheet()
                    .presentationDetents([.fraction(0.82), .large])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(32)
                    .presentationBackground(.ultraThinMaterial)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                guard case let .success(urls) = result, let fileURL = urls.first else { return }
                let refreshDir = currentSubpath
                let targetSessionKey = scene.activeSessionKey
                let scope = store.taskScope
                store.taskScope.spawn {
                    let granted = fileURL.startAccessingSecurityScopedResource()
                    defer { if granted { fileURL.stopAccessingSecurityScopedResource() } }
                    guard scope.isActive, scene.activeSessionKey == targetSessionKey else { return }
                    do {
                        let data = try Data(contentsOf: fileURL)
                        let mimeType = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                        await scene.uploadFileToActiveWorkspace(
                            fileName: fileURL.lastPathComponent,
                            data: data,
                            mimeType: mimeType,
                            subpath: refreshDir,
                            sessionKey: targetSessionKey
                        )
                        guard scope.isActive, scene.activeSessionKey == targetSessionKey else { return }
                        await scene.browseWorkspaceFiles(subpath: refreshDir)
                    } catch {
                        guard scope.isActive else { return }
                        store.chatError = "读取上传文件失败：\(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func fileRow(_ file: WorkspaceFileEntry) -> some View {
        Button {
            if file.isDirectory {
                Task { await scene.browseWorkspaceFiles(subpath: file.path) }
            } else {
                previewTarget = scene.reviewTarget(path: file.path)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: file.isDirectory ? "folder.fill" : "doc.text")
                    .foregroundStyle(file.isDirectory ? palette.accent : palette.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .font(.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let size = file.size, !file.isDirectory {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                    }
                }
                Spacer()
                if file.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                } else {
                    Image(systemName: "eye")
                        .font(.caption2)
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !file.isDirectory {
                Button {
                    scene.insertFileReferenceToComposer(file.path)
                } label: {
                    Label("引用到对话", systemImage: "at")
                }
                .tint(palette.accent)
            }
        }
        .frame(minHeight: 44)
        .accessibilityLabel(file.isDirectory ? "打开目录 \(file.name)" : "预览文件 \(file.name)")
        .contextMenu {
            Button("删除", systemImage: "trash", role: .destructive) {
                deleteTarget = scene.reviewTarget(path: file.path)
                showDeleteFile = true
            }
            if !file.isDirectory {
                Button {
                    scene.insertFileReferenceToComposer(file.path)
                } label: {
                    Label("插入 @\"\(file.path)\" 到输入框", systemImage: "at")
                }
            }
            Button {
                HCClipboard.copy(file.path)
                store.showToast("已复制路径 \(file.path)")
            } label: {
                Label("复制路径", systemImage: "doc.on.doc")
            }
        }
    }

    private func inspectorEffortBinding(for selection: SessionModelSelectionState) -> Binding<String> {
        let fallback = selection.availableEfforts.first ?? "medium"
        return Binding<String>(
            get: { selection.effectiveEffort ?? fallback },
            set: { next in Task { await scene.selectEffort(next) } }
        )
    }

    private var usagePercentText: String {
        guard let pct = scene.activeContextUsage?.percentage else { return "—" }
        return String(format: "%.1f%%", pct)
    }
}

/// Name-only filtering for the inspector's file list. Matching the path made
/// every entry of a subdirectory match its own directory name.
enum InspectorFileFilter {
    static func apply(_ query: String, to files: [WorkspaceFileEntry]) -> [WorkspaceFileEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return files }
        return files.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }
}
