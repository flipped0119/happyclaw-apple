import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Lazy Transferable Image Export (Zero Body I/O, Zero Cross-Message Temp File Collisions)

/// Lazy, in-memory `Transferable` wrapper for sharing chat images or rendered message cards.
/// Performs ZERO base64 decoding and ZERO disk writes while SwiftUI evaluates `body` or builds
/// `.contextMenu`; bytes are decoded strictly on demand when the user taps Share, eliminating both
/// scrolling jank and cross-message shared temp-file overwrites.
struct HCShareableImageTransfer: Transferable, Sendable {
    enum Source: Sendable {
        case rawData(Data)
        case base64(String)
    }

    /// Image container formats shared with their own content type, so a GIF stays animated
    /// and WebP / HEIC are not mislabelled as JPEG.
    enum Format: String, Sendable, CaseIterable {
        case png, jpeg, gif, webp, heic, heif, avif

        var fileExtension: String { self == .jpeg ? "jpg" : rawValue }

        var contentType: UTType {
            switch self {
            case .png: .png
            case .jpeg: .jpeg
            case .gif: .gif
            case .webp: .webP
            case .heic: .heic
            case .heif: .heif
            case .avif: Self.avifType
            }
        }

        static let avifType = UTType("public.avif") ?? .image

        /// Format from the leading magic bytes; anything unrecognised is shared as JPEG.
        static func sniff(_ data: Data) -> Format {
            let b = [UInt8](data.prefix(12))
            if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .png }
            if b.starts(with: Array("GIF8".utf8)) { return .gif }
            if b.count >= 12, b[0..<4].elementsEqual("RIFF".utf8), b[8..<12].elementsEqual("WEBP".utf8) { return .webp }
            if b.count >= 12, b[4..<8].elementsEqual("ftyp".utf8) {
                switch String(decoding: b[8..<12], as: UTF8.self) {
                case "heic", "heix", "hevc", "hevx": return .heic
                case "avif", "avis": return .avif
                case "mif1", "msf1", "heim", "heis":
                    // Many AVIF files use a generic major brand and list `avif` among the compatible brands.
                    let head = [UInt8](data.prefix(64))
                    let boxSize = head.count >= 4 ? Int(head[0]) << 24 | Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3]) : 0
                    let end = min(boxSize, head.count)
                    var i = 16
                    while i + 4 <= end {
                        let brand = String(decoding: head[i..<i + 4], as: UTF8.self)
                        if brand == "avif" || brand == "avis" { return .avif }
                        i += 4
                    }
                    return .heif
                default: break
                }
            }
            return .jpeg
        }

        static func fromMimeType(_ mimeType: String?) -> Format {
            let mime = mimeType?.lowercased() ?? ""
            return allCases.first { mime.contains($0.rawValue) } ?? .jpeg
        }
    }

    let source: Source
    let format: Format
    let suggestedName: String
    var isPNG: Bool { format == .png }

    init(data: Data, format: Format, suggestedName: String = "HappyClaw-Image") {
        self.source = .rawData(data)
        self.format = format
        self.suggestedName = suggestedName
    }

    init(data: Data, isPNG: Bool = true, suggestedName: String = "HappyClaw-Image") {
        self.init(data: data, format: isPNG ? .png : .jpeg, suggestedName: suggestedName)
    }

    init(base64: String, mimeType: String?, suggestedName: String = "HappyClaw-Image") {
        self.source = .base64(base64)
        self.format = Format.fromMimeType(mimeType)
        self.suggestedName = suggestedName
    }

    func resolveData() -> Data {
        switch source {
        case let .rawData(data):
            return data
        case let .base64(encoded):
            return Data(base64Encoded: encoded) ?? Data()
        }
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.resolveData() }
            .exportingCondition { $0.format == .png }
            .suggestedFileName { "\($0.suggestedName).png" }
        DataRepresentation(exportedContentType: .gif) { $0.resolveData() }
            .exportingCondition { $0.format == .gif }
            .suggestedFileName { "\($0.suggestedName).gif" }
        DataRepresentation(exportedContentType: .webP) { $0.resolveData() }
            .exportingCondition { $0.format == .webp }
            .suggestedFileName { "\($0.suggestedName).webp" }
        DataRepresentation(exportedContentType: .heic) { $0.resolveData() }
            .exportingCondition { $0.format == .heic }
            .suggestedFileName { "\($0.suggestedName).heic" }
        DataRepresentation(exportedContentType: .heif) { $0.resolveData() }
            .exportingCondition { $0.format == .heif }
            .suggestedFileName { "\($0.suggestedName).heif" }
        DataRepresentation(exportedContentType: Format.avifType) { $0.resolveData() }
            .exportingCondition { $0.format == .avif }
            .suggestedFileName { "\($0.suggestedName).avif" }
        DataRepresentation(exportedContentType: .jpeg) { $0.resolveData() }
            .exportingCondition { $0.format == .jpeg }
            .suggestedFileName { "\($0.suggestedName).jpg" }
    }
}

