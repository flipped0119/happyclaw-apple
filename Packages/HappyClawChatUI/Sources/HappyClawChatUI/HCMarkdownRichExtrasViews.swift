import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

// MARK: - GitHub Alerts (`> [!NOTE]` / `[!TIP]` / `[!IMPORTANT]` / `[!WARNING]` / `[!CAUTION]`)

/// Restrained 2pt semantic left bar + low-saturation icon + title + body (no heavy card border).
public struct HCMarkdownAlertBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowStateScope) private var rowScope
    public let blockID: Int
    public let kind: HCMarkdownAlertKind
    public let text: String
    public var allowSelection: Bool = true
    public var browserURL: URL? = nil
    public var exportMode: Bool = false
    public var isStreaming: Bool = false
    public var foldPart: Int? = nil
    public var quoteDepth: Int = 0

    public init(
        blockID: Int = 0,
        kind: HCMarkdownAlertKind,
        text: String,
        allowSelection: Bool = true,
        browserURL: URL? = nil,
        exportMode: Bool = false,
        isStreaming: Bool = false,
        foldPart: Int? = nil,
        quoteDepth: Int = 0
    ) {
        self.blockID = blockID
        self.kind = kind
        self.text = text
        self.allowSelection = allowSelection
        self.browserURL = browserURL
        self.exportMode = exportMode
        self.isStreaming = isStreaming
        self.foldPart = foldPart
        self.quoteDepth = quoteDepth
    }

    private var nestedStateScope: String? {
        rowScope.map { "\($0)|alert:\(blockID)" }
    }

    private var presentation: (icon: String, tint: Color) {
        switch kind {
        case .note:
            ("info.circle", palette.accent.opacity(palette.isDark ? 0.88 : 0.85))
        case .tip:
            ("lightbulb", palette.success.opacity(palette.isDark ? 0.88 : 0.85))
        case .important:
            ("exclamationmark.bubble", Color.indigo.opacity(palette.isDark ? 0.86 : 0.78))
        case .warning:
            ("exclamationmark.triangle", palette.warning.opacity(palette.isDark ? 0.90 : 0.88))
        case .caution:
            ("exclamationmark.octagon", palette.danger.opacity(palette.isDark ? 0.90 : 0.88))
        }
    }

    public var body: some View {
        let style = presentation
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: style.icon)
                    .hcFont(.section, weight: .semibold)
                Text(kind.displayTitle)
                    .hcFont(.meta, weight: .semibold)
            }
            .foregroundStyle(style.tint)

            if !text.isEmpty {
                if quoteDepth < 3 {
                    MarkdownProseText(
                        content: text,
                        allowSelection: allowSelection,
                        browserURL: browserURL,
                        exportMode: exportMode,
                        isStreaming: isStreaming,
                        foldPart: foldPart,
                        quoteDepth: quoteDepth + 1
                    )
                    .environment(\.chatRowStateScope, nestedStateScope)
                } else {
                    Text(ChatPlainLinkDetector.linkedInlineMarkdown(text, cacheResult: !isStreaming))
                        .font(palette.proseFont(size: 15))
                        .foregroundStyle(palette.textPrimary)
                        .lineSpacing(4)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Capsule(style: .continuous)
                .fill(style.tint.opacity(0.75))
                .frame(width: 2)
        }
        .hcProseMeasure(enabled: !exportMode)
    }
}

// MARK: - Collapsible `<details><summary>...</summary>...</details>`

/// Lightweight native expandable disclosure row (`.buttonStyle(.borderless)`, 44pt tap target,
/// subtle 2pt left bar when expanded).
public struct HCMarkdownDetailsBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    @Environment(\.chatRowPin) private var rowPin
    public let blockID: Int
    public let summary: String
    public let bodyText: String
    public var allowSelection: Bool = true
    public var browserURL: URL? = nil
    public var exportMode: Bool = false
    public var isStreaming: Bool = false
    public var foldPart: Int? = nil
    public var quoteDepth: Int = 0

    @State private var localExpanded = false

    public init(
        blockID: Int = 0,
        summary: String,
        bodyText: String,
        allowSelection: Bool = true,
        browserURL: URL? = nil,
        exportMode: Bool = false,
        isStreaming: Bool = false,
        foldPart: Int? = nil,
        quoteDepth: Int = 0
    ) {
        self.blockID = blockID
        self.summary = summary
        self.bodyText = bodyText
        self.allowSelection = allowSelection
        self.browserURL = browserURL
        self.exportMode = exportMode
        self.isStreaming = isStreaming
        self.foldPart = foldPart
        self.quoteDepth = quoteDepth
    }

    public nonisolated static func statePart(blockID: Int, foldPart: Int?) -> String {
        if let foldPart {
            return "details:\(foldPart):\(blockID)"
        }
        return "details:\(blockID)"
    }

    private var expandedBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(
            rowUI,
            scope: rowScope,
            part: Self.statePart(blockID: blockID, foldPart: foldPart),
            fallback: $localExpanded
        )
    }

    private var nestedStateScope: String? {
        rowScope.map { "\($0)|details:\(blockID)" }
    }

    private var effectiveExpanded: Bool {
        exportMode || expandedBinding.wrappedValue
    }

    private var displaySummary: String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "详细信息" : trimmed
    }

    public var body: some View {
        let expanded = expandedBinding
        VStack(alignment: .leading, spacing: 6) {
            Button {
                HCHaptics.selection()
                rowPin?.hold()
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    expanded.wrappedValue.toggle()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .hcFont(.caption, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                        .rotationEffect(.degrees(effectiveExpanded ? 90 : 0))
                    Text(ChatPlainLinkDetector.linkedInlineMarkdown(displaySummary, cacheResult: !isStreaming))
                        .font(palette.proseFont(size: 16).weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(displaySummary)
            .accessibilityValue(effectiveExpanded ? "已展开" : "已收起")
            .accessibilityHint(effectiveExpanded ? "点按收起内容" : "点按展开内容")

            if effectiveExpanded, !bodyText.isEmpty {
                Group {
                    if quoteDepth < 3 {
                        MarkdownProseText(
                            content: bodyText,
                            allowSelection: allowSelection,
                            browserURL: browserURL,
                            exportMode: exportMode,
                            isStreaming: isStreaming,
                            foldPart: foldPart,
                            quoteDepth: quoteDepth + 1
                        )
                        .environment(\.chatRowStateScope, nestedStateScope)
                    } else {
                        Text(ChatPlainLinkDetector.linkedInlineMarkdown(bodyText, cacheResult: !isStreaming))
                            .font(palette.proseFont(size: 15))
                            .foregroundStyle(palette.textSecondary)
                            .lineSpacing(4)
                    }
                }
                .padding(.leading, 14)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(palette.border.opacity(palette.isDark ? 0.65 : 0.85))
                        .frame(width: 2)
                }
            }
        }
        .hcProseMeasure(enabled: !exportMode)
    }
}
