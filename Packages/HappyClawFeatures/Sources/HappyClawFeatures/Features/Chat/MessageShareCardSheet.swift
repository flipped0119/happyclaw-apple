import SwiftUI
import HappyClawChatUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

/// "分享回复": the reply drawn as a card image, previewed exactly as it exports, with copy,
/// share and save. Desktop-style 720 pt card by default (widened for tables and code), phone
/// width on request; light by default or following the app's appearance.
struct HCMessageShareCardSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var appPalette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale

    let message: ChatMessage
    let workspaceName: String
    let modelName: String?
    var sessionName: String? = nil

    private static let styleDefaultsKey = "hc.shareCard.style"
    private static let followsAppearanceDefaultsKey = "hc.shareCard.followsAppearance"

    @State private var styleRaw: String = UserDefaults.standard.string(forKey: Self.styleDefaultsKey) ?? HCShareCardLayout.Style.wide.rawValue
    @State private var followsAppearance: Bool = UserDefaults.standard.bool(forKey: Self.followsAppearanceDefaultsKey)
    @State private var showMetadata = true
    @State private var fitsWidth = true
    @State private var images: [Int: HCShareCardImage]?
    @State private var cachedMermaid: (key: String, diagrams: [Int: HCMermaidRenderedDiagram])?
    @State private var document: HCShareCardDocument?
    @State private var cardSize: CGSize = .zero
    @State private var export: Export?
    @State private var failure: String?
    @State private var savePanelShown = false

    private struct Export {
        let png: Data
        let transfer: HCShareableImageTransfer
        let pixelSize: CGSize
    }

    private var style: HCShareCardLayout.Style { HCShareCardLayout.Style(rawValue: styleRaw) ?? .wide }
    private var dark: Bool { followsAppearance && appPalette.isDark }
    private var renderKey: String {
        Self.renderKey(style: styleRaw, dark: dark, showMetadata: showMetadata, palette: appPalette)
    }
    private var fitsCard: Bool { HCShareCardLayout.fitsCard(message.content) }

    private var header: HCShareCardHeader {
        let title = message.isFromMe
            ? (message.senderName.isEmpty ? "HappyClaw" : message.senderName)
            : (message.isWorkItemInputReport ? "后台任务回报" : (store.currentUser?.displayName ?? "我"))
        let place = [workspaceName, sessionName ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        return HCShareCardHeader(
            title: title,
            subtitle: place.isEmpty ? nil : place,
            timestamp: showMetadata ? LocalDateTimeFormatter.string(from: message.timestamp) : nil,
            model: showMetadata && message.isFromMe ? modelName : nil
        )
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                preview
                controls
            }
            .navigationTitle("分享回复")
            .toolbarTitleDisplayMode(.inline)
            .toolbar { HCSheetClose(doneOnMac: true) { dismiss() } }
            .task(id: renderKey) { await render() }
            .onChange(of: styleRaw) { _, value in
                UserDefaults.standard.set(value, forKey: Self.styleDefaultsKey)
            }
            .onChange(of: followsAppearance) { _, value in
                UserDefaults.standard.set(value, forKey: Self.followsAppearanceDefaultsKey)
            }
            .onChange(of: store.loginGeneration) { _, _ in dismiss() }
            .fileExporter(isPresented: $savePanelShown, item: export?.transfer, contentTypes: [.png],
                          defaultFilename: "HappyClaw 回复") { result in
                if case .failure = result { store.showToast("保存图片失败") }
            }
        }
        .presentationDetents([.large])
        .hcAdaptiveSheetFrame(minWidth: 560, idealWidth: 820, minHeight: 560, idealHeight: 760)
    }

    // MARK: Preview

    private var preview: some View {
        GeometryReader { proxy in
            ScrollView(fitsWidth ? .vertical : [.vertical, .horizontal]) {
                if !fitsCard {
                    tooLongNotice
                        .frame(width: proxy.size.width, height: max(200, proxy.size.height))
                } else if let document, cardSize.width > 0 {
                    let scale = fitsWidth ? min(1, max(0.1, (proxy.size.width - 24) / cardSize.width)) : 1
                    // The same view the image is drawn from, scaled to fit: the preview is the export.
                    HCShareCardView(document: document)
                        .scaleEffect(scale, anchor: .topLeading)
                        .frame(width: cardSize.width * scale, height: cardSize.height * scale, alignment: .topLeading)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: .black.opacity(appPalette.isDark ? 0.4 : 0.12), radius: 10, y: 4)
                        .padding(12)
                        .frame(minWidth: proxy.size.width)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Self.previewLabel(content: message.content, pixelSize: export?.pixelSize))
                } else {
                    ProgressView("正在排版…")
                        .frame(width: proxy.size.width, height: max(200, proxy.size.height))
                }
            }
            .background(appPalette.canvas)
        }
    }

    private var tooLongNotice: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.largeTitle)
                .foregroundStyle(appPalette.textMuted)
            Text(Self.tooLongNotice(bytes: message.content.utf8.count))
                .font(.subheadline)
                .foregroundStyle(appPalette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .accessibilityElement(children: .combine)
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Picker("版式", selection: $styleRaw) {
                    ForEach(HCShareCardLayout.Style.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                Picker("外观", selection: $followsAppearance) {
                    Text("浅色").tag(false)
                    Text("跟随外观").tag(true)
                }
                .pickerStyle(.segmented)
            }
            HStack {
                Toggle("显示时间与模型", isOn: $showMetadata)
                    .tint(appPalette.accent)
                Button(fitsWidth ? "实际大小" : "适合宽度", systemImage: fitsWidth ? "plus.magnifyingglass" : "arrow.down.right.and.arrow.up.left") {
                    fitsWidth.toggle()
                }
                .labelStyle(.iconOnly)
                .accessibilityLabel(fitsWidth ? "按实际大小预览" : "按宽度适配预览")
                .frame(minWidth: 44, minHeight: 44)
            }
            .font(.subheadline)
            .foregroundStyle(appPalette.textPrimary)
            status
            actionButtons
            ReplyExportActions(content: message.content)
        }
        .padding(16)
        .background(appPalette.surface)
        .overlay(alignment: .top) { Divider().overlay(appPalette.border.opacity(0.55)) }
    }

    @ViewBuilder
    private var status: some View {
        if let failure {
            Label(failure, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(appPalette.danger)
        } else if !fitsCard {
            EmptyView()
        } else if let export {
            Text("\(Int(export.pixelSize.width)) × \(Int(export.pixelSize.height)) 像素 · \(ByteCountFormatter.string(fromByteCount: Int64(export.png.count), countStyle: .file))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(appPalette.textMuted)
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在生成图片…").font(.caption).foregroundStyle(appPalette.textMuted)
            }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            Button {
                guard let export else { return }
                if HCChatImageShareHelper.copyImageDataToPasteboard(export.png) {
                    HCHaptics.success()
                    store.showToast("已复制卡片图片到剪贴板")
                } else {
                    store.showToast("复制图片失败")
                }
            } label: {
                Label("复制", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button {
                guard let export else { return }
                if HCPhotoLibrarySaver.isSupported {
                    let png = export.png
                    Task { await HCPhotoLibrarySaver.saveOnce(key: "share-card:" + message.id, toast: store.showToast) { (png, false) } }
                } else {
                    savePanelShown = true
                }
            } label: {
                Label("保存", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            if let export {
                ShareLink(item: export.transfer, preview: SharePreview("来自 HappyClaw 的分享")) {
                    Label("分享", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(appPalette.onAccent)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {} label: {
                    Label("分享", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .tint(appPalette.accent)
        .disabled(export == nil)
        .frame(minHeight: 44)
    }

    // MARK: Rendering

    private func render() async {
        export = nil
        failure = nil
        // Too long to draw: the preview says so and only the Markdown export is offered.
        guard fitsCard else { return }
        let theme = HCShareCardTheme(appPalette: appPalette, dark: dark)
        let parsedBlocks = MarkdownReader.parse(message.content)
        let mermaidKey = "\(style.rawValue)|\(HCMermaidTheme.from(tokens: theme.tokens).cacheSignature)"
        let needsImages = (images == nil)
        let needsMermaid = !HCShareCardMermaidLoader.mermaidRequests(in: parsedBlocks).isEmpty
            && cachedMermaid?.key != mermaidKey

        if needsImages || needsMermaid {
            let sessionKey = message.chatJid
            async let loadedImages: [Int: HCShareCardImage]? = needsImages
                ? HCShareCardImageLoader.loadUnlessCancelled {
                    await HCShareCardImageLoader.load(blocks: parsedBlocks, sessionKey: sessionKey, store: store)
                }
                : nil
            async let loadedMermaid: [Int: HCMermaidRenderedDiagram]? = needsMermaid
                ? HCShareCardMermaidLoader.loadUnlessCancelled {
                    await HCShareCardMermaidLoader.load(blocks: parsedBlocks, theme: theme, style: style)
                }
                : nil

            let (nextImages, nextMermaid) = await (loadedImages, loadedMermaid)
            if needsImages {
                guard let nextImages else { return }
                images = nextImages
            }
            if needsMermaid {
                guard let nextMermaid else { return }
                cachedMermaid = (mermaidKey, nextMermaid)
            }
        }
        guard !Task.isCancelled else { return }
        let activeMermaid = cachedMermaid?.key == mermaidKey ? (cachedMermaid?.diagrams ?? [:]) : [:]
        let laidOut = HCShareCardDocument.make(content: message.content, header: header, theme: theme,
                                               style: style, images: images ?? [:],
                                               mermaidDiagrams: activeMermaid)
        document = laidOut
        cardSize = HCShareCardMeasure.size(of: HCShareCardView(document: laidOut), width: laidOut.cardWidth, scale: displayScale)
        // Let the preview show before the bands are drawn.
        await Task.yield()
        do {
            let result = try await HCShareCardExporter.export(laidOut)
            guard !Task.isCancelled else { return }
            let name = (HCChatImageShareHelper.contentScopedFileName(
                identity: "card:\(message.chatJid):\(message.id):\(renderKey)", ext: "png"
            ) as NSString).deletingPathExtension
            let pixelSize = CGSize(width: result.plan.pixelWidth, height: result.plan.pixelHeight)
            export = Export(png: result.png,
                            transfer: HCShareableImageTransfer(data: result.png, format: .png, suggestedName: name),
                            pixelSize: pixelSize)
            AccessibilityNotification.Announcement(Self.exportAnnouncement(pixelSize: pixelSize, clipped: laidOut.bodyClipped)).post()
        } catch is CancellationError {
            return
        } catch {
            failure = "生成图片失败，请重试或导出 Markdown"
        }
    }
}

// MARK: - Text and keys (pure, unit-tested)

extension HCMessageShareCardSheet {
    /// Everything the drawn card depends on besides the message: a change re-renders it.
    nonisolated static func renderKey(style: String, dark: Bool, showMetadata: Bool, palette: HappyClawPalette) -> String {
        [style, String(dark), String(showMetadata), palette.scheme.rawValue, palette.fontFamily.rawValue,
         String(palette.codeFontSize), String(palette.useAnthropicSerif), palette.brandAccentPreset.rawValue,
         palette.assistantIconStyle.rawValue].joined(separator: "|")
    }

    /// Characters of the reply read out with the preview.
    nonisolated static let previewExcerptLength = 40

    /// The preview's VoiceOver label: the start of the reply as plain text and, once exported,
    /// the image's size.
    nonisolated static func previewLabel(content: String, pixelSize: CGSize?) -> String {
        let excerpt = plainExcerpt(content, length: previewExcerptLength)
        var label = "分享图片预览"
        if !excerpt.isEmpty { label += "：" + excerpt }
        if let pixelSize { label += "，" + pixelDescription(pixelSize) }
        return label
    }

    nonisolated static func exportAnnouncement(pixelSize: CGSize, clipped: Bool) -> String {
        "分享图片已生成，" + pixelDescription(pixelSize) + (clipped ? "，只包含回复的前面部分" : "")
    }

    nonisolated static func tooLongNotice(bytes: Int) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        return "回复过长（\(size)），无法生成图片。\n请用下方「导出 Markdown」分享完整内容。"
    }

    nonisolated static func pixelDescription(_ size: CGSize) -> String {
        "\(Int(size.width)) × \(Int(size.height)) 像素"
    }

    /// The first `length` characters of the reply's text, Markdown markers removed.
    nonisolated static func plainExcerpt(_ content: String, length: Int) -> String {
        // Only the start is parsed: the excerpt never needs more.
        let head = String(content.prefix(length * 8))
        var words: [String] = []
        for block in MarkdownReader.parse(head) {
            let raw: String
            switch block {
            case .heading(_, _, let text), .paragraph(_, let text), .bullet(_, let text),
                 .numbered(_, _, let text), .task(_, _, let text), .blockquote(_, let text), .alert(_, _, let text): raw = text
            case .details(_, let summary, let body): raw = summary.isEmpty ? body : "\(summary) \(body)"
            case .table(_, let headers, _, _): raw = headers.joined(separator: " ")
            case .codeBlock(_, _, let code): raw = code
            case .math(_, let source): raw = source
            case .image(_, let alt, _): raw = alt
            case .divider: raw = ""
            }
            let plain = InlineMarkdown.attributed(raw, cacheResult: false).map { String($0.characters) } ?? raw
            let collapsed = plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !collapsed.isEmpty { words.append(collapsed) }
            if words.joined(separator: " ").count >= length { break }
        }
        let text = words.joined(separator: " ")
        return text.count > length ? String(text.prefix(length)) + "…" : text
    }
}
