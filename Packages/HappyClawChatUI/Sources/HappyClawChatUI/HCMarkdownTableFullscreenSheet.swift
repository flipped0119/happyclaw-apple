import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Fullscreen Table Policy (Surplus Distribution & Export)

/// Pure layout and export helpers for `HCMarkdownTableFullscreenSheet` (Alma `FullTable` parity).
public enum HCMarkdownTableFullscreenPolicy {
    public static let minimumColumnWidth: CGFloat = 88
    public static let minimumImageColumnWidth: CGFloat = 156
    public static let maximumColumnWidth: CGFloat = 360
    public static let cellHorizontalPadding: CGFloat = 14
    public static let cellVerticalPadding: CGFloat = 10

    /// Clamps each column's natural width into `[minimumColumnWidth, maximumColumnWidth]` and
    /// distributes any leftover horizontal room evenly across all columns so narrow tables fill
    /// the sheet cleanly while wide tables preserve horizontal scrolling.
    public static func distributedColumnWidths(
        naturalWidths: [CGFloat],
        availableWidth: CGFloat
    ) -> [CGFloat] {
        guard !naturalWidths.isEmpty else { return [] }
        let clamped = naturalWidths.map { raw -> CGFloat in
            guard raw.isFinite, raw > 0 else { return minimumColumnWidth }
            return min(maximumColumnWidth, max(minimumColumnWidth, ceil(raw)))
        }
        let total = clamped.reduce(0, +)
        guard availableWidth.isFinite, availableWidth > total else {
            return clamped
        }
        let extraPerColumn = (availableWidth - total) / CGFloat(clamped.count)
        return clamped.map { $0 + extraPerColumn }
    }

    /// Exports table content as a clean GFM pipe table.
    public static func exportMarkdown(headers: [String], rows: [[String]]) -> String {
        let colCount = HCMarkdownTablePolicy.columnCount(headers: headers, rows: rows)
        guard colCount > 0 else { return "" }

        func escapeCell(_ raw: String) -> String {
            raw
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "<br>")
                .replacingOccurrences(of: "|", with: "\\|")
                .trimmingCharacters(in: .whitespaces)
        }

        func formatRow(_ cells: [String]) -> String {
            let padded = (0 ..< colCount).map { idx in
                idx < cells.count ? escapeCell(cells[idx]) : ""
            }
            return "| " + padded.joined(separator: " | ") + " |"
        }

        var lines: [String] = []
        let effectiveHeaders = headers.isEmpty ? Array(repeating: "", count: colCount) : headers
        lines.append(formatRow(effectiveHeaders))
        lines.append("| " + Array(repeating: "---", count: colCount).joined(separator: " | ") + " |")
        for row in rows {
            lines.append(formatRow(row))
        }
        return lines.joined(separator: "\n")
    }

    /// Exports table content as tab-separated values (paste-ready for Numbers / Excel / Sheets).
    public static func exportTSV(headers: [String], rows: [[String]]) -> String {
        let colCount = HCMarkdownTablePolicy.columnCount(headers: headers, rows: rows)
        guard colCount > 0 else { return "" }

        func cleanCell(_ raw: String) -> String {
            HCMarkdownInlineHTML.rewrite(raw, inTable: true)
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
        }

        func formatRow(_ cells: [String]) -> String {
            (0 ..< colCount).map { idx in
                idx < cells.count ? cleanCell(cells[idx]) : ""
            }.joined(separator: "\t")
        }

        var lines: [String] = []
        if !headers.isEmpty {
            lines.append(formatRow(headers))
        }
        for row in rows {
            lines.append(formatRow(row))
        }
        return lines.joined(separator: "\n")
    }

    public static func summaryLabel(headers: [String], rows: [[String]]) -> String {
        let cols = HCMarkdownTablePolicy.columnCount(headers: headers, rows: rows)
        return "\(rows.count) 行 · \(cols) 列"
    }
}

// MARK: - Inline Table Container with Restrained Top-Right Expand Button

/// Wraps an inline Markdown table with a restrained top-right `.buttonStyle(.borderless)` expand
/// icon button (`arrow.up.left.and.arrow.down.right`) that opens `HCMarkdownTableFullscreenSheet`.
public struct HCMarkdownExpandableTableContainer<TableContent: View>: View {
    @Environment(\.hcPalette) private var palette
    public let headers: [String]
    public let rows: [[String]]
    public var allowFullscreen: Bool = true
    @ViewBuilder public let content: () -> TableContent
    @State private var showingFullscreen = false

