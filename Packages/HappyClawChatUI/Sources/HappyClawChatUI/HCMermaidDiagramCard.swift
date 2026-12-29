import Observation
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawSession

// MARK: - Mermaid Display Mode & Fallback Policy

public enum HCMermaidDisplayMode: String, CaseIterable, Sendable, Equatable, Hashable {
    case diagram
    case structure
    case source

    public var shortLabel: String {
        switch self {
        case .diagram: "图表"
        case .structure: "结构"
        case .source: "源码"
        }
    }
}

/// Pure display-mode resolution logic shared by inline cards, fullscreen sheets, and unit tests.
public enum HCMermaidDisplayPolicy {
    public enum InlinePresentation: Equatable, Sendable {
        case streamingSource
        case diagram
        case structure
        case source
    }

    public enum DiagramFallback: Equatable, Sendable {
        case structure
        case source
    }

    public static func availableModes(hasStructure: Bool) -> [HCMermaidDisplayMode] {
        hasStructure ? [.diagram, .structure, .source] : [.diagram, .source]
    }

    public static func resolveInline(
        selected: HCMermaidDisplayMode,
        isStreaming: Bool,
        hasStructure: Bool
    ) -> InlinePresentation {
        if isStreaming { return .streamingSource }
        switch selected {
        case .diagram:
            return .diagram
        case .structure:
            return hasStructure ? .structure : .diagram
        case .source:
            return .source
        }
    }

    /// When WebKit diagram rendering fails, degrade to structural preview if edges exist, else source.
    public static func failureFallback(hasStructure: Bool) -> DiagramFallback {
        hasStructure ? .structure : .source
    }

    public static func cardTitle(from parserTitle: String) -> String {
        if let suffix = parserTitle.components(separatedBy: " · ").last, parserTitle.contains(" · ") {
            switch suffix {
            case "Flowchart": return "流程图 · Flowchart"
            case "Sequence": return "时序图 · Sequence"
            case "State": return "状态图 · State"
            case "Class": return "类图 · Class"
            case "ER": return "实体关系 · ER"
            case "Chart": return "数据图表 · Chart"
            case "Pie": return "饼图 · Pie"
            case "Gantt": return "甘特图 · Gantt"
            case "Mindmap": return "思维导图 · Mindmap"
            case "gitGraph": return "Git 分支 · gitGraph"
            default: return parserTitle
            }
        }
        return "Mermaid 图表"
    }
}

// MARK: - Mermaid Fullscreen Request & Environment Handler

public struct HCMermaidFullscreenRequest: Identifiable, Equatable {
    public let source: String
    public let parsed: HCMermaidParseMemo.Parsed
    public let initialMode: HCMermaidDisplayMode
    public let initialDiagram: HCMermaidRenderedDiagram?
    public let initialThemeSignature: String?

    public init(
        source: String,
        parsed: HCMermaidParseMemo.Parsed,
        initialMode: HCMermaidDisplayMode = .diagram,
        initialDiagram: HCMermaidRenderedDiagram? = nil,
        initialThemeSignature: String? = nil
    ) {
        self.source = source
        self.parsed = parsed
        self.initialMode = initialMode
        self.initialDiagram = initialDiagram
        self.initialThemeSignature = initialThemeSignature
    }

    public var id: String { HCMermaidParser.stableKey(for: source, prefix: "mermaid-sheet") }

    public static func == (lhs: HCMermaidFullscreenRequest, rhs: HCMermaidFullscreenRequest) -> Bool {
        lhs.source == rhs.source
            && lhs.parsed == rhs.parsed
            && lhs.initialMode == rhs.initialMode
            && lhs.initialThemeSignature == rhs.initialThemeSignature
            && lhs.initialDiagram?.cgImage === rhs.initialDiagram?.cgImage
    }
}

