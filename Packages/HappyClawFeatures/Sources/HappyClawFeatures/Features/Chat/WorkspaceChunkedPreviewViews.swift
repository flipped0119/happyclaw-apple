import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawSession

/// Bounded O(1) LRU thread-safe syntax-highlighting cache for 8-line source chunks (PM-493).
///
/// Each 8-line chunk stays well under `LightweightSyntax.maximumSourceBytes`, so even 400 KB files
/// keep syntax coloring while only visible chunks are highlighted lazily.
final class WorkspaceChunkHighlightCache: @unchecked Sendable {
    static let shared = WorkspaceChunkHighlightCache()

    private static let maxCachedTextBytes = 16_384

    private final class Node {
        let key: CacheKey
        let value: AttributedString
        weak var prev: Node?
        var next: Node?

        init(key: CacheKey, value: AttributedString) {
            self.key = key
            self.value = value
        }
    }

    private let lock = NSLock()
    private var nodesByKey: [CacheKey: Node] = [:]
    private var head: Node? // Most recently used
    private var tail: Node? // Least recently used
    private let capacity: Int

    struct CacheKey: Hashable, Sendable {
        let language: String
        let paletteKey: String
        let text: String
    }

    init(capacity: Int = 512) {
        self.capacity = max(32, capacity)
    }

    /// Pre-warms cache entries matching the exact granularity `WorkspaceCodeChunkRow` queries:
    /// per-line for non-ASCII chunks (CJK/emoji) and joined `displayText` for ASCII-only chunks.
    func warm(
        chunk: WorkspaceTextChunking.TextChunk,
        language: String,
        palette: HappyClawPalette
    ) {
        if chunk.hasNonASCII {
            for line in chunk.lines {
                if Task.isCancelled { return }
                _ = highlighted(text: line.isEmpty ? " " : line, language: language, palette: palette)
            }
        } else {
            _ = highlighted(text: chunk.displayText, language: language, palette: palette)
        }
    }

    func highlighted(
        text: String,
        language: String,
        palette: HappyClawPalette
    ) -> AttributedString {
        guard !text.isEmpty else { return AttributedString(" ") }
        guard text.utf8.count <= Self.maxCachedTextBytes else {
            return Self.buildAttributed(text: text, language: language, palette: palette)
        }
        let paletteKey = "\(palette.scheme.rawValue)-\(palette.isDark ? "d" : "l")"
        let key = CacheKey(language: language.lowercased(), paletteKey: paletteKey, text: text)

        lock.lock()
        if let hit = nodesByKey[key] {
            moveToHead(hit)
            let value = hit.value
            lock.unlock()
            return value
        }
        lock.unlock()

        let built = Self.buildAttributed(text: text, language: language, palette: palette)

        lock.lock()
        if let existing = nodesByKey[key] {
            moveToHead(existing)
            let value = existing.value
            lock.unlock()
            return value
        }
        let node = Node(key: key, value: built)
        nodesByKey[key] = node
        insertAtHead(node)
        if nodesByKey.count > capacity, let evicted = tail {
            removeNode(evicted)
            nodesByKey.removeValue(forKey: evicted.key)
        }
        lock.unlock()
        return built
    }

    func contains(text: String, language: String, palette: HappyClawPalette) -> Bool {
        let paletteKey = "\(palette.scheme.rawValue)-\(palette.isDark ? "d" : "l")"
        let key = CacheKey(language: language.lowercased(), paletteKey: paletteKey, text: text)
        lock.lock()
        defer { lock.unlock() }
        return nodesByKey[key] != nil
    }

    func removeAll() {
        lock.lock()
        var current = head
        head = nil
        tail = nil
        while let node = current {
            current = node.next
            node.next = nil
        }
        nodesByKey.removeAll()
        lock.unlock()
    }

    deinit { removeAll() }

    private func insertAtHead(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil { tail = node }
    }

    private func removeNode(_ node: Node) {
        let prev = node.prev
        let next = node.next
        if let prev { prev.next = next } else { head = next }
        if let next { next.prev = prev } else { tail = prev }
        node.prev = nil
        node.next = nil
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        removeNode(node)
        insertAtHead(node)
    }