// MARK: - Pure Unseen Bottom Message Counter (Ignores Prepended Older Pages)

/// Computes how many genuinely NEW messages were appended after `previousTailId`.
/// Prepending older history pages (e.g. `loadOlderMessages`) keeps the same tail ID and returns 0.
enum HCUnseenMessageCounter {
    static func appendedCount(previousTailId: String?, messages: [ChatMessage]) -> Int {
        guard let previousTailId, !messages.isEmpty else { return 0 }
        guard let prevIndex = messages.lastIndex(where: { $0.id == previousTailId }) else {
            return 0
        }
        return max(0, messages.count - 1 - prevIndex)
    }
}

// MARK: - Shared Image Export & Clipboard Helper (Reusable Fixed Temp Path)

@MainActor
enum HCChatImageShareHelper {
    /// Copies raw image bytes onto the system clipboard (UIKit `UIPasteboard` / AppKit `NSPasteboard`).
    @discardableResult
    static func copyImageDataToPasteboard(_ data: Data) -> Bool {
        #if canImport(UIKit)
        guard let image = UIImage(data: data) else { return false }
        UIPasteboard.general.image = image
        return true
        #elseif canImport(AppKit)
        guard let image = NSImage(data: data) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([image])
        #else
        return false
        #endif
    }

    /// Produces a deterministic, collision-resistant filename scoped to the exact message + attachment identity
    /// (SHA-256 prefix) so two different messages' attachment #0 can never overwrite each other.
    nonisolated static func contentScopedFileName(identity: String, ext: String) -> String {
        let digest = SHA256.hash(data: Data(identity.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let safeExt = ext.replacingOccurrences(of: "/", with: "")
        return "HappyClaw-\(hex).\(safeExt)"
    }
}

// MARK: - Mew / Telegram Style Precision Free Text Selection Sheet (Native UITextView / NSTextView)

/// Unlike SwiftUI `Text.textSelection(.enabled)` (which only supports whole-paragraph copy on iOS),
/// this wraps native read-only `UITextView` / `NSTextView` so users can drag selection handles to highlight
/// any exact substring, look up, translate, or copy just like Mew and Telegram.
struct HCSelectableTextSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    let title: String
    let text: String

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "text.cursor")
                        .font(.caption)
                        .foregroundStyle(palette.accent)
                    Text("长按或拖动光标手柄，精准选中任意字句复制、查找或翻译")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(palette.surface)
                .overlay(alignment: .bottom) {
                    Divider().overlay(palette.border.opacity(0.5))
                }

                HCPlatformSelectableTextView(text: text, palette: palette)
                    .background(palette.canvas)
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose(doneOnMac: true) { dismiss() }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        #if os(iOS)
                        UIPasteboard.general.string = text
                        #elseif os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        #endif
                        HCHaptics.success()
                        store.showToast("已复制全文")
                    } label: {
                        Label("复制全文", systemImage: "doc.on.doc")
                    }
                }
            }
        }
        .onChange(of: store.loginGeneration) { _, _ in dismiss() }
        .presentationDetents([.medium, .large])
        .hcAdaptiveSheetFrame(minWidth: 480, idealWidth: 560, minHeight: 400, idealHeight: 540)
    }
}

#if canImport(UIKit)
private struct HCPlatformSelectableTextView: UIViewRepresentable {
    let text: String
    let palette: HappyClawPalette

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 16, left: 14, bottom: 24, right: 14)
        tv.dataDetectorTypes = [.link]
        tv.adjustsFontForContentSizeCategory = true
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
        let baseSize = CGFloat(16 * palette.textSize.multiplier)
        let font: UIFont = {
            switch palette.fontFamily {
            case .serif:
                if let desc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body).withDesign(.serif) {
                    return UIFont(descriptor: desc, size: baseSize)
                }
            case .rounded:
                if let desc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body).withDesign(.rounded) {
                    return UIFont(descriptor: desc, size: baseSize)
                }
            case .mono:
                return UIFont.monospacedSystemFont(ofSize: max(13, baseSize - 1), weight: .regular)
            case .system:
                break
            }
            return UIFont.systemFont(ofSize: baseSize)
        }()
        uiView.font = font
        uiView.textColor = UIColor(palette.textPrimary)
        uiView.tintColor = UIColor(palette.accent)
    }
}
#elseif canImport(AppKit)
private struct HCPlatformSelectableTextView: NSViewRepresentable {
    let text: String
    let palette: HappyClawPalette

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.isSelectable = true
            tv.drawsBackground = false
            tv.textContainerInset = NSSize(width: 16, height: 16)
            tv.isAutomaticLinkDetectionEnabled = true
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let tv = nsView.documentView as? NSTextView else { return }
        if tv.string != text {
            tv.string = text
        }
        tv.font = NSFont.systemFont(ofSize: CGFloat(15 * palette.textSize.multiplier))
        tv.textColor = NSColor(palette.textPrimary)
    }
}
#endif