/// Stable list-scoped coordinator for Mermaid fullscreen sheet presentation.
///
/// Reference-identity `Equatable` (`===`) avoids closure environment invalidation across the chat tree.
@MainActor
@Observable
public final class ChatMermaidPreviewHandler: Equatable {
    public var presentedRequest: HCMermaidFullscreenRequest?
    @ObservationIgnored private var onPresent: (@MainActor (HCMermaidFullscreenRequest) -> Void)?

    public init(present: (@MainActor (HCMermaidFullscreenRequest) -> Void)? = nil) {
        self.onPresent = present
    }

    public func present(_ request: HCMermaidFullscreenRequest) {
        if let onPresent {
            onPresent(request)
        } else {
            presentedRequest = request
        }
    }

    public func dismiss() {
        presentedRequest = nil
    }

    public nonisolated static func == (lhs: ChatMermaidPreviewHandler, rhs: ChatMermaidPreviewHandler) -> Bool {
        lhs === rhs
    }
}

extension EnvironmentValues {
    /// Set by `ChatRowActionPresenter` at list scope so Mermaid full-screen previews never live inside recycled cells.
    @Entry public var chatMermaidPreviewHandler: ChatMermaidPreviewHandler? = nil
}

// MARK: - Inline Mermaid Diagram Card

