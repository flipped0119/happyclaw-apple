import SwiftUI
import HappyClawChatUI
import PDFKit
import QuickLook
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawKit
import HappyClawDesignSystem
import HappyClawSession
import HappyClawFeatureSupport
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct WorkspaceFilePreview: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let target: WorkspaceReviewTarget
    var onFileMutated: (@MainActor (String) -> Void)? = nil
    @State private var loadedTargetID: String?
    @State private var loadRequest = UUID()
    @State private var text: String?
    @State private var draft = ""
    @State private var localURL: URL?
    @State private var downloadedFileSize: Int?
    @State private var previewBitmap: ChatBitmap?
    @State private var parsedCSV: ParsedTabularData?
    @State private var formattedJSON: FormattedJSONResult?
    @State private var showRawSource = false
    @State private var quickLookURL: URL?
    @State private var exportFile: HCExportableFile?
    @State private var isExporting = false
    @State private var editing = false
    @State private var loading = false
    @State private var confirmDelete = false
    @State private var confirmReload = false
    @State private var confirmDiscard = false
    @State private var closeAfterDiscard = false
    @State private var localError: String?
    private var kind: WorkspaceFileKind { .classify(target.classificationPath) }
    private var dirty: Bool { editing && draft != text }
    private var busy: Bool { loading || store.workflowBusyKeys.contains(target.id) }
    private var modeTitles: (primary: String, raw: String)? { WorkspaceFilePreviewLogic.previewModeTitles(for: kind) }
    private var modeSummary: String? {
        if kind == .csv, let parsedCSV, !parsedCSV.headers.isEmpty {
            return "\(parsedCSV.totalRowCount) 行 · \(parsedCSV.totalColumnCount) 列"
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                let error = localError ?? store.domainErrors[target.id]
                // With nothing loaded the error is shown in the placeholder below, once.
                if let error, text != nil || localURL != nil || editing {
                    Text(error).foregroundStyle(palette.danger).padding(.horizontal).textSelection(.enabled)
                }
                if loading { ProgressView("正在加载…").frame(maxWidth: .infinity) }
                if editing {
                    TextEditor(text: $draft).font(.system(.body, design: .monospaced)).padding(8)
                    Text("保存前会检查远端内容；服务器暂不支持原子版本校验。")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                } else if let text {
                    if let modeTitles {
                        WorkspaceStructuredModeBar(titles: modeTitles, showRawSource: $showRawSource, summary: modeSummary)
                    }
                    structuredTextBody(text)
                } else if let localURL {
                    if kind == .pdf { PDFFileView(url: localURL) }
                    else if kind == .image { imagePreview(localURL) }
                    else {
                        WorkspaceQuickLookCardView(
                            title: target.title,
                            classificationPath: target.classificationPath,
                            kind: kind,
                            fileSize: downloadedFileSize,
                            busy: busy,
                            onQuickLook: { presentQuickLook(localURL) },
                            onSave: { presentSave(localURL) }
                        )
                    }
                } else if !loading {
                    ContentUnavailableView("未能读取文件", systemImage: "doc.questionmark", description: Text(error ?? "请重新加载，或下载后分享。"))
                }
                WorkspaceFileBottomBar(
                    localURL: localURL,
                    busy: busy,
                    onDownload: { Task { await download() } },
                    onQuickLook: { url in presentQuickLook(url) },
                    onSave: { url in presentSave(url) }
                )
            }
            .navigationTitle(target.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose(id: "workspace-file-preview-close", disabled: busy, doneOnMac: !editing) {
                    if dirty {
                        closeAfterDiscard = true
                        confirmDiscard = true
                    } else {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if editing {
                        Button("保存") { Task { await save() } }.disabled(busy || !dirty)
                        Button("取消编辑") { if dirty { closeAfterDiscard = false; confirmDiscard = true } else { editing = false } }.disabled(busy)
                    }
                    Menu {
                        Button("重新加载", systemImage: "arrow.clockwise") {
                            if dirty { confirmReload = true } else { Task { await load() } }
                        }
                        if target.attachmentRef == nil {
                            if text != nil, WorkspaceFileKind.isEditable(target.path) {
                                Button("编辑文本", systemImage: "pencil") { draft = text ?? ""; editing = true }.disabled(editing)
                            }
                            Button("引用到对话", systemImage: "at") { scene.insertFileReferenceToComposer(target.path) }
                            Button("删除文件", systemImage: "trash", role: .destructive) { confirmDelete = true }
                        }
                    } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("文件操作").disabled(busy)
                }
            }
            .task(id: target.id) { await load() }
            .onChange(of: store.loginGeneration) { _, _ in
                text = nil
                draft = ""
                localURL = nil
                quickLookURL = nil
                exportFile = nil
                isExporting = false
                dismiss()
            }
            .onChange(of: store.currentUser?.id) { _, _ in
                guard !store.reviewIsCurrent(target) else { return }
                text = nil
                draft = ""
                localURL = nil
                quickLookURL = nil
                exportFile = nil
                isExporting = false
                dismiss()
            }
            .quickLookPreview($quickLookURL)
            .fileExporter(
                isPresented: $isExporting,
                item: exportFile,
                contentTypes: [.data],
                defaultFilename: HCTransferableFilename.sanitize(exportFile?.filename, fallback: "file")
            ) { result in
                if case .failure(let error) = result, !HCFileExportError.isUserCancellation(error) {
                    store.showToast("保存文件失败")
                }
            }
            .interactiveDismissDisabled(dirty || busy)
            .confirmationDialog("删除文件？", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    Task {
                        if await store.deleteReviewFile(target), store.reviewIsCurrent(target) {
                            onFileMutated?(target.id)
                            dismiss()
                        }
                    }
                }
            } message: { Text("\(target.path) 将从工作区删除，此操作不可撤销。") }
            .confirmationDialog("丢弃草稿并重新加载？", isPresented: $confirmReload, titleVisibility: .visible) {
                Button("丢弃并加载", role: .destructive) { Task { await load() } }
            }
            .confirmationDialog("丢弃未保存的修改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("丢弃修改", role: .destructive) { editing = false; draft = text ?? ""; if closeAfterDiscard { dismiss() } }
            }
        }
        .hcLargeContentSheetSizing()
        .hcAdaptiveSheetFrame(minWidth: 520, idealWidth: 720, minHeight: 520, idealHeight: 680)
    }

    @ViewBuilder
    private func structuredTextBody(_ text: String) -> some View {
        switch kind {
        case .markdown:
            if showRawSource {
                WorkspaceChunkedCodePreviewView(code: text, language: "markdown")
            } else {
                let sessionKey = target.sessionId.map { SessionAddress.runtimeJid(workspaceJid: target.workspaceJid, sessionId: $0) } ?? target.workspaceJid
                let baseDir = (target.path as NSString).deletingLastPathComponent
                WorkspaceChunkedMarkdownPreviewView(
                    content: text,
                    browserURL: store.reviewBrowserURL,
                    sessionKey: sessionKey,
                    baseDirectory: baseDir.isEmpty || baseDir == "." ? nil : baseDir
                )
            }
        case .mermaid:
            if showRawSource {
                WorkspaceChunkedCodePreviewView(code: text, language: "mermaid")
            } else {
                WorkspaceMermaidPreviewView(source: text, title: target.title)
            }
        case .csv:
            if !showRawSource, let parsedCSV, !parsedCSV.headers.isEmpty {
                WorkspaceCSVTableView(data: parsedCSV)
            } else {
                WorkspaceChunkedCodePreviewView(code: text, language: (target.classificationPath as NSString).pathExtension)
            }
        case .json:
            VStack(alignment: .leading, spacing: 6) {
                if !showRawSource, let formattedJSON, !formattedJSON.isValid {
                    Label("JSON 语法有误，已按原样显示", systemImage: "exclamationmark.triangle")
                        .hcFont(.caption)
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal)
                }
                let display = (!showRawSource ? formattedJSON?.prettyText : nil) ?? text
                WorkspaceChunkedCodePreviewView(code: display, language: "json")
            }
        default:
            WorkspaceChunkedCodePreviewView(code: text, language: (target.classificationPath as NSString).pathExtension)
        }
    }

    @ViewBuilder private func imagePreview(_ url: URL) -> some View {
        if let previewBitmap {
            HCZoomableLightboxImage(bitmap: previewBitmap)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if loading {
            ProgressView("正在解码图片…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text("图片无法解码，请下载后分享").padding()
        }
    }

    private func load() async {
        if loadedTargetID != target.id {
            loadedTargetID = target.id
            text = nil
            draft = ""
            localURL = nil
            downloadedFileSize = nil
            previewBitmap = nil
            parsedCSV = nil
            formattedJSON = nil
            showRawSource = false
            quickLookURL = nil
            editing = false
        }
        let request = UUID(); loadRequest = request
        loading = true; localError = nil
        defer { if loadRequest == request { loading = false } }
        if kind.isTextBased {
            let value = await store.accountSession?.readReviewText(target)
            guard loadRequest == request, loadedTargetID == target.id, store.reviewIsCurrent(target), !Task.isCancelled else { return }
            if let value {
                let (csv, json) = await computeStructuredPreview(for: value)
                guard loadRequest == request, loadedTargetID == target.id, store.reviewIsCurrent(target), !Task.isCancelled else { return }
                parsedCSV = csv
                formattedJSON = json
                text = value; draft = value; editing = false
                // Invalidate any previously downloaded copy so Save/Share/QuickLook reflect reloaded text.
                localURL = nil
                downloadedFileSize = nil
                quickLookURL = nil
            }
        } else {
            await download(existingRequest: request)
        }
    }

    private func computeStructuredPreview(for content: String) async -> (ParsedTabularData?, FormattedJSONResult?) {
        let fileKind = kind
        let classifyPath = target.classificationPath
        if fileKind == .csv {
            let parsed = await OffMainWork.run(priority: .userInitiated) {
                WorkspaceFilePreviewLogic.parseTabular(content, delimiter: WorkspaceFilePreviewLogic.csvDelimiter(for: classifyPath))
            }
            return (parsed, nil)
        } else if fileKind == .json {
            let formatted = await OffMainWork.run(priority: .userInitiated) {
                WorkspaceFilePreviewLogic.formatJSON(content)
            }
            return (nil, formatted)
        }
        return (nil, nil)
    }

    private func download(existingRequest: UUID? = nil) async {
        let request = existingRequest ?? UUID()
        if existingRequest == nil { loadRequest = request }
        loading = true
        defer { if loadRequest == request { loading = false } }
        let url = await store.accountSession?.downloadReviewFile(target)
        guard loadRequest == request, loadedTargetID == target.id, store.reviewIsCurrent(target), !Task.isCancelled, let url else { return }
        let fileBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        if kind == .image {
            let value = await OffMainWork.run(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: url) else { return nil as ChatBitmap? }
                return ChatImageCodec.bitmap(from: data, cacheKey: url.path)
            }
            guard loadRequest == request, loadedTargetID == target.id, store.reviewIsCurrent(target), !Task.isCancelled else { return }
            previewBitmap = value
        }
        downloadedFileSize = fileBytes
        localURL = url
    }

    private func presentQuickLook(_ url: URL) {
        if quickLookURL == url {
            quickLookURL = nil
            Task { @MainActor in
                await Task.yield()
                guard store.reviewIsCurrent(target), localURL == url else { return }
                quickLookURL = url
            }
        } else {
            quickLookURL = url
        }
    }

    private func presentSave(_ url: URL) {
        exportFile = HCExportableFile(url: url, filename: target.downloadFileName)
        isExporting = true
    }

    private func save() async {
        guard let text else { return }
        let submitted = draft
        let request = UUID(); loadRequest = request
        loading = true
        defer { if loadRequest == request { loading = false } }
        if await store.saveReviewText(target, original: text, draft: submitted), store.reviewIsCurrent(target) {
            // Invalidate cached download immediately after remote write succeeds, even if preview closes mid-recompute.
            localURL = nil
            downloadedFileSize = nil
            quickLookURL = nil
            onFileMutated?(target.id)
            let (csv, json) = await computeStructuredPreview(for: submitted)
            guard loadRequest == request, loadedTargetID == target.id, store.reviewIsCurrent(target), !Task.isCancelled else { return }
            parsedCSV = csv
            formattedJSON = json
            self.text = submitted
            if draft == submitted { editing = false }
        }
    }
}

