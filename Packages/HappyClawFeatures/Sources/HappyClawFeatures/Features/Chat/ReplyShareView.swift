import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct HighlightedCodeText: View {
    @Environment(\.hcPalette) private var palette
    let code: String
    let language: String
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
    var body: some View { Text(attributed).textSelection(.enabled) }
}

struct MarkdownBrowserLink: View {
    let url: URL?
    var body: some View {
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
struct MarkdownSourceFallback: View {
    let source: String
    let title: String
    let browserURL: URL?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.bold())
            ScrollView(.horizontal) { Text(source).font(.system(.callout, design: .monospaced)).textSelection(.enabled) }
            Button("复制源码", systemImage: "doc.on.doc") { HCClipboard.copy(source) }.frame(minHeight: 44)
            MarkdownBrowserLink(url: browserURL)
        }
    }
}

/// Share one reply as a real .md attachment or a rendered PNG. No network or third-party renderer.
struct ReplyShareView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hcPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    let content: String
    @State private var markdownURL: URL?
    @State private var imageURL: URL?
    @State private var error: String?
    @State private var rendering = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let error { Text(error).foregroundStyle(.red) }
                    if let markdownURL {
                        ShareLink(item: markdownURL) { Label("分享 Markdown 文本", systemImage: "doc.text") }.frame(minHeight: 44)
                    }
                    if let imageURL {
                        ShareLink(item: imageURL) { Label("分享回复图片", systemImage: "photo") }.frame(minHeight: 44)
                    } else {
                        Button(rendering ? "正在生成图片…" : "生成回复图片", systemImage: "photo") { Task { await renderImage() } }.frame(minHeight: 44).disabled(markdownURL == nil || rendering)
                    }
                    Text("图片适合较短回复；长文请分享 Markdown，避免图片过大。代码和表格在图片中自动换行。")
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    MarkdownProseText(content: content)
                }.padding()
            }
            .navigationTitle("分享回复")
            .toolbar { HCSheetClose { dismiss() } }
            .task { await prepareMarkdown() }
            .onChange(of: store.loginGeneration) { _, _ in dismiss() }

        }
    }
    private func prepareMarkdown() async {
        let generation = store.loginGeneration
        do {
            let file = try await Task.detached(priority: .userInitiated) {
                try ShareFiles.write(Data(content.utf8), name: "HappyClaw回复.md")
            }.value
            guard store.isCurrentGeneration(generation) else { return }
            markdownURL = file
        } catch {
            guard store.isCurrentGeneration(generation) else { return }
            self.error = "生成 Markdown 失败：\(error.localizedDescription)"
        }
    }
    private func renderImage() async {
        guard !rendering else { return }
        rendering = true
        defer { rendering = false }
        let dark = colorScheme == .dark
        let generation = store.loginGeneration
        do {
            let file = try await Task.detached(priority: .userInitiated) {
                let data = try ReplyImageEncoder.png(content: content, dark: dark)
                return try ShareFiles.write(data, name: "HappyClaw回复.png")
            }.value
            guard store.isCurrentGeneration(generation) else { return }
            imageURL = file; error = nil
        } catch {
            guard store.isCurrentGeneration(generation) else { return }
            self.error = "生成图片失败：\(error.localizedDescription)"
        }
    }

}

struct NativeMarkdownTable: View {
    @Environment(\.hcPalette) private var palette
    let headers: [String]
    let rows: [[String]]
    let exportMode: Bool
    var body: some View {
        if exportMode { exportRows }
        else { ScrollView(.horizontal) { grid } }
    }
    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                    cell(header).bold().padding(10).frame(minWidth: 88, alignment: .leading)
                }
            }.background(palette.surface)
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, cells in
                GridRow {
                    ForEach(Array(cells.enumerated()), id: \.offset) { _, value in
                        cell(value).padding(10).frame(minWidth: 88, alignment: .leading)
                    }
                }.background(rowIndex.isMultiple(of: 2) ? Color.clear : palette.surface.opacity(0.4))
            }
        }.font(.caption)
    }
    private var exportRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { column, header in
                        HStack(alignment: .top) {
                            cell(header).bold().frame(width: 140, alignment: .leading)
                            cell(column < row.count ? row[column] : "").frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.padding(10).background(palette.surface)
            }
            if rows.isEmpty { cell(headers.joined(separator: " | ")) }
        }
    }
    private func cell(_ value: String) -> Text {
        let attributed = try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return Text(attributed ?? AttributedString(value))
    }
}
