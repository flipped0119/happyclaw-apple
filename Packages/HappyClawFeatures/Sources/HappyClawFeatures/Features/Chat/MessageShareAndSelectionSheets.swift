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
            return Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) ?? Data()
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
    @Environment(\.openURL) private var openURL
    @State private var presentedWebPage: HCWebPage?

    let title: String
    let text: String

    private func handleLinkTap(_ url: URL) {
        switch HCLinkPolicy.action(for: url) {
        case .inApp(let webURL):
            #if canImport(UIKit) && canImport(SafariServices)
            presentedWebPage = HCWebPage(url: webURL)
            #else
            openURL(webURL)
            #endif
        case .system(let sysURL):
            openURL(sysURL)
        case .refuse:
            store.showToast("出于安全考虑，不打开这种链接")
        }
    }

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

                HCPlatformSelectableTextView(text: text, palette: palette, onOpenLink: handleLinkTap)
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
        #if canImport(UIKit) && canImport(SafariServices)
        .sheet(item: $presentedWebPage) { page in
            HCSafariView(url: page.url).ignoresSafeArea()
        }
        #endif
        .onChange(of: store.loginGeneration) { _, _ in dismiss() }
        .presentationDetents([.medium, .large])
        .hcAdaptiveSheetFrame(minWidth: 480, idealWidth: 560, minHeight: 400, idealHeight: 540)
    }
}

#if canImport(UIKit)
private struct HCPlatformSelectableTextView: UIViewRepresentable {
    let text: String
    let palette: HappyClawPalette
    let onOpenLink: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onOpenLink: onOpenLink) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 16, left: 14, bottom: 24, right: 14)
        // Explicit ChatPlainLinkDetector links avoid false-positive linking of filenames like `main.rs` or `README.md`.
        tv.dataDetectorTypes = []
        tv.adjustsFontForContentSizeCategory = true
        tv.delegate = context.coordinator
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.onOpenLink = onOpenLink
        let accentColor = UIColor(palette.accent)
        uiView.tintColor = accentColor
        uiView.linkTextAttributes = [
            .foregroundColor: accentColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        guard context.coordinator.lastText != text || context.coordinator.lastPalette != palette else { return }
        context.coordinator.lastText = text
        context.coordinator.lastPalette = palette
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
        let textColor = UIColor(palette.textPrimary)
        let attr = NSMutableAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: textColor]
        )
        for match in ChatPlainLinkDetector.matches(in: text) {
            attr.addAttributes([.link: match.url, .foregroundColor: accentColor], range: match.range)
        }
        uiView.attributedText = attr
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var onOpenLink: (URL) -> Void
        var lastText: String?
        var lastPalette: HappyClawPalette?
        init(onOpenLink: @escaping (URL) -> Void) { self.onOpenLink = onOpenLink }

        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            guard case let .link(url) = textItem.content else { return defaultAction }
            return UIAction { [weak self] _ in
                self?.onOpenLink(url)
            }
        }

        func textView(
            _ textView: UITextView,
            menuConfigurationFor textItem: UITextItem,
            defaultMenu: UIMenu
        ) -> UITextItem.MenuConfiguration? {
            guard case let .link(url) = textItem.content else {
                return UITextItem.MenuConfiguration(menu: defaultMenu)
            }
            let nsText = (textView.text ?? "") as NSString
            let words: String
            if textItem.range.location != NSNotFound,
               textItem.range.location + textItem.range.length <= nsText.length {
                words = nsText.substring(with: textItem.range)
            } else {
                words = url.absoluteString
            }
            return HCLinkPressMenu.textItemMenuConfiguration(
                url: url,
                words: words,
                from: textView,
                open: { [weak self] target in self?.onOpenLink(target) }
            )
        }
    }
}
#elseif canImport(AppKit)
private struct HCPlatformSelectableTextView: NSViewRepresentable {
    let text: String
    let palette: HappyClawPalette
    let onOpenLink: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onOpenLink: onOpenLink) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.isSelectable = true
            tv.drawsBackground = false
            tv.textContainerInset = NSSize(width: 16, height: 16)
            tv.delegate = context.coordinator
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.onOpenLink = onOpenLink
        guard let tv = nsView.documentView as? NSTextView else { return }
        let accentColor = NSColor(palette.accent)
        tv.linkTextAttributes = [
            .foregroundColor: accentColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        guard context.coordinator.lastText != text || context.coordinator.lastPalette != palette else { return }
        context.coordinator.lastText = text
        context.coordinator.lastPalette = palette
        let font = NSFont.systemFont(ofSize: CGFloat(15 * palette.textSize.multiplier))
        let textColor = NSColor(palette.textPrimary)
        let attr = NSMutableAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: textColor]
        )
        for match in ChatPlainLinkDetector.matches(in: text) {
            attr.addAttributes([.link: match.url, .foregroundColor: accentColor], range: match.range)
        }
        tv.textStorage?.setAttributedString(attr)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onOpenLink: (URL) -> Void
        var lastText: String?
        var lastPalette: HappyClawPalette?
        init(onOpenLink: @escaping (URL) -> Void) { self.onOpenLink = onOpenLink }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL? = switch link {
            case let u as URL: u
            case let s as String: URL(string: s)
            default: nil
            }
            guard let url else { return false }
            onOpenLink(url)
            return true
        }
    }
}
#endif

// MARK: - Share Card Context (the sheet is in MessageShareCardSheet.swift)

/// Names shown on a share card, read from the store when the share button is pressed: the row
/// itself reads no store state while rendering (#114 3.3).
struct MessageShareCardContext: Identifiable {
    let id = UUID()
    let workspaceName: String
    let sessionName: String?
    let modelName: String?

    @MainActor
    init(store: AppStore, scene: SceneSession? = nil) {
        workspaceName = (scene?.selectedWorkspace ?? store.selectedWorkspace)?.name ?? "HappyClaw"
        sessionName = (scene?.selectedSession ?? store.selectedSession)?.name
        modelName = (scene?.activeModelSummary ?? store.activeModelSummary).model
    }
}