    private static func buildAttributed(
        text: String,
        language: String,
        palette: HappyClawPalette
    ) -> AttributedString {
        var result = AttributedString()
        for token in LightweightSyntax.tokens(text, language: language) {
            var piece = AttributedString(token.text)
            switch token.kind {
            case .plain: piece.foregroundColor = palette.textPrimary
            case .keyword: piece.foregroundColor = palette.accent
            case .string: piece.foregroundColor = palette.warning
            case .comment: piece.foregroundColor = palette.textMuted
            case .number: piece.foregroundColor = palette.success
            }
            result.append(piece)
        }
        return result
    }
}

/// Manages scroll-phase text-selection deferral (`onScrollPhaseChange` -> disable while moving ->
/// restore 200 ms after `.idle`) without touching small files.
@MainActor
@Observable
final class WorkspacePreviewScrollSelectionController {
    private(set) var state: WorkspacePreviewScrollSelectionPolicy.State
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private let sleepForIdleRestore: @MainActor (Duration) async -> Bool

    init(
        state: WorkspacePreviewScrollSelectionPolicy.State = .init(defersSelectionDuringScroll: false),
        sleepForIdleRestore: @escaping @MainActor (Duration) async -> Bool = { duration in
            do {
                try await Task.sleep(for: duration)
                return true
            } catch {
                return false
            }
        }
    ) {
        self.state = state
        self.sleepForIdleRestore = sleepForIdleRestore
    }

    var selectionEnabled: Bool { state.selectionEnabled }

    func reconfigure(_ next: WorkspacePreviewScrollSelectionPolicy.State) {
        restoreTask?.cancel()
        restoreTask = nil
        state = next
    }

    func handleScrollPhase(_ phase: ScrollPhase) {
        switch phase {
        case .interacting, .decelerating, .animating:
            restoreTask?.cancel()
            restoreTask = nil
            state.handleScrollActivity(.moving)
        case .idle:
            guard let generation = state.handleScrollActivity(.idle) else { return }
            restoreTask?.cancel()
            restoreTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let completed = await self.sleepForIdleRestore(
                    .milliseconds(WorkspacePreviewScrollSelectionPolicy.idleRestoreDelayMilliseconds)
                )
                guard completed, !Task.isCancelled else { return }
                self.state.handleIdleRestoreElapsed(generation: generation)
            }
        case .tracking:
            // Touching to begin long-press selection enters `.tracking` before dragging; wait for
            // actual scroll movement (`.interacting`) before turning selection off.
            break
        }
    }

    func cancel() {
        restoreTask?.cancel()
        restoreTask = nil
        // Reset back to idle with selection enabled so a remounted ScrollView never stays stuck disabled.
        state = WorkspacePreviewScrollSelectionPolicy.State(
            defersSelectionDuringScroll: state.defersSelectionDuringScroll
        )
    }

    func awaitPendingRestore() async {
        await restoreTask?.value
    }
}

/// Chunked, off-main code / log / JSON / plain-text preview backed by 2D `ScrollView` + `LazyVStack`
/// (8 lines per chunk, lazy per-chunk syntax highlighting, and scroll-phase selection deferral).
struct WorkspaceChunkedCodePreviewView: View {
    @Environment(\.hcPalette) private var palette
    @ScaledMetric(relativeTo: .callout) private var gutterDigitWidth: CGFloat = 10
    @ScaledMetric(relativeTo: .callout) private var gutterPadding: CGFloat = 12
    let code: String
    let language: String

    @State private var loadedSource: String?
    @State private var document: WorkspaceTextChunking.Document?
    @State private var selectionController = WorkspacePreviewScrollSelectionController()

    private struct HighlightWarmKey: Equatable {
        let code: String
        let language: String
        let paletteScheme: String
        let isDark: Bool
    }

    private var highlightWarmKey: HighlightWarmKey {
        HighlightWarmKey(
            code: code,
            language: language,
            paletteScheme: palette.scheme.rawValue,
            isDark: palette.isDark
        )
    }

    /// Small files chunk synchronously on first appearance to avoid a 1-frame flash; larger files
    /// chunk off the main thread in `OffMainWork.run`. Matches `loadedSource == code` so toggling
    /// JSON raw/pretty or reloading never displays stale chunks from the prior content.
    private var resolvedDocument: WorkspaceTextChunking.Document? {
        if loadedSource == code, let document { return document }
        if code.utf8.count < WorkspaceTextChunking.asyncChunkingByteThreshold {
            return WorkspaceTextChunking.chunk(code)
        }
        return nil
    }

