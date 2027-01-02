import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawSession
import HappyClawFeatureSupport

/// Thumbnail for a Markdown `![alt](source)` block; tapping opens the shared image lightbox.
public struct MarkdownImageView: View {
    public enum DisplayStyle: Equatable {
        /// Standalone image in chat prose: balanced aspect-aware card with subtle border, shadow and optional caption.
        case standard
        /// Compact square tile inside a multi-image 2-column gallery.
        case gridTile
        /// Compact thumbnail inside a Markdown table cell.
        case tableCell
    }

    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.hcPalette) private var palette
    @Environment(\.markdownImageSessionKey) private var sessionKey
    @Environment(\.markdownImageBaseDirectory) private var baseDirectory
    @Environment(\.chatImagePreviewHandler) private var imagePreviewHandler
    public let alt: String
    public let source: MarkdownImageSource
    public var displayStyle: DisplayStyle = .standard

    public init(alt: String, source: MarkdownImageSource, displayStyle: DisplayStyle = .standard) {
        self.alt = alt
        self.source = source
        self.displayStyle = displayStyle
    }

    private enum Phase { case loading, awaitingConsent(String), loaded(Data, ChatBitmap, isAnimated: Bool, slot: String), failed(String), unsupported(String) }
    @State private var phase: Phase = .loading
    /// Remote images wait for a tap: auto-loading would let any URL in a reply track the reader.
    /// Consent is bound to the exact image it was given for: a reused view whose block now
    /// points at another URL must ask again.
    @State private var approvedIdentity: String?
    private var remoteAllowed: Bool { approvedIdentity == identity }
    @State private var attempt = 0
    @State private var presented: LoadedImage?

    public struct LoadedImage: Identifiable {
        public let data: Data
        public let bitmap: ChatBitmap
        public let identity: String
        public let saveKey: String
        public var id: String { identity }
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

    public var body: some View {
        let accountToken = chatUIHost?.accountToken ?? "none"
        let generationToken = chatUIHost?.loginGeneration.uuidString ?? "none"
        content
            .task(id: slot + "|" + accountToken + "|" + generationToken + (remoteAllowed ? "|allowed" : "") + "|\(attempt)") {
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
        if case .loaded(_, _, _, let shown) = phase, shown == slot { return phase }
        let isLoading: Bool
        if case .loading = phase { isLoading = true } else { isLoading = false }
        guard let images = chatUIHost?.markdownImageStore else { return phase }
        switch images.firstFrame(resolvedSource, slot: slot, remoteApproved: remoteAllowed) {
        case .restored(let hit): return .loaded(hit.data, hit.bitmap, isAnimated: hit.isAnimated, slot: slot)
        case .askConsent(let host): return isLoading ? .awaitingConsent(host) : phase
        case .unsupported(let reason): return isLoading ? .unsupported(reason) : phase
        case .loading: return phase
        }
    }

    @ViewBuilder
    private var content: some View {
        let shape = RoundedRectangle(cornerRadius: displayStyle == .tableCell ? 10 : 14, style: .continuous)
        let borderOpacity: Double = palette.isDark ? 0.8 : 0.95
        switch displayPhase {
        case .loaded(let data, let bitmap, let isAnimated, let slot):
            VStack(alignment: .leading, spacing: 5) {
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
                    Group {
                        if displayStyle == .gridTile {
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay {
                                    HCPlayingImageView(
                                        bitmap: bitmap,
                                        animatedData: isAnimated ? data : nil,
                                        isAnimated: isAnimated,
                                        contentMode: .fill
                                    )
                                }
                                .clipped()
                        } else {
                            let pixelWidth = CGFloat(bitmap.cgImage.width)
                            let pixelHeight = CGFloat(bitmap.cgImage.height)
                            let layout = Self.fittedDisplayLayout(
                                pixelWidth: pixelWidth,
                                pixelHeight: pixelHeight,
                                style: displayStyle
                            )
                            if layout.cropsToTop {
                                let naturalAspect = pixelWidth / max(1, pixelHeight)
                                Color.clear
                                    .frame(width: layout.size.width, height: layout.size.height)
                                    .overlay(alignment: .top) {
                                        HCPlayingImageView(
                                            bitmap: bitmap,
                                            animatedData: isAnimated ? data : nil,
                                            isAnimated: isAnimated,
                                            contentMode: .fit
                                        )
                                        .aspectRatio(naturalAspect, contentMode: .fill)
                                    }
                                    .clipped()
                            } else {
                                HCPlayingImageView(
                                    bitmap: bitmap,
                                    animatedData: isAnimated ? data : nil,
                                    isAnimated: isAnimated,
                                    contentMode: .fit
                                )
                                .frame(width: layout.size.width, height: layout.size.height)
                            }
                        }
                    }
                    .background(palette.surface.opacity(0.45))
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(palette.border.opacity(borderOpacity), lineWidth: 0.5))
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(.interaction, Rectangle())
                }
                .buttonStyle(HCTactileButtonStyle(.thumbnail))
                .contextMenu {
                    Button {
                        if HCChatImageShareHelper.copyImageDataToPasteboard(data) {
                            HCHaptics.success(); chatUIHost?.showToast("已复制图片到剪贴板")
                        } else { chatUIHost?.showToast("复制图片失败") }
                    } label: { Label("复制图片", systemImage: "doc.on.doc") }
                    if HCPhotoLibrarySaver.isSupported {
                        Button {
                            let host = chatUIHost
                            let showToast: @MainActor (String) -> Void = { host?.showToast($0) }
                            Task { await HCPhotoLibrarySaver.saveOnce(key: "md:" + slot, toast: showToast) { (data, false) } }
                        } label: { Label("保存到相册", systemImage: "square.and.arrow.down") }
                    }
                    ShareLink(item: MarkdownImageLightboxView.transfer(data: data, identity: identity),
                              preview: SharePreview("HappyClaw 图片")) {
                        Label("分享图片", systemImage: "square.and.arrow.up")
                    }
                }
                .accessibilityLabel(alt.isEmpty ? "查看图片" : alt)

                if displayStyle == .standard, let caption = Self.cleanCaption(alt) {
                    Text(caption)
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 240, alignment: .leading)
                        .accessibilityHidden(true)
                }
            }
        case .loading:
            placeholder
                .accessibilityLabel("正在加载图片")
        case .awaitingConsent(let host):
            Button {
                approvedIdentity = identity
            } label: {
                if displayStyle == .gridTile {
                    gridStateCard(icon: "photo", text: "加载外部图片\n\(host)")
                } else {
                    Label("点击加载外部图片 · " + host, systemImage: "photo")
                        .font(.footnote)
                        .foregroundStyle(palette.textMuted)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(.interaction, Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(alt.isEmpty ? "加载外部图片" : "加载外部图片：" + alt)
        case .unsupported(let reason):
            if displayStyle == .gridTile {
                gridStateCard(icon: "photo.badge.exclamationmark", text: alt.isEmpty ? reason : alt)
            } else {
                Label(alt.isEmpty ? reason : alt + " · " + reason, systemImage: "photo.badge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(palette.textMuted)
            }
        case .failed(let reason):
            Button { attempt += 1 } label: {
                if displayStyle == .gridTile {
                    gridStateCard(icon: "arrow.clockwise", text: "加载失败\n点击重试")
                } else {
                    Label((alt.isEmpty ? reason : alt + " · " + reason) + " · 点击重试", systemImage: "photo.badge.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(palette.textMuted)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(.interaction, Rectangle())
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func gridStateCard(icon: String, text: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background(palette.surface.opacity(0.65), in: shape)
            .overlay(shape.strokeBorder(palette.border.opacity(0.75), lineWidth: 0.5))
            .overlay {
                VStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.callout)
                        .foregroundStyle(palette.textMuted)
                    Text(text)
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 8)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.interaction, Rectangle())
    }

    /// Reserves the loaded thumbnail's exact frame (including min 44 pt hit height and standard
    /// caption height) when this slot's image size is known, so the row does not jump when it arrives.
    @ViewBuilder
    private var placeholder: some View {
        let shape = RoundedRectangle(cornerRadius: displayStyle == .tableCell ? 10 : 14, style: .continuous)
        if displayStyle == .gridTile {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .background(palette.surface.opacity(0.6), in: shape)
                .overlay(ProgressView().controlSize(.small))
        } else {
            let box: CGSize = {
                if let size = chatUIHost?.markdownImageStore?.pixelSize(forKey: slot),
                   Self.placeholderAspectRatio(pixelSize: size) != nil {
                    return Self.fittedDisplaySize(pixelWidth: size.width, pixelHeight: size.height, style: displayStyle)
                }
                return CGSize(
                    width: displayStyle == .tableCell ? 110 : 160,
                    height: displayStyle == .tableCell ? 80 : 110
                )
            }()
            VStack(alignment: .leading, spacing: 5) {
                shape.fill(palette.surface.opacity(0.6))
                    .frame(width: box.width, height: box.height)
                    .overlay(ProgressView().controlSize(.small))
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                if displayStyle == .standard, let caption = Self.cleanCaption(alt) {
                    Text(caption)
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 240, alignment: .leading)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    public nonisolated static let gridTileSide: CGFloat = 136

    /// Aspect-aware display layout so square/tall images stay compact (~200x220), wide charts
    /// keep up to 260pt width, and ultra-tall screenshots (`aspect < 0.4`) crop cleanly to the top.
    public nonisolated static func fittedDisplayLayout(
        pixelWidth: CGFloat,
        pixelHeight: CGFloat,
        style: DisplayStyle
    ) -> HCImageDisplayPolicy.ChatThumbnailLayout {
        let bounds: (maxW: CGFloat, maxH: CGFloat)
        switch style {
        case .gridTile:
            return HCImageDisplayPolicy.ChatThumbnailLayout(
                size: CGSize(width: gridTileSide, height: gridTileSide),
                cropsToTop: false
            )
        case .tableCell:
            bounds = (128, 96)
        case .standard:
            let isWide = pixelWidth > 0 && pixelHeight > 0 && (pixelWidth / pixelHeight) > 1.25
            bounds = isWide ? (260, 180) : (200, 220)
        }
        return HCImageDisplayPolicy.chatThumbnailLayout(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            maxWidth: bounds.maxW,
            maxHeight: bounds.maxH,
            fallbackWidth: 160,
            fallbackHeight: 110
        )
    }

    public nonisolated static func fittedDisplaySize(pixelWidth: CGFloat, pixelHeight: CGFloat, style: DisplayStyle) -> CGSize {
        fittedDisplayLayout(pixelWidth: pixelWidth, pixelHeight: pixelHeight, style: style).size
    }

    public nonisolated static func cleanCaption(_ alt: String) -> String? {
        let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return nil }
        let lower = trimmed.lowercased()
        if lower == "image" || lower == "img" || lower == "图片" { return nil }
        return trimmed
    }

    /// Width / height of a known image, or nil when the size is unusable.
    public static func placeholderAspectRatio(pixelSize: CGSize) -> CGFloat? {
        guard pixelSize.width > 0, pixelSize.height > 0, pixelSize.width.isFinite, pixelSize.height.isFinite else { return nil }
        return pixelSize.width / pixelSize.height
    }

    private var phaseIsLoaded: Bool { if case .loaded = phase { true } else { false } }

    private func load() async {
        guard let host = chatUIHost, let images = host.markdownImageStore else { phase = .failed("图片无法加载"); return }
        let slot = self.slot
        let effectiveSource = self.resolvedSource
        let resetGen = images.resetGeneration
        let fetched: MarkdownImageStore.CachedDownloadResult?

        if case .remote(let url) = effectiveSource, !remoteAllowed {
            // Unconsented load path: allow memory/disk cache hits (previously approved by this
            // account) without ever contacting the remote host on a cache miss or vanished file.
            if let restored = images.decoded(forKey: slot) {
                phase = .loaded(restored.data, restored.bitmap, isAnimated: restored.isAnimated, slot: slot)
                return
            }
            guard MarkdownImageStore.allowsRemoteURL(url) else {
                phase = .unsupported("出于安全考虑，只加载公网 https 地址的图片")
                return
            }
            let shouldProbeLocalCache = images.hasCachedBytes(forRemote: url) || images.hasUnwarmedRemoteDiskCache
            if shouldProbeLocalCache {
                if let cachedBytes = await images.loadCachedRemoteImageOnly(url) {
                    fetched = MarkdownImageStore.CachedDownloadResult(data: cachedBytes, cacheable: true)
                } else {
                    if !Task.isCancelled {
                        phase = .awaitingConsent(url.host() ?? url.absoluteString)
                    }
                    return
                }
            } else {
                phase = .awaitingConsent(url.host() ?? url.absoluteString)
                return
            }
        } else {
            let cachedBytes: Bool
            if case .remote(let url) = effectiveSource {
                cachedBytes = images.hasCachedBytes(forRemote: url)
            } else { cachedBytes = false }
            switch MarkdownImageStore.loadGate(effectiveSource, remoteApproved: remoteAllowed,
                                               hasDecoded: images.decoded(forKey: slot) != nil, hasCachedBytes: cachedBytes) {
            case .askConsent(let host): phase = .awaitingConsent(host); return
            case .unsupported(let reason): phase = .unsupported(reason); return
            case .proceed: break
            }
            if let restored = images.decoded(forKey: slot) {
                phase = .loaded(restored.data, restored.bitmap, isAnimated: restored.isAnimated, slot: slot)
                // Shown from cache without a fresh tap: never contact the remote host again on our own.
                if !MarkdownImageStore.refreshesAfterRestore(effectiveSource, remoteApproved: remoteAllowed) { return }
            } else {
                let alreadyShown: Bool
                if case .loaded(_, _, _, let shown) = phase { alreadyShown = shown == slot } else { alreadyShown = false }
                if !alreadyShown { phase = .loading }
            }
            var loaded = await host.loadMarkdownImageWithPolicy(effectiveSource, sessionKey: sessionKey)
            // If a subdirectory document referenced a workspace-root path (e.g. `![a](/assets/a.png)` or
            // a `customCwd` absolute path), fall back from `baseDirectory + path` to the unprefixed source.
            if loaded == nil, effectiveSource != source, !Task.isCancelled {
                loaded = await host.loadMarkdownImageWithPolicy(source, sessionKey: sessionKey)
            }
            fetched = loaded
        }
        guard let fetched else {
            // A failed refresh keeps a still-valid image that was restored for this slot.
            if !Task.isCancelled, !phaseIsLoaded { phase = .failed("图片无法加载") }
            return
        }
        let data = fetched.data
        let cacheable = fetched.cacheable
        guard images.resetGeneration == resetGen else { return }
        if !cacheable {
            images.evictDecoded(forKey: slot)
        }
        // Unchanged bytes: the shown bitmap is still right, so skip hashing and decoding again.
        if case .loaded(let shownData, _, _, let shown) = phase, shown == slot, shownData.count == data.count, shownData == data { return }
        // Decode bitmap, SHA-256 fingerprint, and animated-image header off the main actor.
        let prepared: MarkdownImageStore.Decoded? = await OffMainWork.run(priority: .userInitiated) {
            guard let bitmap = ChatImageCodec.bitmap(
                from: data,
                cacheKey: nil,
                maxDimension: HCLightboxInteractionPolicy.pageMaxDimension
            ) else { return nil }
            return MarkdownImageStore.Decoded.makeOffMain(data: data, bitmap: bitmap)
        }
        guard !Task.isCancelled, images.resetGeneration == resetGen else { return }
        guard let prepared else { phase = .failed("图片格式不受支持"); return }
        if cacheable {
            images.storeDecoded(prepared, forKey: slot, expectedResetGeneration: resetGen)
        }
        phase = .loaded(data, prepared.bitmap, isAnimated: prepared.isAnimated, slot: slot)
    }
}

public struct MarkdownImageLightboxView: View {
    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let data: Data
    public let bitmap: ChatBitmap
    public let identity: String
    /// Session-scoped (same path in two sessions is two different images).
    public let saveKey: String
    public let alt: String

    @State private var chromeHidden = false
    @State private var zoomScale: CGFloat = 1.0
    @State private var dragOffset: CGSize = .zero
    @State private var isAnimated = false
    @State private var sharpenedBitmap: ChatBitmap?

    public init(data: Data, bitmap: ChatBitmap, identity: String, saveKey: String, alt: String) {
        self.data = data
        self.bitmap = bitmap
        self.identity = identity
        self.saveKey = saveKey
        self.alt = alt
    }

    public static func transfer(data: Data, identity: String) -> HCShareableImageTransfer {
        let format = HCShareableImageTransfer.Format.sniff(data)
        let ext = format.fileExtension
        let file = HCChatImageShareHelper.contentScopedFileName(identity: "markdown:" + identity, ext: ext)
        let name = file.hasSuffix("." + ext) ? String(file.dropLast(ext.count + 1)) : file
        return HCShareableImageTransfer(data: data, format: format, suggestedName: name)
    }

    private var showsChrome: Bool {
        HCLightboxInteractionPolicy.shouldShowChrome(
            manuallyHidden: chromeHidden,
            zoomScale: zoomScale,
            dragHeight: dragOffset.height
        )
    }

    private var isZoomedForSharpen: Bool {
        HCLightboxInteractionPolicy.shouldSharpenForZoom(zoomScale: zoomScale)
    }

    public var body: some View {
        ZStack {
            Color.black
                .opacity(HCLightboxInteractionPolicy.backdropOpacity(forDragHeight: dragOffset.height))
                .ignoresSafeArea()
                .onTapGesture {
                    chromeHidden.toggle()
                }
            HCZoomableLightboxImage(
                bitmap: sharpenedBitmap ?? bitmap,
                animatedData: isAnimated ? data : nil,
                isAnimated: isAnimated,
                onSingleTap: {
                    chromeHidden.toggle()
                },
                onZoomScaleChanged: { scale in
                    zoomScale = scale
                },
                onPullDismissChanged: { offset in
                    dragOffset = offset
                },
                onPullDismissEnded: { offset, velocity in
                    if HCLightboxInteractionPolicy.shouldDismiss(translationY: offset.height, velocityY: velocity.y) {
                        HCHaptics.light()
                        dismiss()
                    } else {
                        withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                            dragOffset = .zero
                        }
                    }
                }
            )
            .scaleEffect(HCLightboxInteractionPolicy.contentScale(forDragHeight: dragOffset.height))
            .offset(dragOffset)
        }
        .hcLightboxChrome(
            status: alt.isEmpty ? nil : .caption(alt),
            isChromeVisible: showsChrome,
            dismiss: { HCHaptics.light(); dismiss() }
        ) {
            Button {
                if HCChatImageShareHelper.copyImageDataToPasteboard(data) {
                    HCHaptics.success(); chatUIHost?.showToast("已复制图片到剪贴板")
                } else { chatUIHost?.showToast("复制图片失败") }
            } label: { HCLightboxIconLabel(systemName: "doc.on.doc") }
            .hcLightboxGlassButtonStyle()
            .accessibilityLabel("复制图片")

            if HCPhotoLibrarySaver.isSupported {
                Button {
                    let host = chatUIHost
                    let showToast: @MainActor (String) -> Void = { host?.showToast($0) }
                    Task { await HCPhotoLibrarySaver.saveOnce(key: saveKey, toast: showToast) { (data, false) } }
                } label: { HCLightboxIconLabel(systemName: "square.and.arrow.down") }
                .hcLightboxGlassButtonStyle()
                .accessibilityLabel("保存到相册")
            }

            ShareLink(item: Self.transfer(data: data, identity: identity), preview: SharePreview("HappyClaw 图片")) {
                HCLightboxIconLabel(systemName: "square.and.arrow.up")
            }
            .hcLightboxGlassButtonStyle()
            .accessibilityLabel("分享图片")
        }
        .presentationBackground(.clear)
        .task(id: identity) {
            let bytes = data
            let moving = await OffMainWork.run(priority: .utility) {
                MarkdownImageStore.detectAnimatedImage(bytes)
            }
            guard !Task.isCancelled else { return }
            isAnimated = moving
        }
        .task(id: isZoomedForSharpen) {
            guard !isAnimated else { return }
            if isZoomedForSharpen {
                guard sharpenedBitmap == nil else { return }
                let bytes = data
                let hiRes = await OffMainWork.run(priority: .userInitiated) {
                    ChatImageCodec.bitmap(
                        from: bytes,
                        cacheKey: nil,
                        maxDimension: HCLightboxInteractionPolicy.sharpenedMaxDimension
                    )
                }
                guard !Task.isCancelled, let hiRes else { return }
                if hiRes.cgImage.width > bitmap.cgImage.width || hiRes.cgImage.height > bitmap.cgImage.height {
                    sharpenedBitmap = hiRes
                }
            } else if sharpenedBitmap != nil {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                sharpenedBitmap = nil
            }
        }
        .onChange(of: chatUIHost?.loginGeneration) { _, _ in dismiss() }
    }
}

/// Renders 2 or more consecutive Markdown image blocks as a compact responsive 2-column grid
/// (capped at 280 pt wide, shrinking smoothly inside narrow nested quotes) instead of stacking tall cards.
public struct MarkdownImageGalleryView: View, Equatable {
    public let blocks: [MarkdownBlock]

    public init(blocks: [MarkdownBlock]) {
        self.blocks = blocks
    }

    public nonisolated static func == (lhs: MarkdownImageGalleryView, rhs: MarkdownImageGalleryView) -> Bool {
        lhs.blocks == rhs.blocks
    }

    private var items: [(id: Int, alt: String, source: MarkdownImageSource)] {
        blocks.compactMap { block in
            guard case let .image(id, alt, source) = block else { return nil }
            return (id, alt, source)
        }
    }

    public var body: some View {
        let cols = [
            GridItem(.flexible(minimum: 80, maximum: MarkdownImageView.gridTileSide), spacing: 8),
            GridItem(.flexible(minimum: 80, maximum: MarkdownImageView.gridTileSide), spacing: 8),
        ]
        LazyVGrid(columns: cols, alignment: .leading, spacing: 8) {
            ForEach(items, id: \.id) { item in
                MarkdownImageView(alt: item.alt, source: item.source, displayStyle: .gridTile)
            }
        }
        .frame(maxWidth: MarkdownImageView.gridTileSide * 2 + 8, alignment: .leading)
    }
}

extension EnvironmentValues {
    /// Session address of the message whose Markdown is rendered; relative image paths resolve
    /// against that session's workspace instead of whatever session is currently selected.
    @Entry public var markdownImageSessionKey: String? = nil
    /// Enclosing subdirectory of a Markdown file being previewed (e.g. `docs` for `docs/guide.md`).
    @Entry public var markdownImageBaseDirectory: String? = nil
}
