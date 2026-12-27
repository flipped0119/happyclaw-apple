import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport

// MARK: - Mermaid Preview Request, Card & Full-Screen Sheet

public struct HCMermaidFullscreenRequest: Identifiable, Equatable {
    public let source: String
    public let parsed: HCMermaidParseMemo.Parsed
    public let initialShowSource: Bool
    public var id: String { HCMermaidParser.stableKey(for: source, prefix: "mermaid-sheet") }

    public init(source: String, parsed: HCMermaidParseMemo.Parsed, initialShowSource: Bool) {
        self.source = source
        self.parsed = parsed
        self.initialShowSource = initialShowSource
    }
}

public struct ChatMermaidPreviewHandler {
    public let present: @MainActor (HCMermaidFullscreenRequest) -> Void

    public init(present: @escaping @MainActor (HCMermaidFullscreenRequest) -> Void) {
        self.present = present
    }
}

extension EnvironmentValues {
    /// Set by `ChatRowActionPresenter` at list scope so Mermaid full-screen previews never live inside recycled cells.
    @Entry public var chatMermaidPreviewHandler: ChatMermaidPreviewHandler? = nil
}

public struct HCMermaidDiagramCard: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    @Environment(\.chatMermaidPreviewHandler) private var mermaidPreviewHandler
    public let source: String
    public var isStreaming: Bool = false

    public init(source: String, isStreaming: Bool = false) {
        self.source = source
        self.isStreaming = isStreaming
    }
    @State private var localShowSource = false
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    /// Fallback presentation only outside chat lists (e.g. standalone file preview sheets).
    @State private var localFullscreenRequest: HCMermaidFullscreenRequest?

    /// Source/preview toggle survives LazyVStack/UICollectionView recycling via list-scope state.
    private var showSourceBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(
            rowUI,
            scope: rowScope,
            part: HCMermaidParser.stableKey(for: source, prefix: "mermaid"),
            fallback: $localShowSource
        )
    }

    public var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        // Skip caching and parsing while a Mermaid block is still streaming token by token.
        let parsed: HCMermaidParseMemo.Parsed? = isStreaming ? nil : HCMermaidParseMemo.parsed(source)
        let title = parsed?.title ?? HCMermaidParser.diagramKindTitle(source)
        let edges = parsed?.edges ?? []
        let hasPreview = !edges.isEmpty
        let showingSource = isStreaming || !hasPreview || showSourceBinding.wrappedValue
        let visibleEdges = Array(edges.prefix(HCMermaidParser.previewEdgeLimit))
        let hiddenInCard = max(0, edges.count - visibleEdges.count)

        VStack(alignment: .leading, spacing: 0) {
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

                if hasPreview && !isStreaming {
                    Button {
                        HCHaptics.selection()
                        showSourceBinding.wrappedValue.toggle()
                    } label: {
                        Text(showingSource ? "结构预览" : "源码")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showingSource ? "切换到结构预览" : "查看 Mermaid 源码")
                }

                if let parsed, !isStreaming {
                    Button {
                        HCHaptics.light()
                        let request = HCMermaidFullscreenRequest(
                            source: source,
                            parsed: parsed,
                            initialShowSource: showingSource
                        )
                        if let mermaidPreviewHandler {
                            mermaidPreviewHandler.present(request)
                        } else {
                            localFullscreenRequest = request
                        }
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
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copied ? palette.success : palette.textSecondary)
                        .fixedSize()
                        .padding(.horizontal, 4)
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制 Mermaid 源码")
            }
            .padding(.horizontal, 12)
            .background(palette.surface)

            Divider().overlay(palette.border.opacity(0.6))

            if showingSource {
                VStack(alignment: .leading, spacing: 6) {
                    if parsed?.isOversized == true {
                        Text("源码超过内嵌解析上限，已显示原文。")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(source)
                            .font(palette.codeFont)
                            .foregroundStyle(palette.textSecondary)
                            .padding(12)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .hcExcludedFromSwipeToQuote()
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                }
            } else {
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
        .sheet(item: $localFullscreenRequest) { request in
            HCMermaidFullscreenSheet(request: request)
                .id(request.id)
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copied = false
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

/// Adaptive edge row: horizontal when both nodes and label fit comfortably, vertical stack on
/// narrow mobile widths so Chinese node labels never collapse into tall single-character columns.
private struct HCMermaidEdgeRow: View {
    @Environment(\.hcPalette) private var palette
    let edge: HCMermaidEdge

    var body: some View {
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

public struct HCMermaidFullscreenSheet: View {
    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    public let request: HCMermaidFullscreenRequest
    @State private var showSource: Bool
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    public init(request: HCMermaidFullscreenRequest) {
        self.request = request
        _showSource = State(initialValue: request.parsed.edges.isEmpty ? true : request.initialShowSource)
    }

    private var previewSegmentLabel: String {
        request.parsed.hasMoreEdges
            ? "结构预览（前 \(request.parsed.edges.count)+）"
            : "结构预览（\(request.parsed.edges.count)）"
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !request.parsed.edges.isEmpty {
                    Picker("预览模式", selection: $showSource) {
                        Text(previewSegmentLabel).tag(false)
                        Text("源码").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                }

                Divider().overlay(palette.border.opacity(0.6))

                if showSource || request.parsed.edges.isEmpty {
                    ScrollView([.horizontal, .vertical]) {
                        Text(request.source)
                            .font(palette.codeFont)
                            .foregroundStyle(palette.textPrimary)
                            .textSelection(.enabled)
                            .padding()
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(palette.codeBackground)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(request.parsed.edges) { edge in
                                HCMermaidEdgeRow(edge: edge)
                            }
                            if request.parsed.hasMoreEdges {
                                Label("关系已截断至前 \(HCMermaidParser.maxParsedEdges) 条，可切换「源码」查看完整定义。", systemImage: "info.circle")
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                                    .padding(.top, 4)
                            }
                        }
                        .padding()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(palette.canvas)
                }
            }
            .navigationTitle(request.parsed.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .frame(minHeight: 44)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        HCClipboard.copy(request.source)
                        HCHaptics.success()
                        copied = true
                        copyResetTask?.cancel()
                        copyResetTask = Task {
                            try? await Task.sleep(for: .seconds(1.4))
                            guard !Task.isCancelled else { return }
                            copied = false
                        }
                    } label: {
                        Label(copied ? "已复制" : "复制源码", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .hcAdaptiveSheetFrame(minWidth: 480, idealWidth: 680, minHeight: 460, idealHeight: 620)
        .onChange(of: chatUIHost?.loginGeneration) { _, _ in dismiss() }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copied = false
        }
    }
}
