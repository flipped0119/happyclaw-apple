import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Claude / ChatGPT Projects-inspired Workspace File & Working Directory Workbench.
/// Combines recursive directory browsing, breadcrumbs, text/code syntax preview + inline editing,
/// image preview, upload, mkdir, delete, one-tap `@"path"` chat mention, host Finder open,
/// and read-only Git Diff review in a single minimalist sheet.
struct WorkspaceFilesBrowserSheet: View {
    enum PanelTab: String, CaseIterable, Identifiable {
        case files = "文件"
        case gitDiff = "Git 变更"
        var id: String { rawValue }
    }

    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    let workspace: WorkspaceGroup
    let sessionId: String?

    @State private var selectedTab: PanelTab = .files
    @State private var currentSubpath: String = ""
    @State private var entries: [WorkspaceFileEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchText = ""

    @State private var previewTarget: WorkspaceFileEntry?
    @State private var pendingDeleteTarget: WorkspaceFileEntry?
    @State private var showCreateFolderAlert = false
    @State private var newFolderName = ""
    @State private var showFileImporter = false
    @State private var isUploading = false

    private var isHostWorkspace: Bool {
        workspace.executionMode != "container"
    }

    private var isReadOnly: Bool {
        workspace.readOnly == true
    }

    private var workingDirectoryDisplay: String {
        if let cwd = workspace.customCwd, !cwd.isEmpty {
            return cwd
        }
        return "工作区目录 · \(workspace.folder)"
    }

    private var breadcrumbSegments: [(title: String, path: String)] {
        var result: [(String, String)] = [("根目录", "")]
        let parts = currentSubpath.split(separator: "/").map(String.init)
        var acc = ""
        for part in parts {
            acc = acc.isEmpty ? part : "\(acc)/\(part)"
            result.append((part, acc))
        }
        return result
    }

    private var filteredEntries: [WorkspaceFileEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        guard !q.isEmpty else { return base }
        return base.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Minimalist segmented switcher (Claude Projects style)
                Picker("视图", selection: $selectedTab) {
                    ForEach(PanelTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)

                // Working directory header strip
                workingDirectoryHeader

                Divider().overlay(palette.border.opacity(0.45))

                if selectedTab == .gitDiff {
                    List {
                        WorkspaceGitReviewSection(
                            targetWorkspaceJid: workspace.jid,
                            targetSessionId: sessionId
                        )
                    }
                    .hcGroupedListStyle()
                } else {
                    filesContentView
                        .searchable(text: $searchText, prompt: "筛选当前目录文件")
                }
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(workspace.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
                if selectedTab == .files && !isReadOnly {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            showFileImporter = true
                        } label: {
                            if isUploading {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.up.doc")
                            }
                        }
                        .disabled(isUploading)
                        .accessibilityLabel("上传文件到当前目录")

                        Button {
                            newFolderName = ""
                            showCreateFolderAlert = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .accessibilityLabel("新建文件夹")
                    }
                }
            }
            .task(id: "\(workspace.jid)#\(sessionId ?? "")#\(currentSubpath)") {
                searchText = ""
                await loadDirectory()
            }
            .sheet(item: $previewTarget) { file in
                WorkspaceFileDetailSheet(
                    workspace: workspace,
                    sessionId: sessionId,
                    entry: file,
                    isReadOnly: isReadOnly,
                    onMention: { path in
                        store.insertFilePathMention(path)
                        previewTarget = nil
                        dismiss()
                    }
                )
            }
            .alert("新建文件夹", isPresented: $showCreateFolderAlert) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    Task {
                        let res = await store.createWorkspaceSubdirectory(
                            workspaceJid: workspace.jid,
                            sessionId: sessionId,
                            parentPath: currentSubpath,
                            name: name
                        )
                        if case .failure(let err) = res {
                            errorMessage = err.localizedDescription
                        } else {
                            await loadDirectory()
                        }
                    }
                }
            } message: {
                Text(currentSubpath.isEmpty ? "将在工作区根目录创建" : "将在 \(currentSubpath) 下创建")
            }
            .confirmationDialog(
                "删除「\(pendingDeleteTarget?.name ?? "")」？",
                isPresented: Binding(
                    get: { pendingDeleteTarget != nil },
                    set: { if !$0 { pendingDeleteTarget = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    if let target = pendingDeleteTarget {
                        pendingDeleteTarget = nil
                        Task {
                            let res = await store.deleteWorkspaceFileEntry(
                                workspaceJid: workspace.jid,
                                sessionId: sessionId,
                                relativePath: target.path
                            )
                            if case .failure(let err) = res {
                                errorMessage = err.localizedDescription
                            } else {
                                await loadDirectory()
                            }
                        }
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteTarget = nil }
            } message: {
                Text("删除工作区文件后不可撤销。")
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let url = urls.first else { return }
                Task { await handleImportedFile(url) }
            }
        }
        .presentationDetents([.large])
        .hcAdaptiveSheetFrame(minWidth: 520, idealWidth: 640, minHeight: 520, idealHeight: 680)
    }

    private var workingDirectoryHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: isHostWorkspace ? "folder.fill" : "shippingbox")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)

            VStack(alignment: .leading, spacing: 1) {
                Text(workingDirectoryDisplay)
                    .font(.caption.monospaced())
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(isHostWorkspace ? "Host 宿主机" : "Container 容器") · \(workspace.workMode == "multi" ? "多任务" : "单任务")")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
            }

            Spacer(minLength: 4)

            if let cwd = workspace.customCwd, !cwd.isEmpty {
                Button {
                    #if os(iOS)
                    UIPasteboard.general.string = cwd
                    #elseif os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cwd, forType: .string)
                    #endif
                    HCHaptics.success()
                    store.showToast("已复制工作目录路径")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制工作目录路径")
            }

            if isHostWorkspace && !isReadOnly {
                Button {
                    HCHaptics.light()
                    Task {
                        await store.openWorkspaceDirectoryOnHost(
                            workspaceJid: workspace.jid,
                            sessionId: sessionId,
                            subpath: currentSubpath
                        )
                    }
                } label: {
                    Label("在宿主机打开", systemImage: "arrow.up.forward.app")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(palette.accentSoft))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var filesContentView: some View {
        VStack(spacing: 0) {
            // Breadcrumb bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(breadcrumbSegments.enumerated()), id: \.offset) { idx, seg in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.textMuted)
                        }
                        Button {
                            HCHaptics.selection()
                            currentSubpath = seg.path
                        } label: {
                            Text(seg.title)
                                .font(.caption.weight(idx == breadcrumbSegments.count - 1 ? .semibold : .regular))
                                .foregroundStyle(idx == breadcrumbSegments.count - 1 ? palette.textPrimary : palette.textSecondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule()
                                        .fill(idx == breadcrumbSegments.count - 1 ? palette.surface : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }

            Divider().overlay(palette.border.opacity(0.35))

            if isLoading && entries.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取目录…")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, entries.isEmpty {
                ContentUnavailableView {
                    Label("无法读取工作区文件", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") {
                        Task { await loadDirectory() }
                    }
                }
            } else if filteredEntries.isEmpty {
                ContentUnavailableView {
                    Label(searchText.isEmpty ? "当前目录为空" : "没有匹配的文件", systemImage: "folder")
                } description: {
                    Text(searchText.isEmpty ? "可点击右上角上传文件或新建文件夹。" : "换个关键词或清除筛选查看目录。")
                } actions: {
                    if !searchText.isEmpty {
                        Button("清除筛选") {
                            searchText = ""
                        }
                    }
                }
            } else {
                List {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(palette.danger)
                    }
                    ForEach(filteredEntries) { entry in
                        fileRow(entry)
                    }
                }
                .hcGroupedListStyle()
                .refreshable {
                    await loadDirectory()
                }
            }
        }
    }

    private func fileRow(_ entry: WorkspaceFileEntry) -> some View {
        HStack(spacing: 11) {
            Image(systemName: iconName(for: entry))
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(entry.isDirectory ? palette.accent : palette.textSecondary)
                .frame(width: 24)

            Button {
                HCHaptics.light()
                if entry.isDirectory {
                    currentSubpath = entry.path
                } else {
                    previewTarget = entry
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if !entry.isDirectory, let size = entry.size {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textMuted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                HCHaptics.selection()
                store.insertFilePathMention(entry.path)
                dismiss()
            } label: {
                Text("@")
                    .font(.caption.weight(.semibold).monospaced())
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(palette.surface))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("在对话中引用 \(entry.name)")

            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                HCHaptics.selection()
                store.insertFilePathMention(entry.path)
                dismiss()
            } label: {
                Label("引用 @", systemImage: "at")
            }
            .tint(palette.accent)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isReadOnly {
                Button(role: .destructive) {
                    pendingDeleteTarget = entry
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    private func loadDirectory() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        if store.isDemoMode {
            entries = currentSubpath.isEmpty
                ? [
                    WorkspaceFileEntry(name: "Sources", path: "Sources", type: "directory"),
                    WorkspaceFileEntry(name: "README.md", path: "README.md", type: "file", size: 2_048),
                    WorkspaceFileEntry(name: "CLAUDE.md", path: "CLAUDE.md", type: "file", size: 4_820),
                ]
                : [
                    WorkspaceFileEntry(name: "ChatFeatureView.swift", path: "\(currentSubpath)/ChatFeatureView.swift", type: "file", size: 18_420),
                ]
            return
        }

        let res = await store.fetchWorkspaceFilesList(
            workspaceJid: workspace.jid,
            sessionId: sessionId,
            subpath: currentSubpath
        )
        guard !Task.isCancelled else { return }
        switch res {
        case .success(let list):
            entries = list
        case .failure(let err):
            if err is CancellationError || (err as? URLError)?.code == .cancelled {
                return
            }
            errorMessage = err.localizedDescription
        }
    }

    nonisolated private static let maxUploadBytes = 50 * 1024 * 1024

    private func handleImportedFile(_ url: URL) async {
        isUploading = true
        defer { isUploading = false }
        let filename = url.lastPathComponent
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        do {
            let data: Data = try await Task.detached(priority: .userInitiated) {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
                   let size = values.fileSize,
                   size > Self.maxUploadBytes {
                    throw HappyClawAPIError.serverError(
                        status: 413,
                        message: "文件超过 50 MB 上限，请压缩后再上传",
                        code: "FILE_TOO_LARGE"
                    )
                }
                let raw = try Data(contentsOf: url)
                if raw.count > Self.maxUploadBytes {
                    throw HappyClawAPIError.serverError(
                        status: 413,
                        message: "文件超过 50 MB 上限，请压缩后再上传",
                        code: "FILE_TOO_LARGE"
                    )
                }
                return raw
            }.value
            let res = await store.uploadWorkspaceFileToDirectory(
                workspaceJid: workspace.jid,
                sessionId: sessionId,
                subpath: currentSubpath,
                filename: filename,
                mimeType: mime,
                data: data
            )
            if case .failure(let err) = res {
                errorMessage = err.localizedDescription
            } else {
                await loadDirectory()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func iconName(for entry: WorkspaceFileEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift", "ts", "tsx", "js", "jsx", "py", "rs", "go", "sh", "zsh", "c", "cpp", "h", "java":
            return "chevron.left.forwardslash.chevron.right"
        case "md", "txt", "log":
            return "doc.text"
        case "json", "yaml", "yml", "toml":
            return "curlybraces"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg":
            return "photo"
        case "pdf":
            return "doc.richtext"
        default:
            return "doc"
        }
    }
}

// MARK: - Workspace File Preview & Inline Editor Sheet

private struct WorkspaceFileDetailSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    let workspace: WorkspaceGroup
    let sessionId: String?
    let entry: WorkspaceFileEntry
    let isReadOnly: Bool
    let onMention: (String) -> Void

    @State private var isLoading = true
    @State private var textContent: String = ""
    @State private var draftContent: String = ""
    @State private var isEditing = false
    @State private var isSaving = false
    @State private var imageData: Data?
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var showDiscardConfirm = false

    private var hasUnsavedChanges: Bool {
        isEditing && draftContent != textContent
    }

    private var fileExtension: String {
        (entry.name as NSString).pathExtension.lowercased()
    }

    private var isImageFile: Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "bmp", "heic"].contains(fileExtension)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取 \(entry.name)…")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    ContentUnavailableView("无法预览该文件", systemImage: "doc.questionmark", description: Text(loadError))
                } else if let imageData {
                    imagePreview(data: imageData)
                } else if isEditing {
                    VStack(spacing: 0) {
                        if let saveError {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                Text("保存失败：\(saveError)")
                                    .font(.caption)
                                    .lineLimit(2)
                                Spacer()
                                Button("重试") {
                                    Task { await saveChanges() }
                                }
                                .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(palette.danger)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(palette.danger.opacity(0.12))
                        }
                        TextEditor(text: $draftContent)
                            .font(palette.codeFont)
                            .scrollContentBackground(.hidden)
                            .padding(12)
                            .background(palette.codeBackground)
                    }
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(HCSyntaxHighlighter.highlight(textContent, language: fileExtension, isDark: palette.isDark))
                            .font(palette.codeFont)
                            .foregroundStyle(palette.textPrimary)
                            .textSelection(.enabled)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .background(palette.codeBackground)
                }
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(entry.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .interactiveDismissDisabled(hasUnsavedChanges)
            .toolbar {
                HCSheetClose {
                    if hasUnsavedChanges {
                        showDiscardConfirm = true
                    } else {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        onMention(entry.path)
                    } label: {
                        Label("引用", systemImage: "at")
                    }
                    .accessibilityLabel("在对话中引用此文件")

                    if !isLoading && loadError == nil && imageData == nil && !isReadOnly {
                        if isEditing {
                            Button {
                                Task { await saveChanges() }
                            } label: {
                                if isSaving {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("保存").fontWeight(.semibold)
                                }
                            }
                            .disabled(isSaving || draftContent == textContent)
                        } else {
                            Button {
                                saveError = nil
                                draftContent = textContent
                                isEditing = true
                            } label: {
                                Text("编辑")
                            }
                        }
                    }
                }
            }
            .confirmationDialog(
                "放弃未保存的修改？",
                isPresented: $showDiscardConfirm,
                titleVisibility: .visible
            ) {
                Button("放弃修改并关闭", role: .destructive) {
                    dismiss()
                }
                Button("继续编辑", role: .cancel) {}
            } message: {
                Text("你对 \(entry.name) 所做的修改尚未保存。")
            }
            .task {
                await loadFile()
            }
        }
        .presentationDetents([.large])
        .hcAdaptiveSheetFrame(minWidth: 560, idealWidth: 700, minHeight: 500, idealHeight: 660)
    }

    @ViewBuilder
    private func imagePreview(data: Data) -> some View {
        #if os(iOS)
        if let img = UIImage(data: data) {
            ScrollView([.vertical, .horizontal]) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
            }
        } else {
            ContentUnavailableView("无法解析图片", systemImage: "photo")
        }
        #elseif os(macOS)
        if let img = NSImage(data: data) {
            ScrollView([.vertical, .horizontal]) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
            }
        } else {
            ContentUnavailableView("无法解析图片", systemImage: "photo")
        }
        #endif
    }

    private func loadFile() async {
        isLoading = true
        loadError = nil
        saveError = nil
        defer { isLoading = false }

        if store.isDemoMode {
            textContent = "# \(entry.name)\n\nDemo preview for `\(entry.path)`."
            return
        }

        if isImageFile {
            let res = await store.fetchWorkspaceFilePreviewData(
                workspaceJid: workspace.jid,
                sessionId: sessionId,
                relativePath: entry.path
            )
            switch res {
            case .success(let payload):
                imageData = payload.data
            case .failure(let err):
                loadError = err.localizedDescription
            }
        } else {
            let res = await store.fetchWorkspaceFileContent(
                workspaceJid: workspace.jid,
                sessionId: sessionId,
                relativePath: entry.path
            )
            switch res {
            case .success(let payload):
                textContent = payload.content
            case .failure(let err):
                loadError = err.localizedDescription
            }
        }
    }

    private func saveChanges() async {
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        if store.isDemoMode {
            textContent = draftContent
            isEditing = false
            store.showToast("已保存 \(entry.name)")
            return
        }
        let res = await store.saveWorkspaceFileContent(
            workspaceJid: workspace.jid,
            sessionId: sessionId,
            relativePath: entry.path,
            content: draftContent
        )
        switch res {
        case .success:
            textContent = draftContent
            saveError = nil
            isEditing = false
        case .failure(let err):
            // Keep editor and `draftContent` alive so user edits are never lost and can be retried.
            saveError = err.localizedDescription
        }
    }
}
