import Foundation
import SwiftUI
import UniformTypeIdentifiers
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawSession

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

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
            HCSafariView(url: page.url).ignoresSafeArea(edges: .bottom)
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

extension HCShareableImageTransfer {
    @MainActor
    init(store: AppStore, chatJid: String, messageId: String, index: Int, attachment: MessageAttachment, suggestedName: String) {
        let scope = store.taskScope
        let userEpoch = store.sharedData.messageCacheUserEpoch
        self.init(
            base64: attachment.data,
            mimeType: attachment.mimeType,
            suggestedName: suggestedName,
            isIdentityValid: { [weak store] in
                guard let store else { return false }
                return scope.isActive && store.sharedData.messageCacheUserEpoch == userEpoch
            }
        ) { [weak store] in
            guard let store, scope.isActive, store.sharedData.messageCacheUserEpoch == userEpoch else { return nil }
            return await loadOriginalAttachmentBytes(store: store, chatJid: chatJid, messageId: messageId,
                                                     index: index, attachment: attachment, expectedUserEpoch: userEpoch)
        }
    }
}