// MARK: - Mew-Style Message Share Card Sheet (Long-Press "分享为图片")

/// Names shown on a share card, read from the store when the share button is pressed: the row
/// itself reads no store state while rendering (#114 3.3).
struct MessageShareCardContext: Identifiable {
    let id = UUID()
    let workspaceName: String
    let modelName: String?

    @MainActor
    init(store: AppStore, scene: SceneSession? = nil) {
        workspaceName = (scene?.selectedWorkspace ?? store.selectedWorkspace)?.name ?? "HappyClaw"
        modelName = (scene?.activeModelSummary ?? store.activeModelSummary).model
    }
}

/// Size limits for the exported share card (pure, unit-tested).
enum HCShareCardExportGeometry {
    /// Tallest card body kept before cutting with a fade; keeps ImageRenderer memory bounded.
    static let maxBodyHeight: CGFloat = 6_000
    /// Preferred export scale on iOS.
    static let preferredScale: CGFloat = 3
    /// Pixel budget for one exported bitmap (width * height * scale²).
    static let maxPixels: CGFloat = 14_000_000

    /// Largest scale <= `preferred` whose bitmap stays within `maxPixels`, never below 1.
    static func exportScale(
        width: CGFloat,
        height: CGFloat,
        preferred: CGFloat = preferredScale,
        maxPixels: CGFloat = maxPixels
    ) -> CGFloat {
        let area = width * height
        guard area > 0, preferred > 1 else { return max(1, preferred) }
        guard area * preferred * preferred > maxPixels else { return preferred }
        return max(1, min(preferred, (maxPixels / area).squareRoot()))
    }
}