public struct HCMermaidDiagramCard: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    @Environment(\.chatMermaidPreviewHandler) private var mermaidPreviewHandler

    public let source: String
    public var isStreaming: Bool = false
    public var renderer: HCMermaidRenderer = .shared

    public init(source: String, isStreaming: Bool = false, renderer: HCMermaidRenderer = .shared) {
        self.source = source
        self.isStreaming = isStreaming
        self.renderer = renderer
    }

    @State private var localMode: HCMermaidDisplayMode = .diagram
    @State private var retryState: (source: String, themeSignature: String, nonce: Int) = ("", "", 0)
    @State private var renderState: (key: RenderTaskKey, outcome: RenderOutcome)?
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    /// Fallback presentation only outside chat lists (e.g. standalone file preview sheets).
    @State private var localFullscreenRequest: HCMermaidFullscreenRequest?

    private struct RenderTaskKey: Equatable {
        let source: String
        let isDark: Bool
        let themeSignature: String
        let scale: CGFloat
        let isStreaming: Bool
        let retryNonce: Int
    }

    private func retryNonce(for themeSignature: String) -> Int {
        retryState.source == source && retryState.themeSignature == themeSignature ? retryState.nonce : 0
    }

    private enum RenderOutcome {
        case loaded(HCMermaidRenderedDiagram)
        case failed(HCMermaidRenderer.Failure)
    }

    private var modeBinding: Binding<HCMermaidDisplayMode> {
        ChatRowUIStateStore.choiceBinding(
            rowUI,
            scope: rowScope,
            part: HCMermaidParser.stableKey(for: source, prefix: "mermaid-mode"),
            default: .diagram,
            fallback: $localMode
        )
    }

    private var effectiveRenderScale: CGFloat {
        #if canImport(UIKit)
        max(1.0, displayScale)
        #else
        WebKitMermaidRenderPage.density
        #endif
    }

    public var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        let theme = HCMermaidTheme.from(palette: palette)
        let parsed: HCMermaidParseMemo.Parsed? = isStreaming ? nil : HCMermaidParseMemo.parsed(source)
        let rawTitle = parsed?.title ?? HCMermaidParser.diagramKindTitle(source)
        let displayTitle = HCMermaidDisplayPolicy.cardTitle(from: rawTitle)
        let edges = parsed?.edges ?? []
        let hasStructure = !edges.isEmpty
        let visibleEdges = Array(edges.prefix(HCMermaidParser.previewEdgeLimit))
        let hiddenInCard = max(0, edges.count - visibleEdges.count)

        let taskKey = RenderTaskKey(
            source: source,
            isDark: palette.isDark,
            themeSignature: theme.cacheSignature,
            scale: effectiveRenderScale,
            isStreaming: isStreaming,
            retryNonce: retryNonce(for: theme.cacheSignature)
        )
        let currentOutcome: RenderOutcome? = renderState?.key == taskKey ? renderState?.outcome : nil
        let cachedDiagram: HCMermaidRenderedDiagram? = isStreaming
            ? nil
            : renderer.cachedDiagram(
                source: source,
                theme: theme,
                maxWidth: HCMermaidRenderer.defaultMaxWidth,
                fontSize: HCMermaidRenderer.defaultFontSize,
                scale: effectiveRenderScale
            )
        let cachedFailure: HCMermaidRenderer.Failure? = (isStreaming || taskKey.retryNonce > 0)
            ? nil
            : renderer.cachedFailure(
                source: source,
                theme: theme,
                maxWidth: HCMermaidRenderer.defaultMaxWidth,
                fontSize: HCMermaidRenderer.defaultFontSize,
                scale: effectiveRenderScale
            )
        let activeDiagram: HCMermaidRenderedDiagram? = {
            if case let .loaded(diagram) = currentOutcome { return diagram }
            return cachedDiagram
        }()
        let activeFailure: HCMermaidRenderer.Failure? = {
            if case let .failed(failure) = currentOutcome { return failure }
            return activeDiagram == nil ? cachedFailure : nil
        }()
        let presentation = HCMermaidDisplayPolicy.resolveInline(
            selected: modeBinding.wrappedValue,
            isStreaming: isStreaming,
            hasStructure: hasStructure
        )
        let availableModes = HCMermaidDisplayPolicy.availableModes(hasStructure: hasStructure)

        VStack(alignment: .leading, spacing: 0) {
            headerBar(
                title: displayTitle,
                availableModes: availableModes,
                parsed: parsed,
                activeDiagram: activeDiagram,
                themeSignature: theme.cacheSignature
            )

            Divider().overlay(palette.border.opacity(0.6))

            switch presentation {
            case .streamingSource:
                streamingBody
            case .diagram:
                diagramBody(
                    activeDiagram: activeDiagram,
                    activeFailure: activeFailure,
                    parsed: parsed,
                    edges: visibleEdges,
                    hiddenInCard: hiddenInCard,
                    hasStructure: hasStructure,
                    displayTitle: displayTitle,
                    themeSignature: theme.cacheSignature
                )
            case .structure:
                structureBody(visibleEdges: visibleEdges, hiddenInCard: hiddenInCard, parsed: parsed)
            case .source:
                sourceBody(parsed: parsed)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(palette.codeBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .task(id: taskKey) {
            guard !taskKey.isStreaming else { return }
            if taskKey.retryNonce == 0 {
                if let cachedDiagram {
                    if renderState?.key != taskKey {
                        renderState = (taskKey, .loaded(cachedDiagram))
                    }
                    return
                }
                if let cachedFailure {
                    if renderState?.key != taskKey {
                        renderState = (taskKey, .failed(cachedFailure))
                    }
                    return
                }
            }
            let capturedTheme = HCMermaidTheme.from(palette: palette)
            do {
                guard let diagram = try await renderer.renderIfReady(
                    source: taskKey.source,
                    isStreaming: false,
                    theme: capturedTheme,
                    maxWidth: HCMermaidRenderer.defaultMaxWidth,
                    fontSize: HCMermaidRenderer.defaultFontSize,
                    scale: taskKey.scale,
                    cancellable: true,
                    forceRetry: taskKey.retryNonce > 0
                ) else { return }
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .loaded(diagram))
            } catch is CancellationError {
                // View disappeared or inputs changed; leave state for the next task.
            } catch let failure as HCMermaidRenderer.Failure {
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .failed(failure))
            } catch {
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .failed(.unavailable))
            }
        }
        .sheet(item: $localFullscreenRequest) { request in
            HCMermaidFullscreenSheet(request: request, renderer: renderer)
                .id(request.id)
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copied = false
        }
    }

    @ViewBuilder
    private func headerBar(
        title: String,
        availableModes: [HCMermaidDisplayMode],
        parsed: HCMermaidParseMemo.Parsed?,
        activeDiagram: HCMermaidRenderedDiagram?,
        themeSignature: String
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accent)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)

            Spacer(minLength: 4)

            if !isStreaming {
                HStack(spacing: 2) {
                    ForEach(availableModes, id: \.self) { mode in
                        let selected = modeBinding.wrappedValue == mode
                            || (mode == .diagram && modeBinding.wrappedValue == .structure && !availableModes.contains(.structure))
                        Button {
                            guard !selected else { return }
                            HCHaptics.selection()
                            modeBinding.wrappedValue = mode
                        } label: {
                            Text(mode.shortLabel)
                                .hcFont(.micro, weight: selected ? .semibold : .medium)
                                .foregroundStyle(selected ? palette.accent : palette.textSecondary)
                                .fixedSize()
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(selected ? palette.accentSoft : Color.clear)
                                )
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("切换到\(mode.shortLabel)视图")
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
            }

            if let parsed, !isStreaming {
                Button {
                    openFullscreen(
                        parsed: parsed,
                        initialMode: modeBinding.wrappedValue,
                        diagram: activeDiagram,
                        themeSignature: themeSignature
                    )
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 32, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("全屏预览图表")
            }

            Button {
                copySource()
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(copied ? palette.success : palette.textSecondary)
                    .frame(minWidth: 32, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copied ? "已复制 Mermaid 源码" : "复制 Mermaid 源码")
        }
        .padding(.horizontal, 12)
        .background(palette.surface)
    }

    private var streamingBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text("图表生成中，完成后自动渲染…")
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            ScrollView(.horizontal) {
                Text(source)
                    .font(palette.codeFont)
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .scrollIndicators(.hidden)
            .hcExcludedFromSwipeToQuote()
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    @ViewBuilder
    private func diagramBody(
        activeDiagram: HCMermaidRenderedDiagram?,
        activeFailure: HCMermaidRenderer.Failure?,
        parsed: HCMermaidParseMemo.Parsed?,
        edges: [HCMermaidEdge],
        hiddenInCard: Int,
        hasStructure: Bool,
        displayTitle: String,
        themeSignature: String
    ) -> some View {
        if let activeDiagram {
            VStack(alignment: .leading, spacing: 0) {
                HCMermaidFittedDiagramView(diagram: activeDiagram) {
                    guard let parsed else { return }
                    openFullscreen(
                        parsed: parsed,
                        initialMode: .diagram,
                        diagram: activeDiagram,
                        themeSignature: themeSignature
                    )
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 6)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(displayTitle)，轻点全屏缩放")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    guard let parsed else { return }
                    openFullscreen(
                        parsed: parsed,
                        initialMode: .diagram,
                        diagram: activeDiagram,
                        themeSignature: themeSignature
                    )
                }
            }
        } else if let activeFailure {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.warning)
                    Text("图表渲染未完成：\(activeFailure.message)")
                        .hcFont(.micro)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    Button {
                        HCHaptics.selection()
                        retryState = (source, themeSignature, retryNonce(for: themeSignature) + 1)
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                            .hcFont(.micro, weight: .semibold)
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(palette.accentSoft))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重试渲染 Mermaid 图表")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(palette.surface.opacity(0.65))

                Divider().overlay(palette.border.opacity(0.5))

                switch HCMermaidDisplayPolicy.failureFallback(hasStructure: hasStructure) {
                case .structure:
                    structureBody(visibleEdges: edges, hiddenInCard: hiddenInCard, parsed: parsed)
                case .source:
                    sourceBody(parsed: parsed)
                }
            }
        } else {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在离线渲染图表…")
                        .font(.caption)
                        .foregroundStyle(palette.textMuted)
                }
                if hasStructure {
                    Button {
                        HCHaptics.selection()
                        modeBinding.wrappedValue = .structure
                    } label: {
                        Text("先看结构预览")
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(palette.accentSoft))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 112)
            .padding(.vertical, 12)
        }
    }

    private func structureBody(
        visibleEdges: [HCMermaidEdge],
        hiddenInCard: Int,
        parsed: HCMermaidParseMemo.Parsed?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(visibleEdges) { edge in
                HCMermaidEdgeRow(edge: edge)
            }
            if hiddenInCard > 0 || parsed?.hasMoreEdges == true {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                    if hiddenInCard > 0 && parsed?.hasMoreEdges == true {
                        Text("当前显示前 \(visibleEdges.count) 条关系（共超 \(HCMermaidParser.maxParsedEdges) 条）· 点全屏或源码查看")
                    } else if hiddenInCard > 0 {
                        Text("还有 \(hiddenInCard) 条关系未展开 · 点右上角全屏查看全部")
                    } else {
                        Text("关系已截断至前 \(HCMermaidParser.maxParsedEdges) 条 · 点「源码」查看完整定义")
                    }
                }
                .font(.caption2)
                .foregroundStyle(palette.textMuted)
                .padding(.top, 2)
            }
        }
        .padding(12)
    }

    private func sourceBody(parsed: HCMermaidParseMemo.Parsed?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if parsed?.isOversized == true {
                Text("源码超过内嵌解析上限，已显示原文。")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            ScrollView(.horizontal) {
                Text(source)
                    .font(palette.codeFont)
                    .foregroundStyle(palette.textSecondary)
                    .padding(12)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .scrollIndicators(.hidden)
            .hcExcludedFromSwipeToQuote()
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private func openFullscreen(
        parsed: HCMermaidParseMemo.Parsed,
        initialMode: HCMermaidDisplayMode,
        diagram: HCMermaidRenderedDiagram?,
        themeSignature: String
    ) {
        HCHaptics.light()
        let request = HCMermaidFullscreenRequest(
            source: source,
            parsed: parsed,
            initialMode: initialMode,
            initialDiagram: diagram,
            initialThemeSignature: themeSignature
        )
        if let mermaidPreviewHandler {
            mermaidPreviewHandler.present(request)
        } else {
            localFullscreenRequest = request
        }
    }

    private func copySource() {
        HCClipboard.copy(source)
        HCHaptics.success()
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

// MARK: - Structure Edge Row

/// Adaptive edge row: horizontal when both nodes and label fit comfortably, vertical stack on
/// narrow mobile widths so Chinese node labels never collapse into tall single-character columns.
public struct HCMermaidEdgeRow: View {
    @Environment(\.hcPalette) private var palette
    public let edge: HCMermaidEdge

    public init(edge: HCMermaidEdge) {
        self.edge = edge
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            horizontalRow
            verticalRow
        }
    }

    private var horizontalRow: some View {
        HStack(spacing: 8) {
            nodeChip(edge.from, accented: false)
                .fixedSize(horizontal: true, vertical: false)

            VStack(spacing: 1) {
                if let lbl = edge.label {
                    Text(lbl)
                        .hcFont(.micro, weight: .medium)
                        .foregroundStyle(palette.accent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "arrow.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.accent)
            }

            nodeChip(edge.to, accented: true)
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 0)
        }
    }

    private var verticalRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            nodeChip(edge.from, accented: false)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 5) {
                Image(systemName: "arrow.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.accent)
                if let lbl = edge.label {
                    Text(lbl)
                        .hcFont(.micro, weight: .medium)
                        .foregroundStyle(palette.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, 10)
            nodeChip(edge.to, accented: true)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.surface.opacity(0.45))
        )
    }

    private func nodeChip(_ text: String, accented: Bool) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(palette.textPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accented ? palette.accentSoft : palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                accented ? palette.accent.opacity(0.28) : palette.border.opacity(0.75),
                                lineWidth: 0.7
                            )
                    )
            )
    }
}
