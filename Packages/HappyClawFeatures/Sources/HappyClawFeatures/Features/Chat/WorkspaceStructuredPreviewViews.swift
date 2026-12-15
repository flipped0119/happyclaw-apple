import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// Segmented mode switcher for structured text previews (Markdown, CSV/TSV, JSON).
struct WorkspaceStructuredModeBar: View {
    @Environment(\.hcPalette) private var palette
    let titles: (primary: String, raw: String)
    @Binding var showRawSource: Bool
    var summary: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Picker("预览模式", selection: $showRawSource) {
                Text(titles.primary).tag(false)
                Text(titles.raw).tag(true)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 200)

            Spacer(minLength: 0)

            if let summary, !summary.isEmpty {
                Text(summary)
                    .hcFont(.caption)
                    .monospacedDigit()
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal)
    }
}

/// Horizontally and vertically scrollable table view for RFC 4180 CSV/TSV files.
struct WorkspaceCSVTableView: View {
    private static let maxRenderedColumns = 100

    @Environment(\.hcPalette) private var palette
    let data: ParsedTabularData
    private let visibleColumnCount: Int
    private let columnWidths: [CGFloat]
    private let hasTruncatedColumns: Bool

    init(data: ParsedTabularData) {
        self.data = data
        let capped = min(data.headers.count, Self.maxRenderedColumns)
        self.visibleColumnCount = capped
        self.hasTruncatedColumns = data.headers.count > capped

        let sampleRows = data.rows.prefix(40)
        self.columnWidths = (0..<capped).map { col in
            var maxPoints = Self.estimatedTextWidth(data.headers[col])
            for row in sampleRows where col < row.count {
                let firstLine = row[col].split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
                let w = Self.estimatedTextWidth(firstLine)
                if w > maxPoints { maxPoints = w }
            }
            return min(240, max(84, maxPoints + 24))
        }
    }

    private static func estimatedTextWidth(_ text: String) -> CGFloat {
        var points: CGFloat = 0
        for scalar in text.unicodeScalars {
            points += scalar.value >= 0x2E80 ? 14.0 : 8.5
            if points >= 240 { break }
        }
        return points
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(Array(data.rows.enumerated()), id: \.offset) { rowIndex, row in
                            HStack(alignment: .top, spacing: 0) {
                                Text("\(rowIndex + 1)")
                                    .hcFont(.caption)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                                    .foregroundStyle(palette.textMuted)
                                    .frame(width: 48, alignment: .trailing)
                                    .padding(.trailing, 8)
                                    .padding(.vertical, 8)
                                    .accessibilityHidden(true)

                                ForEach(0..<visibleColumnCount, id: \.self) { col in
                                    let width = col < columnWidths.count ? columnWidths[col] : 120
                                    let cellText = col < row.count ? row[col] : ""
                                    Text(cellText.isEmpty ? " " : cellText)
                                        .hcFont(.meta)
                                        .monospacedDigit()
                                        .foregroundStyle(palette.textPrimary)
                                        .frame(width: width, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .textSelection(.enabled)
                                }
                            }
                            .background(rowIndex.isMultiple(of: 2) ? palette.canvas : palette.surface.opacity(0.6))
                            .overlay(alignment: .bottom) {
                                Rectangle()
                                    .fill(palette.border.opacity(0.45))
                                    .frame(height: 0.5)
                            }
                        }
                    } header: {
                        HStack(alignment: .center, spacing: 0) {
                            Text("#")
                                .hcFont(.caption, weight: .semibold)
                                .lineLimit(1)
                                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                                .foregroundStyle(palette.textMuted)
                                .frame(width: 48, alignment: .trailing)
                                .padding(.trailing, 8)
                                .padding(.vertical, 10)

                            ForEach(0..<visibleColumnCount, id: \.self) { col in
                                let width = col < columnWidths.count ? columnWidths[col] : 120
                                let header = col < data.headers.count ? data.headers[col] : ""
                                Text(header.isEmpty ? "列 \(col + 1)" : header)
                                    .hcFont(.meta, weight: .semibold)
                                    .foregroundStyle(palette.textPrimary)
                                    .frame(width: width, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 10)
                                    .textSelection(.enabled)
                            }
                        }
                        .background(palette.elevated)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(palette.border)
                                .frame(height: 1)
                        }
                    }
                }
            }

            if data.isTruncated || hasTruncatedColumns {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .hcFont(.caption)
                    Text(truncationBannerText)
                        .hcFont(.caption)
                }
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface)
            }
        }
    }

    private var truncationBannerText: String {
        switch (data.isTruncated, hasTruncatedColumns) {
        case (true, true):
            return "表格视图仅展示前 \(data.rows.count) 行、前 \(visibleColumnCount) 列（共 \(data.totalRowCount) 行 · \(data.headers.count) 列），可切换源码或下载查看完整内容。"
        case (true, false):
            return "表格视图仅展示前 \(data.rows.count) 行（共 \(data.totalRowCount) 行），可切换源码或下载查看完整内容。"
        case (false, true):
            return "表格视图仅展示前 \(visibleColumnCount) 列（共 \(data.headers.count) 列），可切换源码或下载查看完整内容。"
        case (false, false):
            return ""
        }
    }
}