    var body: some View {
        Group {
            if let doc = resolvedDocument {
                let gutterWidth = CGFloat(max(2, doc.gutterDigits)) * gutterDigitWidth + gutterPadding
                // Direct 2D ScrollView over LazyVStack keeps vertical virtualization intact (never
                // nest LazyVStack inside a horizontal ScrollView inside a vertical ScrollView).
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(doc.chunks) { chunk in
                            WorkspaceCodeChunkRow(
                                chunk: chunk,
                                language: language,
                                palette: palette,
                                gutterWidth: gutterWidth,
                                selectionEnabled: selectionController.selectionEnabled
                            )
                            .equatable()
                        }
                    }
                    .padding()
                }
                .onScrollPhaseChange { _, newPhase in
                    selectionController.handleScrollPhase(newPhase)
                }
            } else {
                ProgressView("正在准备代码预览…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Chunking depends ONLY on `code`, so toggling Dark Mode / theme never destroys the
        // ScrollView or resets the reader's scroll position.
        .task(id: code) {
            let source = code
            let lang = language
            let currentPalette = palette
            if source.utf8.count < WorkspaceTextChunking.asyncChunkingByteThreshold {
                let doc = WorkspaceTextChunking.chunk(source)
                loadedSource = source
                document = doc
                selectionController.reconfigure(
                    WorkspacePreviewScrollSelectionPolicy.State.forText(source, lineCount: doc.totalLines)
                )
                return
            }
            if loadedSource != source {
                document = nil
            }
            let doc = await OffMainWork.run(priority: .userInitiated) {
                let built = WorkspaceTextChunking.chunk(source)
                // Warm syntax highlighting for the first screenful off the main thread using the
                // exact granularity (per-line for non-ASCII, joined for ASCII) queried by rows.
                for chunk in built.chunks.prefix(12) {
                    if Task.isCancelled { break }
                    WorkspaceChunkHighlightCache.shared.warm(
                        chunk: chunk,
                        language: lang,
                        palette: currentPalette
                    )
                }
                return built
            }
            guard !Task.isCancelled, code == source else { return }
            selectionController.reconfigure(
                WorkspacePreviewScrollSelectionPolicy.State.forText(source, lineCount: doc.totalLines)
            )
            loadedSource = source
            document = doc
        }
        // Re-warm syntax cache off-main when theme/language changes without clearing `document`.
        .task(id: highlightWarmKey) {
            guard let doc = document, loadedSource == code else { return }
            let chunksToWarm = Array(doc.chunks.prefix(12))
            let lang = language
            let currentPalette = palette
            await OffMainWork.run(priority: .utility) {
                for chunk in chunksToWarm {
                    if Task.isCancelled { break }
                    WorkspaceChunkHighlightCache.shared.warm(
                        chunk: chunk,
                        language: lang,
                        palette: currentPalette
                    )
                }
            }
        }
        .onDisappear {
            selectionController.cancel()
        }
    }
}

private struct WorkspaceCodeChunkRow: View, Equatable {
    let chunk: WorkspaceTextChunking.TextChunk
    let language: String
    let palette: HappyClawPalette
    let gutterWidth: CGFloat
    let selectionEnabled: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chunk == rhs.chunk
            && lhs.language == rhs.language
            && lhs.palette == rhs.palette
            && lhs.gutterWidth == rhs.gutterWidth
            && lhs.selectionEnabled == rhs.selectionEnabled
    }

    var body: some View {
        if chunk.hasNonASCII {
            // Non-ASCII lines (CJK/emoji) can have taller line boxes than ASCII-only gutter digits;
            // render per-line HStacks inside the 8-line chunk so every line number stays locked 1:1.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(chunk.lines.enumerated()), id: \.offset) { offset, line in
                    let displayLine = line.isEmpty ? " " : line
                    let highlighted = WorkspaceChunkHighlightCache.shared.highlighted(
                        text: displayLine,
                        language: language,
                        palette: palette
                    )
                    HStack(alignment: .top, spacing: 12) {
                        Text(verbatim: String(chunk.startLine + offset))
                            .font(.system(.callout, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.textMuted)
                            .fixedSize(horizontal: true, vertical: true)
                            .frame(minWidth: gutterWidth, alignment: .trailing)
                            .textSelection(.disabled)
                            .accessibilityHidden(true)

                        Text(highlighted)
                            .font(.system(.callout, design: .monospaced))
                            .fixedSize(horizontal: true, vertical: true)
                            .modifier(WorkspaceChunkConditionalSelection(enabled: selectionEnabled))
                    }
                }
            }
        } else {
            let highlighted = WorkspaceChunkHighlightCache.shared.highlighted(
                text: chunk.displayText,
                language: language,
                palette: palette
            )
            HStack(alignment: .top, spacing: 12) {
                Text(verbatim: chunk.gutterText)
                    .font(.system(.callout, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.textMuted)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(minWidth: gutterWidth, alignment: .trailing)
                    .textSelection(.disabled)
                    .accessibilityHidden(true)

                Text(highlighted)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: true)
                    .modifier(WorkspaceChunkConditionalSelection(enabled: selectionEnabled))
            }
        }
    }
}