struct NumberedCodeView: View {
    let code: String
    let language: String

    var body: some View {
        WorkspaceChunkedCodePreviewView(code: code, language: language)
    }
}

#if os(iOS)
private struct PDFFileView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PDFView { let v = PDFView(); v.autoScales = true; v.document = PDFDocument(url: url); return v }
    func updateUIView(_ view: PDFView, context: Context) { if view.document?.documentURL != url { view.document = PDFDocument(url: url) } }
}
#elseif os(macOS)
private struct PDFFileView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> PDFView { let v = PDFView(); v.autoScales = true; v.document = PDFDocument(url: url); return v }
    func updateNSView(_ view: PDFView, context: Context) { if view.document?.documentURL != url { view.document = PDFDocument(url: url) } }
}
#endif

struct GitChangesView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let target: WorkspaceReviewTarget
    @State private var scope = "working"
    @State private var wraps = true
    @State private var status: GitReviewStatus?
    @State private var loading = false
    @State private var loadRequest = UUID()
    @State private var revision = UUID()
    @State private var scrollViewportHeight: CGFloat = 520
    @State private var diffSelectionController = WorkspacePreviewScrollSelectionController(
        state: .init(defersSelectionDuringScroll: true)
    )
    var body: some View {
        VStack {
            Picker("审阅范围", selection: $scope) {
                Text("工作目录").tag("working"); Text("整个分支").tag("branch")
            }.pickerStyle(.segmented).padding(.horizontal)
            Toggle("自动换行", isOn: $wraps).padding(.horizontal).frame(minHeight: 44)
            if let error = store.domainErrors[target.id] { Text(error).foregroundStyle(palette.danger) }
            if loading { ProgressView("正在加载变更…") }
            if let status {
                if status.state != "ok" {
                    ContentUnavailableView("变更暂不可用", systemImage: "info.circle", description: Text(status.message ?? status.error ?? "请重新加载"))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if let branch = status.branch { Text("分支：\(branch)").font(.caption).padding(.horizontal) }
                            if status.truncated == true { Text("文件列表已截断，共 \(status.total_files ?? 0) 个文件").foregroundStyle(palette.warning).padding() }
                            if status.files?.isEmpty != false { Text("没有变更").padding() }
                            ForEach(status.files ?? []) { file in
                                GitFileDisclosure(
                                    target: target,
                                    file: file,
                                    scope: scope,
                                    wraps: wraps,
                                    maxDiffViewportHeight: scrollViewportHeight * 0.65,
                                    selectionController: diffSelectionController
                                ).id("\(revision)/\(scope)/\(file.path)")
                            }
                        }.padding(.vertical)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if height > 0 { scrollViewportHeight = height }
                    }
                    .onScrollPhaseChange { _, newPhase in
                        diffSelectionController.handleScrollPhase(newPhase)
                    }
                    .onDisappear {
                        diffSelectionController.cancel()
                    }
                }
            }
        }
        .navigationTitle("变更")
        .toolbar {
            Button("刷新变更", systemImage: "arrow.clockwise") { revision = UUID() }.disabled(loading)
        }
        .task(id: "\(scope)/\(revision)") {
            let request = UUID(); loadRequest = request
            loading = true; status = nil
            defer { if loadRequest == request { loading = false } }
            let value = await store.readGitStatus(target, scope: scope)
            guard store.reviewIsCurrent(target), !Task.isCancelled else { return }
            status = value; loading = false
        }
    }
}

