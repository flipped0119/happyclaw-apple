import CryptoKit
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawSession

/// Thumbnail for a Markdown `![alt](source)` block; tapping opens the shared image lightbox.
struct MarkdownImageView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.markdownImageSessionKey) private var sessionKey
    let alt: String
    let source: MarkdownImageSource

    private enum Phase { case loading, awaitingConsent(String), loaded(Data, ChatBitmap, slot: String), failed(String), unsupported(String) }
    @State private var phase: Phase = .loading
    /// Remote images wait for a tap: auto-loading would let any URL in a reply track the reader.
    /// Consent is bound to the exact image it was given for: a reused view whose block now
    /// points at another URL must ask again.
    @State private var approvedIdentity: String?
    private var remoteAllowed: Bool { approvedIdentity == identity }
    @State private var attempt = 0
    @State private var presented: LoadedImage?

    struct LoadedImage: Identifiable {
        let data: Data
        let bitmap: ChatBitmap
        let identity: String
        let saveKey: String
        var id: String { identity }
    }

    private var identity: String {
        switch source {
        case .remote(let url): url.absoluteString
        case .workspace(let path): "workspace:" + path
        }
    }

    var body: some View {
        content
            .task(id: identity + "|" + (sessionKey ?? "") + (remoteAllowed ? "|allowed" : "") + "|\(attempt)") { await load() }
            .onChange(of: identity) { attempt = 0 }
            .hcImageViewerCover(item: $presented) { item in
                MarkdownImageLightboxView(data: item.data, bitmap: item.bitmap, identity: item.identity, saveKey: item.saveKey, alt: alt)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loaded(let data, let bitmap, let slot):
            Button {
                HCHaptics.light()
                presented = LoadedImage(data: data, bitmap: bitmap, identity: identity, saveKey: "md:" + slot)
            } label: {
                bitmap.image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 280, maxHeight: 280, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.75)
                    )
            }
            .buttonStyle(HCTactileButtonStyle(.thumbnail))
            .contextMenu {
                Button {
                    if HCChatImageShareHelper.copyImageDataToPasteboard(data) {
                        HCHaptics.success(); store.showToast("已复制图片到剪贴板")
                    } else { store.showToast("复制图片失败") }
                } label: { Label("复制图片", systemImage: "doc.on.doc") }
                if HCPhotoLibrarySaver.isSupported {
                    Button {
                        Task { await HCPhotoLibrarySaver.saveOnce(key: "md:" + slot, toast: store.showToast) { (data, false) } }
                    } label: { Label("保存到相册", systemImage: "square.and.arrow.down") }
                }
                ShareLink(item: MarkdownImageLightboxView.transfer(data: data, identity: identity),
                          preview: SharePreview("HappyClaw 图片")) {
                    Label("分享图片", systemImage: "square.and.arrow.up")
                }
            }
            .accessibilityLabel(alt.isEmpty ? "查看图片" : alt)
        case .loading:
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surface.opacity(0.6))
                .frame(width: 160, height: 110)
                .overlay(ProgressView().controlSize(.small))
                .accessibilityLabel("正在加载图片")
        case .awaitingConsent(let host):
            Button {
                approvedIdentity = identity
            } label: {
                Label("点击加载外部图片 · " + host, systemImage: "photo")
                    .font(.footnote)
                    .foregroundStyle(palette.textMuted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(alt.isEmpty ? "加载外部图片" : "加载外部图片：" + alt)
        case .unsupported(let reason):
            Label(alt.isEmpty ? reason : alt + " · " + reason, systemImage: "photo.badge.exclamationmark")
                .font(.footnote)
                .foregroundStyle(palette.textMuted)
        case .failed(let reason):
            Button { attempt += 1 } label: {
                Label((alt.isEmpty ? reason : alt + " · " + reason) + " · 点击重试", systemImage: "photo.badge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(palette.textMuted)
            }
            .buttonStyle(.plain)
        }
    }

    private var phaseIsLoaded: Bool { if case .loaded = phase { true } else { false } }

    private func load() async {
        guard let images = store.accountSession?.markdownImageStore else { phase = .failed("图片无法加载"); return }
        let slot = (sessionKey ?? "") + "|" + identity
        // A decoded or byte-cache hit means this URL was already approved in this account
        // session, so it shows without asking again; keep both keys URL-derived for that reason.
        if case .remote(let url) = source, !remoteAllowed, images.decoded(forKey: slot) == nil,
           images.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) == nil {
            guard MarkdownImageStore.allowsRemoteURL(url) else { phase = .unsupported("出于安全考虑，只加载公网 https 地址的图片"); return }
            phase = .awaitingConsent(url.host() ?? url.absoluteString)
            return
        }
        if case .workspace(let path) = source, !MarkdownImageStore.isImagePath(path) {
            phase = .unsupported("不是图片文件"); return
        }
        if let restored = images.decoded(forKey: slot) {
            phase = .loaded(restored.data, restored.bitmap, slot: slot)
            // Shown from cache without a fresh tap: never contact the remote host again on our own.
            if case .remote = source, !remoteAllowed { return }
        } else {
            let alreadyShown: Bool
            if case .loaded(_, _, let shown) = phase { alreadyShown = shown == slot } else { alreadyShown = false }
            if !alreadyShown { phase = .loading }
        }
        guard let data = await images.load(source, sessionKey: sessionKey, for: store) else {
            // A failed refresh keeps a still-valid image that was restored for this slot.
            if !Task.isCancelled, !phaseIsLoaded { phase = .failed("图片无法加载") }
            return
        }
        // Unchanged bytes: the shown bitmap is still right, so skip hashing and decoding again.
        if case .loaded(let shownData, _, let shown) = phase, shown == slot, shownData.count == data.count, shownData == data { return }
        let bitmap = await OffMainWork.run(priority: .userInitiated) {
            // Content-addressed so a regenerated file at the same path never reuses a stale bitmap.
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return ChatImageCodec.bitmap(from: data, cacheKey: "md:" + digest, maxDimension: 2048)
        }
        guard !Task.isCancelled else { return }
        guard let bitmap else { phase = .failed("图片格式不受支持"); return }
        images.storeDecoded(.init(data: data, bitmap: bitmap), forKey: slot)
        phase = .loaded(data, bitmap, slot: slot)
    }
}

