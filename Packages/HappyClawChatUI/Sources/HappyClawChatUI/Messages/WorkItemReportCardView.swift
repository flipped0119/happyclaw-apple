import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import SwiftUI

public struct WorkItemReportCardView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowStateScope
    @Environment(\.chatRowPin) private var rowPin
    @State private var localExpanded = false

    public let content: String
    public let chatJid: String
    public let rowKey: String?
    public let browserURL: URL?
    public let onHeightInvalidated: (() -> Void)?

    public init(
        content: String,
        chatJid: String,
        rowKey: String? = nil,
        browserURL: URL? = nil,
        onHeightInvalidated: (() -> Void)? = nil
    ) {
        self.content = content
        self.chatJid = chatJid
        self.rowKey = rowKey
        self.browserURL = browserURL
        self.onHeightInvalidated = onHeightInvalidated
    }

    private var expandedBinding: Binding<Bool> {
        let resolvedScope = rowKey ?? rowStateScope
        return ChatRowUIStateStore.binding(
            rowUI, scope: resolvedScope, part: HCWorkItemReportCardPolicy.statePartKey, fallback: $localExpanded
        )
    }

    public var body: some View {
        let parsed = HCWorkItemReportCardPolicy.parse(content)
        let isExpanded = parsed.isFoldable && expandedBinding.wrappedValue
        let folded = parsed.isFoldable && !isExpanded
        let displayedMarkdown = folded ? parsed.foldedPreview : parsed.body

        VStack(alignment: .leading, spacing: 10) {
            header(parsed: parsed, isExpanded: isExpanded)
            if let title = parsed.metadata?.title, !title.isEmpty {
                Text(title)
                    .hcFont(.section, weight: .semibold)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !displayedMarkdown.isEmpty {
                MarkdownProseText(content: displayedMarkdown, browserURL: browserURL)
                    .environment(\.markdownImageSessionKey, chatJid)
                    .environment(\.hcNativeProseRow, true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) {
                        if folded {
                            LinearGradient(
                                colors: [palette.elevated.opacity(0), palette.elevated],
                                startPoint: .top, endPoint: .bottom
                            )
                            .frame(height: 28)
                            .allowsHitTesting(false)
                        }
                    }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hcPaperCard()
    }

    @ViewBuilder
    private func header(parsed: HCWorkItemReportCardPolicy.ParsedReport, isExpanded: Bool) -> some View {
        let hasBadges = parsed.metadata?.itemLabel != nil || parsed.metadata?.state != nil
        if hasBadges {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    headerLabel
                    metadataBadges(parsed.metadata)
                    Spacer(minLength: 4)
                    if parsed.isFoldable {
                        disclosure(isExpanded: isExpanded)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 8) {
                        headerLabel
                        Spacer(minLength: 4)
                        if parsed.isFoldable {
                            disclosure(isExpanded: isExpanded)
                        }
                    }
                    HStack(spacing: 6) {
                        metadataBadges(parsed.metadata)
                    }
                }
            }
        } else {
            HStack(alignment: .center, spacing: 8) {
                headerLabel
                Spacer(minLength: 4)
                if parsed.isFoldable {
                    disclosure(isExpanded: isExpanded)
                }
            }
        }
    }

    private var headerLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.stack.3d.up").hcFont(.caption, weight: .medium)
            Text("后台任务回报").hcFont(.caption, weight: .semibold).lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(palette.textSecondary)
    }

    @ViewBuilder
    private func metadataBadges(_ metadata: HCWorkItemReportCardPolicy.Metadata?) -> some View {
        if let itemLabel = metadata?.itemLabel {
            HCStatusBadge(itemLabel, tone: .neutral, allowsTruncation: true)
        }
        if let state = metadata?.state {
            HCStatusBadge(state.badgeText, tone: tone(for: state))
        }
    }

    private func disclosure(isExpanded: Bool) -> some View {
        Button {
            let expanding = !isExpanded
            HCHaptics.light()
            if expanding {
                rowPin?.holdForDisclosure()
            } else {
                rowPin?.hold()
            }
            onHeightInvalidated?()
            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                expandedBinding.wrappedValue = expanding
            }
        } label: {
            HStack(spacing: 4) {
                Text(isExpanded ? "收起" : "展开完整回报").hcFont(.caption, weight: .medium).lineLimit(1)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .hcScaledFont(size: 10, weight: .semibold)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(palette.accent)
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "收起后台任务回报" : "展开完整后台任务回报")
        .accessibilityValue(isExpanded ? "已展开" : "已收起")
    }

    private func tone(for state: HCWorkItemReportCardPolicy.ReportState) -> HCStatusTone {
        switch state {
        case .ready: .success
        case .blocked: .warning
        case .failed: .danger
        }
    }
}