/// Chunked, off-main Markdown file preview backed by `ScrollView { LazyVStack }` so large Markdown
/// documents never lay out every block on the first frame (PM-493).
struct WorkspaceChunkedMarkdownPreviewView: View {
    let content: String
    let browserURL: URL?
    let sessionKey: String
    let baseDirectory: String?

    @State private var loadedContent: String?
    @State private var chunks: [WorkspaceMarkdownChunking.MarkdownChunk]?
    @State private var selectionController = WorkspacePreviewScrollSelectionController()

    private var resolvedChunks: [WorkspaceMarkdownChunking.MarkdownChunk]? {
        if loadedContent == content, let chunks { return chunks }
        if content.utf8.count < WorkspaceTextChunking.asyncChunkingByteThreshold {
            return WorkspaceMarkdownChunking.chunk(content)
        }
        return nil
    }

    var body: some View {
        Group {
            if let chunks = resolvedChunks {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(chunks) { chunk in
                            WorkspaceMarkdownChunkRow(
                                chunk: chunk,
                                allowSelection: selectionController.selectionEnabled,
                                browserURL: browserURL
                            )
                            .equatable()
                        }
                    }
                    .environment(\.markdownImageSessionKey, sessionKey)
                    .environment(\.markdownImageBaseDirectory, baseDirectory)
                    .padding()
                }
                .onScrollPhaseChange { _, newPhase in
                    selectionController.handleScrollPhase(newPhase)
                }
            } else {
                ProgressView("正在解析文档…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: content) {
            let source = content
            if source.utf8.count < WorkspaceTextChunking.asyncChunkingByteThreshold {
                let parsed = WorkspaceMarkdownChunking.chunk(source)
                loadedContent = source
                chunks = parsed
                selectionController.reconfigure(
                    WorkspacePreviewScrollSelectionPolicy.State.forMarkdown(source, chunkCount: parsed.count)
                )
                return
            }
            if loadedContent != source {
                chunks = nil
            }
            let parsed = await OffMainWork.run(priority: .userInitiated) {
                WorkspaceMarkdownChunking.chunk(source)
            }
            guard !Task.isCancelled, content == source else { return }
            selectionController.reconfigure(
                WorkspacePreviewScrollSelectionPolicy.State.forMarkdown(source, chunkCount: parsed.count)
            )
            loadedContent = source
            chunks = parsed
        }
        .onDisappear {
            selectionController.cancel()
        }
    }
}