/// Renders a single chat message into a high-resolution, theme-styled card PNG inspired by Mew's
/// signature share-as-image sheet, with one-tap ShareSheet export and clipboard image copy.
struct HCMessageShareCardSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var appPalette
    @Environment(\.dismiss) private var dismiss

    let message: ChatMessage
    let workspaceName: String
    let modelName: String?

    @State private var showMetadataFooter = true
    @State private var renderedPNGData: Data?
    @State private var shareTransfer: HCShareableImageTransfer?
    @State private var bodyHeight: CGFloat = 0

    /// The card always uses the light variant of the user's theme, in preview and export alike.
    private var palette: HappyClawPalette {
        HappyClawPalette(
            scheme: appPalette.scheme,
            isDark: false,
            useAnthropicSerif: appPalette.useAnthropicSerif,
            fontFamily: appPalette.fontFamily,
            textSize: appPalette.textSize,
            wrapsCodeLines: true,
            codeFontSize: appPalette.codeFontSize,
            brandAccentPreset: appPalette.brandAccentPreset,
            assistantIconStyle: appPalette.assistantIconStyle,
            systemTextScale: appPalette.systemTextScale,
            reduceGlassEffects: true
        )
    }

    private var isTruncated: Bool { bodyHeight > HCShareCardExportGeometry.maxBodyHeight }

    /// Same Markdown view as the chat page, in its non-interactive export mode
    /// (wrapped code blocks, stacked table rows, no UIKit-backed views).
    private var markdownBody: some View {
        MarkdownProseText(content: message.content, allowSelection: false, exportMode: true)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Card header
            HStack(spacing: 10) {
                HCBrandMark(size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(message.isFromMe ? (message.senderName.isEmpty ? "HappyClaw" : message.senderName) : (store.currentUser?.displayName ?? "我"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text(workspaceName)
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                }
                Spacer(minLength: 8)
                Text("HappyClaw")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(palette.accentSoft))
            }

            Divider().overlay(palette.border.opacity(0.55))

            // Message body, cut at a fixed height with a fade so huge replies stay renderable.
            markdownBody
                .frame(maxHeight: HCShareCardExportGeometry.maxBodyHeight, alignment: .top)
                .clipped()
                .overlay(alignment: .bottom) {
                    if isTruncated {
                        LinearGradient(
                            colors: [palette.surface.opacity(0), palette.surface],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 96)
                        .allowsHitTesting(false)
                    }
                }

            Divider().overlay(palette.border.opacity(0.45))
            HStack(spacing: 6) {
                HCBrandMark(size: 14)
                Text("来自 HappyClaw")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Spacer(minLength: 0)
            }
            if showMetadataFooter {
                HStack(spacing: 6) {
                    if let modelName, !modelName.isEmpty {
                        Text(modelName)
                            .font(.caption2.monospaced())
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(LocalDateTimeFormatter.string(from: message.timestamp))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(palette.textMuted)
                }
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.8)
                )
        )
        .padding(18)
        .background(
            LinearGradient(
                colors: [palette.canvas, palette.accentSoft.opacity(0.55)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .frame(width: 390)
        .environment(\.hcPalette, palette)
        .environment(\.colorScheme, .light)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    cardContent
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .shadow(color: Color.black.opacity(appPalette.isDark ? 0.35 : 0.10), radius: 14, y: 6)
                        .padding(.vertical, 16)
                        .frame(maxWidth: .infinity)
                }
                .background(appPalette.canvas)

                VStack(spacing: 10) {
                    ReplyExportActions(content: message.content)
                    Toggle("显示模型与时间落款", isOn: $showMetadataFooter)
                        .font(.subheadline)
                        .foregroundStyle(appPalette.textPrimary)
                        .tint(appPalette.accent)
                        .onChange(of: showMetadataFooter) { _, _ in
                            renderShareCardPNG()
                        }

                    HStack(spacing: 12) {
                        Button {
                            if renderedPNGData == nil { renderShareCardPNG() }
                            if let data = renderedPNGData, HCChatImageShareHelper.copyImageDataToPasteboard(data) {
                                HCHaptics.success()
                                store.showToast("已复制卡片图片到剪贴板")
                            } else {
                                store.showToast("复制图片失败")
                            }
                        } label: {
                            Label("复制图片", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity)
                                .foregroundStyle(appPalette.textPrimary)
                        }
                        .buttonStyle(.bordered)
                        .tint(appPalette.textSecondary)

                        if let shareTransfer {
                            ShareLink(
                                item: shareTransfer,
                                preview: SharePreview("来自 HappyClaw 的分享")
                            ) {
                                Label("分享图片", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                                    .foregroundStyle(appPalette.onAccent)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(appPalette.accent)
                        } else {
                            Button {
                                renderShareCardPNG()
                            } label: {
                                Label("生成分享图片", systemImage: "photo")
                                    .frame(maxWidth: .infinity)
                                    .foregroundStyle(appPalette.onAccent)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(appPalette.accent)
                        }
                    }
                }
                .padding(16)
                .background(appPalette.surface)
                .overlay(alignment: .top) {
                    Divider().overlay(appPalette.border.opacity(0.55))
                }
            }
            .navigationTitle("分享回复")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose(doneOnMac: true) { dismiss() }
            }
            .onAppear {
                renderShareCardPNG()
            }
            .onChange(of: isTruncated) { _, _ in
                // The fade depends on the measured body height; re-export once it is known.
                renderShareCardPNG()
            }
            .onChange(of: store.loginGeneration) { _, _ in dismiss() }
        }
        .presentationDetents([.large])
        .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 540, idealHeight: 680)
    }

    private func renderShareCardPNG() {
        let renderer = ImageRenderer(content: cardContent)
        // Measure at 1x first, then pick the largest scale within the pixel budget.
        renderer.scale = 1
        let measured = renderer.cgImage.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        func applyScale(preferred: CGFloat) {
            renderer.scale = HCShareCardExportGeometry.exportScale(
                width: measured.width, height: measured.height, preferred: preferred
            )
        }
        let scopedName = HCChatImageShareHelper.contentScopedFileName(
            identity: "card:\(message.chatJid):\(message.id):\(showMetadataFooter)",
            ext: "png"
        ).replacingOccurrences(of: ".png", with: "")
        #if os(iOS)
        applyScale(preferred: HCShareCardExportGeometry.preferredScale)
        if let uiImage = renderer.uiImage, let png = uiImage.pngData() {
            renderedPNGData = png
            shareTransfer = HCShareableImageTransfer(data: png, isPNG: true, suggestedName: scopedName)
        }
        #elseif os(macOS)
        applyScale(preferred: 2)
        if let nsImage = renderer.nsImage,
           let tiff = nsImage.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            renderedPNGData = png
            shareTransfer = HCShareableImageTransfer(data: png, isPNG: true, suggestedName: scopedName)
        }
        #endif
    }
}
