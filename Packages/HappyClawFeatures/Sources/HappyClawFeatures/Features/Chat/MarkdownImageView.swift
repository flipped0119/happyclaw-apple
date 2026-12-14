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
    @Environment(\.markdownImageBaseDirectory) private var baseDirectory
    @Environment(\.chatImagePreviewHandler) private var imagePreviewHandler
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

    /// Resolves relative workspace paths against the enclosing Markdown document's directory when set.
    private var resolvedSource: MarkdownImageSource {
        guard case .workspace(let path) = source,
              let base = baseDirectory?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
              !base.isEmpty,
              !path.hasPrefix(base + "/") else { return source }
        if let combined = MarkdownImageSource.resolve(base + "/" + path) {
            return combined
        }
        return source
    }

    private var identity: String {
        switch resolvedSource {
        case .remote(let url): url.absoluteString
        case .workspace(let path): "workspace:" + path
        }
    }

    var body: some View {
        let accountToken = store.accountSession.map { String(describing: $0.id) } ?? "none"
        content
            .task(id: slot + "|" + accountToken + "|" + store.loginGeneration.uuidString + (remoteAllowed ? "|allowed" : "") + "|\(attempt)") {
                await load()
            }
            .onChange(of: slot) {
                phase = .loading
                attempt = 0
                presented = nil
            }
            .hcImageViewerCover(item: $presented) { item in
                MarkdownImageLightboxView(data: item.data, bitmap: item.bitmap, identity: item.identity, saveKey: item.saveKey, alt: alt)
            }
    }

    private var slot: String { (sessionKey ?? "") + "|" + identity }

    /// The phase to draw now. While the stored phase is still `.loading` (a freshly built or
    /// recycled row) the decision is made synchronously from the account caches, so the row's
    /// first frame already has its final height instead of growing once `.task` finishes.
    private var displayPhase: Phase {
        if case .loaded(_, _, let shown) = phase, shown == slot { return phase }
        let isLoading: Bool
        if case .loading = phase { isLoading = true } else { isLoading = false }
        guard let images = store.accountSession?.markdownImageStore else { return phase }
        switch images.firstFrame(resolvedSource, slot: slot, remoteApproved: remoteAllowed) {
        case .restored(let hit): return .loaded(hit.data, hit.bitmap, slot: slot)
        case .askConsent(let host): return isLoading ? .awaitingConsent(host) : phase
        case .unsupported(let reason): return isLoading ? .unsupported(reason) : phase
        case .loading: return phase
        }
    }

    @ViewBuilder
    private var content: some View {
        switch displayPhase {
        case .loaded(let data, let bitmap, let slot):
            Button {
                HCHaptics.light()
                let saveKey = "md:" + slot
                if let imagePreviewHandler {
                    imagePreviewHandler.present(.markdown(
                        data: data,
                        bitmap: bitmap,
                        identity: identity,
                        saveKey: saveKey,
                        alt: alt
                    ))
                } else {
                    presented = LoadedImage(data: data, bitmap: bitmap, identity: identity, saveKey: saveKey)
                }
            } label: {
                bitmap.image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: Self.thumbnailMaxSide, maxHeight: Self.thumbnailMaxSide, alignment: .leading)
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
            placeholder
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

    /// Reserves the loaded thumbnail's exact frame when this slot's image size is known (the
    /// bitmap was evicted but its size was recorded), so the row does not jump when it arrives.
    @ViewBuilder
    private var placeholder: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        if let size = store.accountSession?.markdownImageStore.pixelSize(forKey: slot),
           let ratio = Self.placeholderAspectRatio(pixelSize: size) {
            shape.fill(palette.surface.opacity(0.6))
                .aspectRatio(ratio, contentMode: .fit)
                .frame(maxWidth: Self.thumbnailMaxSide, maxHeight: Self.thumbnailMaxSide, alignment: .leading)
        } else {
            shape.fill(palette.surface.opacity(0.6))
                .frame(width: 160, height: 110)
        }
    }

    static let thumbnailMaxSide: CGFloat = 280

    /// Width / height of a known image, or nil when the size is unusable.
    static func placeholderAspectRatio(pixelSize: CGSize) -> CGFloat? {
        guard pixelSize.width > 0, pixelSize.height > 0, pixelSize.width.isFinite, pixelSize.height.isFinite else { return nil }
        return pixelSize.width / pixelSize.height
    }

    private var phaseIsLoaded: Bool { if case .loaded = phase { true } else { false } }

    private func load() async {
        guard let images = store.accountSession?.markdownImageStore else { phase = .failed("图片无法加载"); return }
        let slot = self.slot
        let effectiveSource = self.resolvedSource
        // A decoded or byte-cache hit means this URL was already approved in this account
        // session, so it shows without asking again; keep both keys URL-derived for that reason.
        let cachedBytes: Bool
        if case .remote(let url) = effectiveSource {
            cachedBytes = images.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) != nil
        } else { cachedBytes = false }
        switch MarkdownImageStore.loadGate(effectiveSource, remoteApproved: remoteAllowed,
                                           hasDecoded: images.decoded(forKey: slot) != nil, hasCachedBytes: cachedBytes) {
        case .askConsent(let host): phase = .awaitingConsent(host); return
        case .unsupported(let reason): phase = .unsupported(reason); return
        case .proceed: break
        }
        if let restored = images.decoded(forKey: slot) {
            phase = .loaded(restored.data, restored.bitmap, slot: slot)
            // Shown from cache without a fresh tap: never contact the remote host again on our own.
            if !MarkdownImageStore.refreshesAfterRestore(effectiveSource, remoteApproved: remoteAllowed) { return }
        } else {
            let alreadyShown: Bool
            if case .loaded(_, _, let shown) = phase { alreadyShown = shown == slot } else { alreadyShown = false }
            if !alreadyShown { phase = .loading }
        }
        var fetched = await images.load(effectiveSource, sessionKey: sessionKey, for: store)
        // If a subdirectory document referenced a workspace-root path (e.g. `![a](/assets/a.png)` or
        // a `customCwd` absolute path), fall back from `baseDirectory + path` to the unprefixed source.
        if fetched == nil, effectiveSource != source, !Task.isCancelled {
            fetched = await images.load(source, sessionKey: sessionKey, for: store)
        }
        guard let data = fetched else {
            // A failed refresh keeps a still-valid image that was restored for this slot.
            if !Task.isCancelled, !phaseIsLoaded { phase = .failed("图片无法加载") }
            return
        }
        // Unchanged bytes: the shown bitmap is still right, so skip hashing and decoding again.
        if case .loaded(let shownData, _, let shown) = phase, shown == slot, shownData.count == data.count, shownData == data { return }
        // Decoded bitmaps live only in the store's account-scoped cache (no second shared copy).
        let bitmap = await OffMainWork.run(priority: .userInitiated) {
            ChatImageCodec.bitmap(from: data, cacheKey: nil, maxDimension: 2048)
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

    static func transfer(data: Data, identity: String) -> HCShareableImageTransfer {
        let format = HCShareableImageTransfer.Format.sniff(data)
        let ext = format.fileExtension
        let file = HCChatImageShareHelper.contentScopedFileName(identity: "markdown:" + identity, ext: ext)
        let name = file.hasSuffix("." + ext) ? String(file.dropLast(ext.count + 1)) : file
        return HCShareableImageTransfer(data: data, format: format, suggestedName: name)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            HCZoomableLightboxImage(image: bitmap.image)
        }
        .hcLightboxChrome(status: alt.isEmpty ? nil : .caption(alt), dismiss: { HCHaptics.light(); dismiss() }) {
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
        }
        .onChange(of: store.loginGeneration) { _, _ in dismiss() }
    }
}

extension EnvironmentValues {
    /// Session address of the message whose Markdown is rendered; relative image paths resolve
    /// against that session's workspace instead of whatever session is currently selected.
    @Entry var markdownImageSessionKey: String? = nil
    /// Enclosing subdirectory of a Markdown file being previewed (e.g. `docs` for `docs/guide.md`).
    @Entry var markdownImageBaseDirectory: String? = nil
}