private struct GitFileDisclosure: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let target: WorkspaceReviewTarget
    let file: GitReviewFile
    let scope: String
    let wraps: Bool
    let maxDiffViewportHeight: CGFloat
    let selectionController: WorkspacePreviewScrollSelectionController
    @State private var expanded = false
    @State private var diff: GitReviewDiff?
    @State private var parsedDiffChunks: [WorkspaceDiffChunking.DiffChunk] = []
    @State private var parsedDiffLineCount = 0
    @State private var loadRequest = UUID()
    @State private var loading = false
    @State private var error: String?
    @State private var retry = UUID()
    private var diffTarget: WorkspaceReviewTarget {
        WorkspaceReviewTarget(
            generation: target.generation, workspaceJid: target.workspaceJid,
            sessionId: target.sessionId, path: "git:\(scope):\(file.path)", userEpoch: target.userEpoch
        )
    }
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading) {
                if loading { ProgressView("正在加载 Diff…") }
                if let error { Text(error).foregroundStyle(palette.danger); Button("重试") { retry = UUID() }.frame(minHeight: 44) }
                if let diff {
                    if diff.state != "ok" { Text(diff.message ?? diff.error ?? "无法获取 Diff").foregroundStyle(palette.warning) }
                    else if diff.binary == true { Text("二进制文件，无法显示文本差异") }
                    else if (diff.diff ?? "").isEmpty { Text("没有可显示的文本差异") }
                    else {
                        WorkspaceChunkedDiffView(
                            chunks: parsedDiffChunks,
                            totalLineCount: parsedDiffLineCount,
                            wraps: wraps,
                            maxViewportHeight: maxDiffViewportHeight,
                            selectionController: selectionController
                        )
                    }
                    if diff.truncated == true { Text("Diff 已被服务器截断").foregroundStyle(palette.warning) }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(file.path).font(.system(.subheadline, design: .monospaced)).lineLimit(3)
                if let original = file.orig_path { Text("原路径：\(original)").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Text(statusLabel(file.status)).font(.caption)
                    Text("+\(file.additions.map(String.init) ?? "—")").foregroundStyle(palette.success)
                    Text("−\(file.deletions.map(String.init) ?? "—")").foregroundStyle(palette.danger)
                }.font(.caption.monospacedDigit())
            }.frame(minHeight: 44)
        }
        .padding(.horizontal)
        .task(id: "\(expanded)/\(retry)") {
            guard expanded, diff == nil else { return }
            let request = UUID(); loadRequest = request
            loading = true; error = nil
            defer { if loadRequest == request { loading = false } }
            let value = await store.readGitDiff(diffTarget, file: file, scope: scope)
            guard store.reviewIsCurrent(target), !Task.isCancelled else { return }
            let parsed = await OffMainWork.run(priority: .userInitiated) {
                WorkspaceDiffChunking.parseAndChunk(value?.diff ?? "")
            }
            guard store.reviewIsCurrent(target), !Task.isCancelled, loadRequest == request else { return }
            parsedDiffChunks = parsed
            parsedDiffLineCount = parsed.reduce(0) { $0 + $1.lines.count }
            diff = value; error = store.domainErrors[diffTarget.id]
        }
    }
    private func statusLabel(_ value: String) -> String {
        ["modified": "修改", "added": "新增", "deleted": "删除", "renamed": "重命名", "copied": "复制", "type_changed": "类型改变", "untracked": "未跟踪", "conflicted": "有冲突"][value] ?? "变更"
    }
}