/// Download-ready card for QuickLook-capable formats (Office, iWork, media, SVG, USDZ),
/// oversized/non-UTF-8 text files downloaded as fallback, and `.other` binaries.
struct WorkspaceQuickLookCardView: View {
    @Environment(\.hcPalette) private var palette
    let title: String
    let classificationPath: String
    let kind: WorkspaceFileKind
    let fileSize: Int?
    let busy: Bool
    let onQuickLook: () -> Void
    let onSave: () -> Void

    private var descriptionText: String {
        if kind == .quickLook {
            return "使用系统快速查看（QuickLook）直接预览此文件，支持标记、分享与存储到“文件”。"
        }
        if kind.isTextBased {
            return "文件体积超过内嵌预览上限或非 UTF-8 编码，已下载到本地，可使用系统预览或保存后查看。"
        }
        return "文件已下载到本地，此格式不支持内嵌预览，可直接保存或通过系统分享在其他 App 中打开。"
    }

    private var prefersQuickLookPrimary: Bool {
        kind == .quickLook || kind.isTextBased
    }

    var body: some View {
        let extBadge = WorkspaceFilePreviewLogic.fileExtensionBadge(for: classificationPath)
        let sizeText = WorkspaceFilePreviewLogic.formattedByteCount(fileSize)

        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(palette.accentSoft)
                    .frame(width: 72, height: 72)
                Image(systemName: WorkspaceFilePreviewLogic.symbolName(for: kind, path: classificationPath))
                    .hcScaledFont(size: 30, weight: .semibold)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(palette.accent)
            }
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(title)
                    .hcFont(.title, weight: .semibold)
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)

                HStack(spacing: 6) {
                    if let extBadge {
                        Text(extBadge)
                            .hcFont(.caption, weight: .semibold)
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(palette.codeBackground)
                            )
                    }
                    if let sizeText {
                        Text(sizeText)
                            .hcFont(.caption)
                            .monospacedDigit()
                            .foregroundStyle(palette.textMuted)
                    }
                }
            }

            Text(descriptionText)
                .hcFont(.meta)
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)

            VStack(spacing: 10) {
                if prefersQuickLookPrimary {
                    Button {
                        HCHaptics.light()
                        onQuickLook()
                    } label: {
                        Label("系统预览（QuickLook）", systemImage: "eye")
                            .frame(maxWidth: 260, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                } else {
                    Button {
                        HCHaptics.light()
                        onSave()
                    } label: {
                        Label("保存文件", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: 260, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)

                    Button {
                        HCHaptics.light()
                        onQuickLook()
                    } label: {
                        Label("尝试系统预览", systemImage: "eye")
                            .frame(maxWidth: 260, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Unified footer action bar for `WorkspaceFilePreview`.
struct WorkspaceFileBottomBar: View {
    let localURL: URL?
    let busy: Bool
    let onDownload: () -> Void
    let onQuickLook: (URL) -> Void
    let onSave: (URL) -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let localURL {
                Button {
                    HCHaptics.light()
                    onQuickLook(localURL)
                } label: {
                    Label("系统预览", systemImage: "eye")
                        .frame(minHeight: 44)
                }
                .disabled(busy)

                Spacer(minLength: 0)

                Button {
                    HCHaptics.selection()
                    onSave(localURL)
                } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                        .frame(minHeight: 44)
                }
                .disabled(busy)

                ShareLink(item: localURL) {
                    Label("分享", systemImage: "square.and.arrow.up")
                        .frame(minHeight: 44)
                }
                .disabled(busy)
            } else {
                Button {
                    HCHaptics.selection()
                    onDownload()
                } label: {
                    Label("下载文件", systemImage: "arrow.down.to.line")
                        .frame(minHeight: 44)
                }
                .disabled(busy)

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal)
    }
}