    public init(
        headers: [String],
        rows: [[String]],
        allowFullscreen: Bool = true,
        @ViewBuilder content: @escaping () -> TableContent
    ) {
        self.headers = headers
        self.rows = rows
        self.allowFullscreen = allowFullscreen
        self.content = content
    }

    private var canExpand: Bool {
        allowFullscreen && HCMarkdownTablePolicy.hasRenderableColumns(headers: headers, rows: rows)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if canExpand {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Button {
                        HCHaptics.light()
                        showingFullscreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .hcScaledFont(size: 12, weight: .medium)
                            .foregroundStyle(palette.textMuted)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, -6)
                    .accessibilityLabel("全屏查看表格")
                }
            }
            content()
        }
        .sheet(isPresented: $showingFullscreen) {
            HCMarkdownTableFullscreenSheet(headers: headers, rows: rows)
        }
    }
}

// MARK: - Fullscreen Table Sheet

/// Full-size Markdown table reader with sticky header, surplus column width distribution,
/// Markdown / TSV copy actions, and native `HCSheetClose`.
public struct HCMarkdownTableFullscreenSheet: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    public let headers: [String]
    public let rows: [[String]]

    @State private var copiedKind: CopyKind?
    @State private var copyResetTask: Task<Void, Never>?

    private enum CopyKind {
        case markdown
        case tsv
    }

    public init(headers: [String], rows: [[String]]) {
        self.headers = headers
        self.rows = rows
    }

    private var columnCount: Int {
        HCMarkdownTablePolicy.columnCount(headers: headers, rows: rows)
    }

    private var naturalColumnWidths: [CGFloat] {
        Self.measureNaturalWidths(
            headers: headers,
            rows: rows,
            columnCount: columnCount,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    public var body: some View {
        let natural = naturalColumnWidths
        NavigationStack {
            GeometryReader { proxy in
                let widths = HCMarkdownTableFullscreenPolicy.distributedColumnWidths(
                    naturalWidths: natural,
                    availableWidth: proxy.size.width
                )
                let totalWidth = widths.reduce(0, +)
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, cells in
                                tableRowView(
                                    cells: cells,
                                    widths: widths,
                                    isHeader: false,
                                    isStriped: !rowIndex.isMultiple(of: 2)
                                )
                            }
                        } header: {
                            if !headers.isEmpty {
                                tableRowView(
                                    cells: headers,
                                    widths: widths,
                                    isHeader: true,
                                    isStriped: false
                                )
                            }
                        }
                    }
                    .frame(width: max(totalWidth, proxy.size.width), alignment: .leading)
                }
                .background(palette.canvas)
            }
            .navigationTitle("表格 · \(HCMarkdownTableFullscreenPolicy.summaryLabel(headers: headers, rows: rows))")
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose(doneOnMac: true) { dismiss() }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            copy(kind: .markdown)
                        } label: {
                            Label("复制 Markdown", systemImage: "doc.on.doc")
                        }
                        Button {
                            copy(kind: .tsv)
                        } label: {
                            Label("复制 TSV（表格数据）", systemImage: "tablecells")
                        }
                    } label: {
                        Label(
                            copiedKind == nil ? "复制" : "已复制",
                            systemImage: copiedKind == nil ? "doc.on.doc" : "checkmark"
                        )
                    }
                    .accessibilityLabel("复制表格")
                }
            }
        }
        .presentationDetents([.large])
        .hcAdaptiveSheetFrame(minWidth: 560, idealWidth: 880, minHeight: 480, idealHeight: 680)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copiedKind = nil
        }
    }

    private func tableRowView(
        cells: [String],
        widths: [CGFloat],
        isHeader: Bool,
        isStriped: Bool
    ) -> some View {
        let background: Color = if isHeader {
            palette.surface
        } else if isStriped {
            palette.surface.opacity(0.45)
        } else {
            palette.canvas
        }
        return HStack(alignment: .top, spacing: 0) {
            ForEach(0 ..< widths.count, id: \.self) { col in
                let raw = col < cells.count ? cells[col] : ""
                fullscreenCellView(raw: raw, isHeader: isHeader)
                    .padding(.horizontal, HCMarkdownTableFullscreenPolicy.cellHorizontalPadding)
                    .padding(.vertical, HCMarkdownTableFullscreenPolicy.cellVerticalPadding)
                    .frame(width: widths[col], alignment: .leading)
                    .overlay(alignment: .trailing) {
                        if col + 1 < widths.count {
                            Rectangle()
                                .fill(palette.border.opacity(0.35))
                                .frame(width: 0.5)
                        }
                    }
            }
        }
        .frame(minHeight: isHeader ? 42 : 38, alignment: .leading)
        .background(background)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(palette.border.opacity(isHeader ? 0.9 : 0.55))
                .frame(height: isHeader ? 1 : 0.5)
        }
    }

    @ViewBuilder
    private func fullscreenCellView(raw: String, isHeader: Bool) -> some View {
        let extracted = MarkdownImageExtractor.extract(from: raw)
        if extracted.images.isEmpty {
            fullscreenCellText(raw, isHeader: isHeader)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if !extracted.cleanedText.isEmpty {
                    fullscreenCellText(extracted.cleanedText, isHeader: isHeader)
                }
                ForEach(Array(extracted.images.enumerated()), id: \.offset) { _, img in
                    MarkdownImageView(alt: img.alt, source: img.source, displayStyle: .tableCell)
                }
            }
        }
    }

    private func fullscreenCellText(_ raw: String, isHeader: Bool) -> some View {
        let normalized = HCMarkdownInlineHTML.rewrite(raw, inTable: true)
        return Text(ChatPlainLinkDetector.linkedInlineMarkdown(normalized, cacheResult: true))
            .hcFont(isHeader ? .section : .meta, weight: isHeader ? .semibold : .regular)
            .foregroundStyle(palette.textPrimary)
            .lineSpacing(3)
            .textSelection(.enabled)
    }

    private func copy(kind: CopyKind) {
        let payload = switch kind {
        case .markdown:
            HCMarkdownTableFullscreenPolicy.exportMarkdown(headers: headers, rows: rows)
        case .tsv:
            HCMarkdownTableFullscreenPolicy.exportTSV(headers: headers, rows: rows)
        }
        HCClipboard.copy(payload)
        HCHaptics.success()
        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
            copiedKind = kind
        }
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                copiedKind = nil
            }
        }
    }

    private static func measureNaturalWidths(
        headers: [String],
        rows: [[String]],
        columnCount: Int,
        dynamicTypeSize: DynamicTypeSize
    ) -> [CGFloat] {
        guard columnCount > 0 else { return [] }
        let horizontalInset = HCMarkdownTableFullscreenPolicy.cellHorizontalPadding * 2
        var widths = Array(repeating: HCMarkdownTableFullscreenPolicy.minimumColumnWidth, count: columnCount)

        #if canImport(UIKit)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let headerFont = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        let bodyFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits)
        func measure(_ text: String, isHeader: Bool) -> CGFloat {
            let plain = plainCellText(text)
            guard !plain.isEmpty else { return 0 }
            let font = isHeader ? headerFont : bodyFont
            let rect = (plain as NSString).boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font],
                context: nil
            )
            return ceil(rect.width) + horizontalInset
        }
        #elseif canImport(AppKit)
        let headerFont = NSFont.systemFont(ofSize: 13, weight: .semibold) // hc-allow-fixed-font: macOS table column width estimation
        let bodyFont = NSFont.systemFont(ofSize: 15, weight: .regular) // hc-allow-fixed-font: macOS table column width estimation
        func measure(_ text: String, isHeader: Bool) -> CGFloat {
            let plain = plainCellText(text)
            guard !plain.isEmpty else { return 0 }
            let font = isHeader ? headerFont : bodyFont
            let rect = (plain as NSString).boundingRect(
                with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            )
            return ceil(rect.width) + horizontalInset
        }
        #else
        func measure(_ text: String, isHeader: Bool) -> CGFloat {
            let plain = plainCellText(text)
            return CGFloat(plain.count) * (isHeader ? 9 : 8.5) + horizontalInset
        }
        #endif

        for (col, header) in headers.enumerated() where col < columnCount {
            var measured = measure(header, isHeader: true)
            if !MarkdownImageExtractor.extract(from: header).images.isEmpty {
                measured = max(measured, HCMarkdownTableFullscreenPolicy.minimumImageColumnWidth)
            }
            widths[col] = max(widths[col], measured)
        }
        // Sample up to 200 rows so huge tables open instantaneously without stalling the sheet transition.
        for row in rows.prefix(200) {
            for (col, cell) in row.enumerated() where col < columnCount {
                var measured = measure(cell, isHeader: false)
                if !MarkdownImageExtractor.extract(from: cell).images.isEmpty {
                    measured = max(measured, HCMarkdownTableFullscreenPolicy.minimumImageColumnWidth)
                }
                widths[col] = max(widths[col], measured)
            }
        }
        return widths
    }

    private static func plainCellText(_ raw: String) -> String {
        let rewritten = HCMarkdownInlineHTML.rewrite(raw, inTable: true)
        if let attr = InlineMarkdown.attributed(rewritten, cacheResult: true) {
            return String(attr.characters)
        }
        return rewritten
    }
}
