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

    /// Exports table content as a clean GFM pipe table, preserving column alignments when provided.
    public static func exportMarkdown(
        headers: [String],
        rows: [[String]],
        alignments: [MarkdownTableAlignment] = []
    ) -> String {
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

        let separators = (0 ..< colCount).map { idx in
            idx < alignments.count ? alignments[idx].markdownSeparator : "---"
        }

        var lines: [String] = []
        let effectiveHeaders = headers.isEmpty ? Array(repeating: "", count: colCount) : headers
        lines.append(formatRow(effectiveHeaders))
        lines.append("| " + separators.joined(separator: " | ") + " |")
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

    /// Exports table content as RFC 4180 CSV (quotes cells containing `,`, `"`, `\n`, or `\r`).
    public static func exportCSV(headers: [String], rows: [[String]]) -> String {
        let colCount = HCMarkdownTablePolicy.columnCount(headers: headers, rows: rows)
        guard colCount > 0 else { return "" }

        func escapeCSVCell(_ raw: String) -> String {
            let rewritten = HCMarkdownInlineHTML.rewrite(raw, inTable: false)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespaces)
            let needsQuotes = rewritten.contains(",") || rewritten.contains("\"") || rewritten.contains("\n")
            guard needsQuotes else { return rewritten }
            let doubled = rewritten.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(doubled)\""
        }

        func formatRow(_ cells: [String]) -> String {
            (0 ..< colCount).map { idx in
                idx < cells.count ? escapeCSVCell(cells[idx]) : ""
            }.joined(separator: ",")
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

    /// Plain readable text for single-cell copy.
    public static func plainCellCopyText(_ raw: String) -> String {
        let rewritten = HCMarkdownInlineHTML.rewrite(raw, inTable: true)
        if let attr = InlineMarkdown.attributed(rewritten, cacheResult: true) {
            return String(attr.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func alignment(at column: Int, in alignments: [MarkdownTableAlignment]) -> MarkdownTableAlignment {
        column >= 0 && column < alignments.count ? alignments[column] : .leading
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
    public let alignments: [MarkdownTableAlignment]
    public var allowFullscreen: Bool = true
    @ViewBuilder public let content: () -> TableContent
    @State private var showingFullscreen = false

    public init(
        headers: [String],
        rows: [[String]],
        alignments: [MarkdownTableAlignment] = [],
        allowFullscreen: Bool = true,
        @ViewBuilder content: @escaping () -> TableContent
    ) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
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
            HCMarkdownTableFullscreenSheet(headers: headers, rows: rows, alignments: alignments)
        }
    }
}

// MARK: - Natural Column Width Cache & Row-Level Column Lines

/// Reference-type measurement cache (Alma `FullTable.Read` parity) so toolbar feedback state
/// changes or window rotations never re-measure up to 200 rows.
@MainActor
public final class HCFullscreenTableWidthCache {
    public struct Key: Equatable {
        public let headers: [String]
        public let rows: [[String]]
        public let dynamicTypeSize: DynamicTypeSize
    }

    private var cachedKey: Key?
    private var cachedWidths: [CGFloat] = []
    public private(set) var measurementCount = 0

    public init() {}

    public func widths(
        for key: Key,
        measure: () -> [CGFloat]
    ) -> [CGFloat] {
        if cachedKey == key {
            return cachedWidths
        }
        let computed = measure()
        cachedKey = key
        cachedWidths = computed
        measurementCount += 1
        return computed
    }
}

/// Draws pixel-snapped continuous vertical column dividers spanning the full row height (Alma
/// `FullTable.ColumnLines` parity) so tall wrapped cells never leave vertical line gaps.
private struct HCFullscreenTableColumnLines: Shape {
    let widths: [CGFloat]
    let scale: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX
        let safeScale = max(1, scale)
        for w in widths.dropLast() {
            x += w
            let from = ((x - 0.5) * safeScale).rounded() / safeScale
            let to = (x * safeScale).rounded() / safeScale
            let lineWidth = max(1.0 / safeScale, to - from)
            path.addRect(CGRect(x: from, y: rect.minY, width: lineWidth, height: rect.height))
        }
        return path
    }
}

/// Isolated toolbar copy menu leaf so toggling `copiedKind` never invalidates the 200-row table grid.
private struct HCFullscreenTableCopyMenu: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let headers: [String]
    let rows: [[String]]
    let alignments: [MarkdownTableAlignment]

    @State private var copiedKind: CopyKind?
    @State private var copyResetTask: Task<Void, Never>?

    private enum CopyKind {
        case markdown
        case tsv
        case csv
    }

    var body: some View {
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
            Button {
                copy(kind: .csv)
            } label: {
                Label("复制 CSV（逗号分隔）", systemImage: "doc.plaintext")
            }
        } label: {
            Label(
                copiedKind == nil ? "复制" : "已复制",
                systemImage: copiedKind == nil ? "doc.on.doc" : "checkmark"
            )
        }
        .accessibilityLabel("复制表格")
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copiedKind = nil
        }
    }

    private func copy(kind: CopyKind) {
        let payload = switch kind {
        case .markdown:
            HCMarkdownTableFullscreenPolicy.exportMarkdown(headers: headers, rows: rows, alignments: alignments)
        case .tsv:
            HCMarkdownTableFullscreenPolicy.exportTSV(headers: headers, rows: rows)
        case .csv:
            HCMarkdownTableFullscreenPolicy.exportCSV(headers: headers, rows: rows)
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
}

// MARK: - Fullscreen Table Sheet

/// Full-size Markdown table reader with sticky header, surplus column width distribution,
/// column alignments, continuous row-level vertical rules, cached natural column widths,
/// single-cell copy, Markdown / TSV / CSV copy actions, and native `HCSheetClose`.
public struct HCMarkdownTableFullscreenSheet: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.dismiss) private var dismiss

    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [MarkdownTableAlignment]

    @State private var widthCache = HCFullscreenTableWidthCache()

    public init(headers: [String], rows: [[String]], alignments: [MarkdownTableAlignment] = []) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
    }

    private var columnCount: Int {
        HCMarkdownTablePolicy.columnCount(headers: headers, rows: rows)
    }

    private var naturalColumnWidths: [CGFloat] {
        widthCache.widths(
            for: .init(headers: headers, rows: rows, dynamicTypeSize: dynamicTypeSize)
        ) {
            Self.measureNaturalWidths(
                headers: headers,
                rows: rows,
                columnCount: columnCount,
                dynamicTypeSize: dynamicTypeSize
            )
        }
    }

    private func frameAlignment(for column: Int) -> Alignment {
        switch HCMarkdownTableFullscreenPolicy.alignment(at: column, in: alignments) {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func textAlignment(for column: Int) -> TextAlignment {
        switch HCMarkdownTableFullscreenPolicy.alignment(at: column, in: alignments) {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func stackAlignment(for column: Int) -> HorizontalAlignment {
        switch HCMarkdownTableFullscreenPolicy.alignment(at: column, in: alignments) {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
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
                    HCFullscreenTableCopyMenu(headers: headers, rows: rows, alignments: alignments)
                }
            }
        }
        .presentationDetents([.large])
        .hcAdaptiveSheetFrame(minWidth: 560, idealWidth: 880, minHeight: 480, idealHeight: 680)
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
                fullscreenCellView(raw: raw, column: col, isHeader: isHeader)
                    .padding(.horizontal, HCMarkdownTableFullscreenPolicy.cellHorizontalPadding)
                    .padding(.vertical, HCMarkdownTableFullscreenPolicy.cellVerticalPadding)
                    .frame(width: widths[col], alignment: frameAlignment(for: col))
                    .contentShape(Rectangle())
                    .contextMenu {
                        let copyText = HCMarkdownTableFullscreenPolicy.plainCellCopyText(raw)
                        if !copyText.isEmpty {
                            Button {
                                HCClipboard.copy(copyText)
                                HCHaptics.success()
                                chatUIHost?.showToast("已复制单元格")
                            } label: {
                                Label("复制单元格", systemImage: "doc.on.doc")
                            }
                        }
                    }
            }
        }
        .frame(minHeight: isHeader ? 42 : 38, alignment: .leading)
        .background(background)
        .overlay {
            HCFullscreenTableColumnLines(widths: widths, scale: displayScale)
                .fill(palette.border.opacity(0.35))
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(palette.border.opacity(isHeader ? 0.9 : 0.55))
                .frame(height: isHeader ? 1 : 0.5)
        }
    }

    @ViewBuilder
    private func fullscreenCellView(raw: String, column: Int, isHeader: Bool) -> some View {
        let extracted = MarkdownImageExtractor.extract(from: raw)
        if extracted.images.isEmpty {
            fullscreenCellText(raw, column: column, isHeader: isHeader)
        } else {
            VStack(alignment: stackAlignment(for: column), spacing: 6) {
                if !extracted.cleanedText.isEmpty {
                    fullscreenCellText(extracted.cleanedText, column: column, isHeader: isHeader)
                }
                ForEach(Array(extracted.images.enumerated()), id: \.offset) { _, img in
                    MarkdownImageView(alt: img.alt, source: img.source, displayStyle: .tableCell)
                }
            }
        }
    }

    private func fullscreenCellText(_ raw: String, column: Int, isHeader: Bool) -> some View {
        let normalized = HCMarkdownInlineHTML.rewrite(raw, inTable: true)
        let styled = HCFormulaMetrics.stylingInlineCodeSpans(
            ChatPlainLinkDetector.linkedInlineMarkdown(normalized, cacheResult: true),
            palette: palette
        )
        return Text(styled)
            .hcFont(isHeader ? .section : .meta, weight: isHeader ? .semibold : .regular)
            .foregroundStyle(palette.textPrimary)
            .multilineTextAlignment(textAlignment(for: column))
            .lineSpacing(3)
            .textSelection(.enabled)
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