struct WorkspaceMarkdownChunkRow: View, Equatable {
    let chunk: WorkspaceMarkdownChunking.MarkdownChunk
    let allowSelection: Bool
    let browserURL: URL?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chunk == rhs.chunk
            && lhs.effectiveSelectionEnabled == rhs.effectiveSelectionEnabled
            && lhs.browserURL == rhs.browserURL
    }

    /// Only stateless, link-free leaf prose blocks toggle `.textSelection` during scroll; stateful,
    /// nested-container, or link-bearing blocks (`.codeBlock`, `.image`, `.imageGallery`, `.math`,
    /// `.table`, `.blockquote`, or prose mounting `HCLinkPressModifier`) keep fixed structural
    /// identity so scrolling never resets images, table scroll, LaTeX toggles, or link gesture views.
    nonisolated static func supportsScrollSelectionDeferral(for content: WorkspaceMarkdownChunking.MarkdownChunk.Content) -> Bool {
        switch content {
        case .imageGallery:
            return false
        case .block(let block):
            switch block {
            case .codeBlock, .image, .math, .table, .blockquote, .alert, .details:
                return false
            case .divider:
                return true
            case let .heading(_, _, text),
                 let .bullet(_, text),
                 let .task(_, _, text),
                 let .numbered(_, _, text),
                 let .paragraph(_, text):
                return !containsPotentialLink(text)
            }
        }
    }

    private nonisolated static func containsPotentialLink(_ text: String) -> Bool {
        if text.contains("](") { return true }
        let lower = text.lowercased()
        if lower.contains("http://")
            || lower.contains("https://")
            || lower.contains("www.")
            || lower.contains("<http")
            || lower.contains("mailto:")
            || lower.contains("tel:")
            || lower.contains("sms:") {
            return true
        }
        // GFM angle-bracket email autolink (`<user@example.com>`).
        if let open = lower.firstIndex(of: "<"),
           let at = lower[open...].firstIndex(of: "@"),
           lower[at...].firstIndex(of: ">") != nil {
            return true
        }
        return false
    }

    private nonisolated var effectiveSelectionEnabled: Bool {
        Self.supportsScrollSelectionDeferral(for: chunk.content) ? allowSelection : true
    }

    var body: some View {
        HStack(spacing: 0) {
            switch chunk.content {
            case .imageGallery(let imageBlocks):
                MarkdownImageGalleryView(blocks: imageBlocks)
                    .equatable()
            case .block(let block):
                if Self.supportsScrollSelectionDeferral(for: chunk.content) {
                    MarkdownBlockView(
                        block: block,
                        sealed: true,
                        isStreaming: false,
                        allowSelection: allowSelection,
                        exportMode: false,
                        browserURL: browserURL,
                        foldPart: chunk.id,
                        listDepth: chunk.listDepth,
                        quoteDepth: 0
                    )
                    .equatable()
                    .modifier(WorkspaceChunkConditionalSelection(enabled: allowSelection))
                } else {
                    // Stateful blocks keep constant structural identity & highlighting during scroll.
                    MarkdownBlockView(
                        block: block,
                        sealed: true,
                        isStreaming: false,
                        allowSelection: true,
                        exportMode: false,
                        browserURL: browserURL,
                        foldPart: chunk.id,
                        listDepth: chunk.listDepth,
                        quoteDepth: 0
                    )
                    .equatable()
                    .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Chunked unified-diff renderer (8 same-kind lines per block) for `GitChangesView`.
///
/// - When `wraps == true`: each chunk lays out individual line `HStack`s so wrapped long lines stay
///   aligned 1:1 with their old/new line numbers.
/// - When `wraps == false`: lines never wrap, so each 8-line same-kind chunk renders as 3 multi-line
///   `Text` views inside a 2D `ScrollView([.vertical, .horizontal])` for large diffs (preserving
///   vertical `LazyVStack` virtualization while keeping horizontal scroll synchronized).
struct WorkspaceChunkedDiffView: View {
    let chunks: [WorkspaceDiffChunking.DiffChunk]
    let totalLineCount: Int
    let wraps: Bool
    let maxViewportHeight: CGFloat
    let selectionController: WorkspacePreviewScrollSelectionController

    @State private var localSelectionController = WorkspacePreviewScrollSelectionController()

    private var isLargeDiff: Bool {
        totalLineCount >= WorkspacePreviewScrollSelectionPolicy.largeTextLineThreshold
    }

    private var usesDedicated2DScroll: Bool {
        !wraps && isLargeDiff
    }

    private var clampedViewportHeight: CGFloat {
        max(220, min(520, maxViewportHeight))
    }

    var body: some View {
        if wraps {
            diffStack(selectionEnabled: isLargeDiff ? selectionController.selectionEnabled : true)
        } else if usesDedicated2DScroll {
            // Adaptive-height 2D ScrollView proposes a concrete vertical viewport so LazyVStack
            // stays virtualized on long diffs without overflowing compact/landscape viewports.
            ScrollView([.vertical, .horizontal]) {
                diffStack(selectionEnabled: localSelectionController.selectionEnabled)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(height: clampedViewportHeight)
            .onScrollPhaseChange { _, newPhase in
                localSelectionController.handleScrollPhase(newPhase)
            }
            .onChange(of: totalLineCount, initial: true) { _, count in
                localSelectionController.reconfigure(
                    WorkspacePreviewScrollSelectionPolicy.State.forDiff(lineCount: count)
                )
            }
            .onDisappear {
                localSelectionController.cancel()
            }
        } else {
            ScrollView(.horizontal) {
                diffStack(selectionEnabled: true)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func diffStack(selectionEnabled: Bool) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(chunks) { chunk in
                WorkspaceDiffChunkRow(
                    chunk: chunk,
                    wraps: wraps,
                    selectionEnabled: selectionEnabled
                )
                .equatable()
            }
        }
    }
}

private struct WorkspaceDiffChunkRow: View, Equatable {
    @ScaledMetric(relativeTo: .caption) private var lineNumberColumnWidth: CGFloat = 40
    let chunk: WorkspaceDiffChunking.DiffChunk
    let wraps: Bool
    let selectionEnabled: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chunk == rhs.chunk
            && lhs.wraps == rhs.wraps
            && lhs.selectionEnabled == rhs.selectionEnabled
    }

    private var foregroundColor: Color {
        switch chunk.kind {
        case .addition: return .green
        case .deletion: return .red
        case .header, .hunk, .context, .note: return .primary
        }
    }

    private var backgroundColor: Color {
        switch chunk.kind {
        case .addition: return Color.green.opacity(0.12)
        case .deletion: return Color.red.opacity(0.12)
        case .hunk: return Color.blue.opacity(0.12)
        case .header, .context, .note: return .clear
        }
    }

    var body: some View {
        Group {
            if wraps || chunk.hasNonASCII {
                // Render per-line rows inside each 8-line chunk when wrapping OR when lines contain
                // non-ASCII characters (CJK/emoji), keeping old/new line numbers locked 1:1.
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(chunk.lines) { line in
                        HStack(alignment: .top, spacing: 8) {
                            Text(verbatim: line.oldLine.map(String.init) ?? "")
                                .fixedSize(horizontal: true, vertical: true)
                                .frame(minWidth: lineNumberColumnWidth, alignment: .trailing)
                                .foregroundStyle(.secondary)
                                .textSelection(.disabled)
                                .accessibilityHidden(true)
                            Text(verbatim: line.newLine.map(String.init) ?? "")
                                .fixedSize(horizontal: true, vertical: true)
                                .frame(minWidth: lineNumberColumnWidth, alignment: .trailing)
                                .foregroundStyle(.secondary)
                                .textSelection(.disabled)
                                .accessibilityHidden(true)
                            Text(verbatim: line.text.isEmpty ? " " : line.text)
                                .frame(maxWidth: wraps ? .infinity : nil, alignment: .leading)
                                .fixedSize(horizontal: !wraps, vertical: true)
                                .modifier(WorkspaceChunkConditionalSelection(enabled: selectionEnabled))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, wraps ? 1.5 : 0)
                    }
                }
                .padding(.vertical, wraps ? 0 : 2)
            } else {
                // Single-line non-wrapping mode: 8 same-kind lines collapse into 3 Text views.
                HStack(alignment: .top, spacing: 8) {
                    Text(verbatim: chunk.oldLineNumbersText)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: true, vertical: true)
                        .frame(minWidth: lineNumberColumnWidth, alignment: .trailing)
                        .foregroundStyle(.secondary)
                        .textSelection(.disabled)
                        .accessibilityHidden(true)

                    Text(verbatim: chunk.newLineNumbersText)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: true, vertical: true)
                        .frame(minWidth: lineNumberColumnWidth, alignment: .trailing)
                        .foregroundStyle(.secondary)
                        .textSelection(.disabled)
                        .accessibilityHidden(true)

                    Text(verbatim: chunk.bodyText)
                        .fixedSize(horizontal: true, vertical: true)
                        .modifier(WorkspaceChunkConditionalSelection(enabled: selectionEnabled))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
        }
        .font(.system(.caption, design: .monospaced).monospacedDigit())
        .foregroundStyle(foregroundColor)
        .background(backgroundColor)
    }
}

/// Toggles text selection on stateless text views. Never wrap stateful views (such as
/// `MarkdownImageView` or `MarkdownCodeBlockView`) in this modifier because branching between
/// `.enabled` and `.disabled` changes structural identity.
private struct WorkspaceChunkConditionalSelection: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.textSelection(.enabled)
        } else {
            content.textSelection(.disabled)
        }
    }
}
