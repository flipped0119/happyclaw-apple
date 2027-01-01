import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawSession
import HappyClawFeatureSupport
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

public struct HighlightedCodeText: View {
    @Environment(\.hcPalette) private var palette
    public let code: String
    public let language: String

    public init(code: String, language: String) {
        self.code = code
        self.language = language
    }

    private var attributed: AttributedString {
        var result = AttributedString()
        for token in LightweightSyntax.tokens(code, language: language) {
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
    public var body: some View { Text(attributed).textSelection(.enabled) }
}

public struct MarkdownBrowserLink: View {
    public let url: URL?
    public var body: some View {
        if let url {
            Link(destination: url) { Label("在浏览器中查看", systemImage: "safari").font(.caption) }
                .frame(minHeight: 44).accessibilityLabel("在浏览器中打开此会话，查看公式或图表")
            Text("浏览器中需登录服务器并找到原回复；可复制源码用于其他渲染工具。")
                .font(.caption2).foregroundStyle(.secondary)
        } else {
            Text("当前以源码展示，可复制后在浏览器的公式或 Mermaid 工具中查看。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
public struct MarkdownSourceFallback: View {
    public let source: String
    public let title: String
    public let browserURL: URL?
    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.bold())
            ScrollView(.horizontal) { Text(source).font(.system(.callout, design: .monospaced)).textSelection(.enabled) }.hcExcludedFromSwipeToQuote()
            Button("复制源码", systemImage: "doc.on.doc") { HCClipboard.copy(source) }.frame(minHeight: 44)
            MarkdownBrowserLink(url: browserURL)
        }
    }
}

/// The reply as a Markdown file, offered under the share card.
public struct ReplyExportActions: View {
    @Environment(\.chatUIHost) private var chatUIHost
    public let content: String
    @State private var markdownURL: URL?
    @State private var error: String?

    public init(content: String) {
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            if let markdownURL {
                ShareLink(item: markdownURL) { Label("导出 Markdown", systemImage: "doc.text") }.frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await prepareMarkdown() }
    }
    private func prepareMarkdown() async {
        let scope = chatUIHost?.taskScope
        do {
            let file = try await OffMainWork.run(priority: .userInitiated) {
                try ShareFiles.write(Data(content.utf8), name: "HappyClaw回复.md")
            }
            guard scope?.isActive ?? !Task.isCancelled else { return }
            markdownURL = file
        } catch {
            guard scope?.isActive ?? !Task.isCancelled else { return }
            self.error = "生成 Markdown 失败：\(error.localizedDescription)"
        }
    }
}

public struct NativeMarkdownTable: View {
    @Environment(\.hcPalette) private var palette
    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [MarkdownTableAlignment]
    public let exportMode: Bool
    @State private var availableWidth: CGFloat?
    public init(headers: [String], rows: [[String]], alignments: [MarkdownTableAlignment] = [], exportMode: Bool = false) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
        self.exportMode = exportMode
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
        let columns = HCMarkdownTablePolicy.columnCount(headers: headers, rows: rows)
        if columns == 0 {
            EmptyView()
        } else if exportMode {
            exportRows
        } else {
            let widths = resolvedColumnWidths(columns: columns)
            ScrollView(.horizontal) { grid(columns: columns, widths: widths) }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .hcExcludedFromSwipeToQuote()
                .onGeometryChange(for: CGFloat?.self) { proxy in
                    HCMarkdownTablePolicy.quantizedAvailableWidth(proxy.size.width)
                } action: { newWidth in
                    guard let newWidth, newWidth != availableWidth else { return }
                    availableWidth = newWidth
                }
        }
    }
    private func resolvedColumnWidths(columns: Int) -> [CGFloat]? {
        guard let availableWidth else { return nil }
        var natural = Array(repeating: HCMarkdownTablePolicy.defaultMinimumColumnWidth, count: columns)
        func estimatedWidth(_ raw: String, bold: Bool) -> CGFloat {
            let text = HCMarkdownInlineHTML.rewrite(raw, inTable: true)
            let charWidth: CGFloat = bold ? 8.5 : 8.0
            let longestLine = text.split(whereSeparator: \.isNewline).map(\.count).max() ?? text.count
            return max(HCMarkdownTablePolicy.defaultMinimumColumnWidth, ceil(CGFloat(longestLine) * charWidth) + 20)
        }
        for (col, header) in headers.enumerated() where col < columns {
            var width = estimatedWidth(header, bold: true)
            if !MarkdownImageExtractor.extract(from: header).images.isEmpty {
                width = max(width, HCMarkdownTableFullscreenPolicy.minimumImageColumnWidth)
            }
            natural[col] = max(natural[col], width)
        }
        for row in rows.prefix(200) {
            for (col, cell) in row.enumerated() where col < columns {
                var width = estimatedWidth(cell, bold: false)
                if !MarkdownImageExtractor.extract(from: cell).images.isEmpty {
                    width = max(width, HCMarkdownTableFullscreenPolicy.minimumImageColumnWidth)
                }
                natural[col] = max(natural[col], width)
            }
        }
        let hasImages = MarkdownImageExtractor.containsImage(in: headers, rows: rows)
        return HCMarkdownTablePolicy.columnWidths(
            naturalWidths: natural,
            availableWidth: availableWidth,
            narrowestCap: hasImages ? HCMarkdownTableFullscreenPolicy.minimumImageColumnWidth : HCMarkdownTablePolicy.defaultNarrowestCap
        )
    }
    private func grid(columns: Int, widths: [CGFloat]?) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            if !headers.isEmpty {
                GridRow {
                    ForEach(0..<columns, id: \.self) { column in
                        let colWidth = widths.flatMap { column < $0.count ? $0[column] : nil }
                        cellView(column < headers.count ? headers[column] : "", column: column, isHeader: true)
                            .padding(10)
                            .frame(
                                minWidth: colWidth ?? HCMarkdownTablePolicy.defaultMinimumColumnWidth,
                                maxWidth: colWidth ?? HCMarkdownTablePolicy.defaultFallbackMaximumColumnWidth,
                                alignment: frameAlignment(for: column)
                            )
                    }
                }
                .background(palette.surface)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.border.opacity(0.85)).frame(height: 1)
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, cells in
                GridRow {
                    ForEach(0..<columns, id: \.self) { column in
                        let colWidth = widths.flatMap { column < $0.count ? $0[column] : nil }
                        cellView(column < cells.count ? cells[column] : "", column: column, isHeader: false)
                            .padding(10)
                            .frame(
                                minWidth: colWidth ?? HCMarkdownTablePolicy.defaultMinimumColumnWidth,
                                maxWidth: colWidth ?? HCMarkdownTablePolicy.defaultFallbackMaximumColumnWidth,
                                alignment: frameAlignment(for: column)
                            )
                    }
                }
                .background(rowIndex.isMultiple(of: 2) ? Color.clear : palette.surface.opacity(0.4))
                .overlay(alignment: .bottom) {
                    if rowIndex + 1 < rows.count {
                        Rectangle().fill(palette.border.opacity(0.45)).frame(height: 0.5)
                    }
                }
            }
        }.font(.caption)
    }
    private var exportRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            if headers.isEmpty {
                let fallback = HCMarkdownTablePolicy.fallbackText(headers: headers, rows: rows)
                if !fallback.isEmpty { cellText(fallback).frame(maxWidth: .infinity, alignment: .leading) }
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(headers.enumerated()), id: \.offset) { column, header in
                            HStack(alignment: .top) {
                                cellText(header).bold().frame(width: 140, alignment: .leading)
                                cellView(column < row.count ? row[column] : "", column: column, isHeader: false).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }.padding(10).background(palette.surface)
                }
                if rows.isEmpty { cellText(headers.joined(separator: " | ")) }
            }
        }
    }
    @ViewBuilder
    private func cellView(_ value: String, column: Int, isHeader: Bool) -> some View {
        let extracted = MarkdownImageExtractor.extract(from: value)
        if extracted.images.isEmpty || exportMode {
            let text = isHeader ? cellText(value).bold() : cellText(value)
            text.multilineTextAlignment(textAlignment(for: column))
        } else {
            VStack(alignment: stackAlignment(for: column), spacing: 6) {
                if !extracted.cleanedText.isEmpty {
                    let text = isHeader ? cellText(extracted.cleanedText).bold() : cellText(extracted.cleanedText)
                    text.multilineTextAlignment(textAlignment(for: column))
                }
                ForEach(Array(extracted.images.enumerated()), id: \.offset) { _, img in
                    MarkdownImageView(alt: img.alt, source: img.source, displayStyle: .tableCell)
                }
            }
        }
    }
    private func cellText(_ value: String) -> Text {
        let normalized = HCMarkdownInlineHTML.rewrite(value, inTable: true)
        let styled = HCFormulaMetrics.stylingInlineCodeSpans(
            ChatPlainLinkDetector.linkedInlineMarkdown(normalized, cacheResult: true),
            palette: palette
        )
        return Text(styled)
    }
}