struct MarkdownImageLightboxView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let data: Data
    let bitmap: ChatBitmap
    let identity: String
    /// Session-scoped (same path in two sessions is two different images).
    let saveKey: String
    let alt: String

    static func isPNG(_ data: Data) -> Bool { data.starts(with: [0x89, 0x50, 0x4E, 0x47]) }

    static func transfer(data: Data, identity: String) -> HCShareableImageTransfer {
        let ext = isPNG(data) ? "png" : "jpg"
        let file = HCChatImageShareHelper.contentScopedFileName(identity: "markdown:" + identity, ext: ext)
        let name = file.hasSuffix("." + ext) ? String(file.dropLast(ext.count + 1)) : file
        return HCShareableImageTransfer(data: data, isPNG: ext == "png", suggestedName: name)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            HCZoomableLightboxImage(image: bitmap.image)
            HStack {
                if !alt.isEmpty {
                    Text(alt)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
                Spacer()
                HStack(spacing: 10) {
                    Button {
                        if HCChatImageShareHelper.copyImageDataToPasteboard(data) {
                            HCHaptics.success(); store.showToast("已复制图片到剪贴板")
                        } else { store.showToast("复制图片失败") }
                    } label: { HCLightboxIconLabel(systemName: "doc.on.doc") }
                    .buttonStyle(HCTactileButtonStyle(.icon))
                    .accessibilityLabel("复制图片")

                    if HCPhotoLibrarySaver.isSupported {
                        Button {
                            Task { await HCPhotoLibrarySaver.saveOnce(key: saveKey, toast: store.showToast) { (data, false) } }
                        } label: { HCLightboxIconLabel(systemName: "square.and.arrow.down") }
                        .buttonStyle(HCTactileButtonStyle(.icon))
                        .accessibilityLabel("保存到相册")
                    }

                    ShareLink(item: Self.transfer(data: data, identity: identity), preview: SharePreview("HappyClaw 图片")) {
                        HCLightboxIconLabel(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("分享图片")

                    Button {
                        HCHaptics.light()
                        dismiss()
                    } label: { HCLightboxIconLabel(systemName: "xmark") }
                    .buttonStyle(HCTactileButtonStyle(.icon))
                    .accessibilityLabel("关闭图片预览")
                }
            }
            .padding(16)
        }
    }
}

extension EnvironmentValues {
    /// Session address of the message whose Markdown is rendered; relative image paths resolve
    /// against that session's workspace instead of whatever session is currently selected.
    @Entry var markdownImageSessionKey: String? = nil
}
