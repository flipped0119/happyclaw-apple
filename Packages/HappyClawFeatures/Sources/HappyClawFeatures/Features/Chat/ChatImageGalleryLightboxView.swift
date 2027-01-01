import Foundation
import Observation
import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

/// Full-screen swipeable image gallery lightbox supporting attachments and Markdown images
/// with Alma-grade interactions: pull-down dismiss + backdrop fade, single-tap Chrome toggle,
/// auto-hide Chrome on zoom, animated GIF/WebP/APNG playback, zoom-in sharpening, and
/// neighbor-only (`index-1...index+1`) memory pruning.
struct ChatImageGalleryLightboxView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let collection: HCImageGalleryCollection
    @State private var currentIndex: Int
    @State private var model = ChatImageGalleryModel()
    @State private var ownerUserEpoch: UInt64?
    @State private var chromeHidden = false
    @State private var zoomScale: CGFloat = 1.0
    @State private var dragOffset: CGSize = .zero
    #if canImport(AppKit)
    @FocusState private var isGalleryFocused: Bool
    #endif

    init(collection: HCImageGalleryCollection) {
        self.collection = collection
        _currentIndex = State(initialValue: collection.initialIndex)
    }

    private var currentItem: HCImageGalleryItem? {
        collection.item(at: currentIndex)
    }

    private var markdownStore: MarkdownImageStore? {
        chatUIHost?.markdownImageStore ?? store.accountSession?.markdownImageStore
    }

    private var currentPageState: ChatImageGalleryPageState? {
        guard let currentItem else { return nil }
        return model.pageState(for: currentItem, markdownStore: markdownStore)
    }

    private var pageIndicator: String? {
        collection.pageIndicatorText(at: currentIndex)
    }

    private var showsChrome: Bool {
        HCLightboxInteractionPolicy.shouldShowChrome(
            manuallyHidden: chromeHidden,
            zoomScale: zoomScale,
            dragHeight: dragOffset.height
        )
    }

    private struct SharpenKey: Equatable {
        let itemID: String?
        let isZoomed: Bool
        let hasFullData: Bool
        let fullDataCount: Int
    }

    private var sharpenKey: SharpenKey {
        let state = currentPageState
        return SharpenKey(
            itemID: currentItem?.id,
            isZoomed: HCLightboxInteractionPolicy.shouldSharpenForZoom(zoomScale: zoomScale),
            hasFullData: state?.fullData != nil,
            fullDataCount: state?.fullData?.count ?? 0
        )
    }

    private var currentStatus: HCLightboxStatus? {
        guard let currentItem, let state = currentPageState else { return nil }
        switch currentItem {
        case let .attachment(_, _, _, attachment):
            let sizeLabel = originalSizeLabel(for: attachment)
            if state.isLoadingFull {
                return .loading(sizeLabel.map { "正在加载原图 · \($0)" } ?? "正在加载原图…")
            }
            if state.fullBitmap != nil {
                return .done(sizeLabel.map { "已加载原图 · \($0)" } ?? "已加载原图")
            }
            return nil
        case let .markdown(_, alt, _, _, _, _, _, _):
            if state.isLoadingFull {
                return .loading("正在加载图片…")
            }
            return alt.isEmpty ? nil : .caption(alt)
        }
    }

    private func originalSizeLabel(for attachment: MessageAttachment) -> String? {
        guard let bytes = attachment.originalBytes, bytes > 0 else { return nil }
        if bytes >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
        }
        return "\(max(1, bytes / 1024)) KB"
    }

    private func goPrevious() {
        guard collection.canGoPrevious(from: currentIndex) else { return }
        HCHaptics.selection()
        withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
            currentIndex -= 1
        }
    }

    private func goNext() {
        guard collection.canGoNext(from: currentIndex) else { return }
        HCHaptics.selection()
        withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
            currentIndex += 1
        }
    }

    private func handlePullDismissChanged(_ offset: CGSize) {
        dragOffset = offset
    }

    private func handlePullDismissEnded(_ offset: CGSize, velocity: CGPoint) {
        if HCLightboxInteractionPolicy.shouldDismiss(translationY: offset.height, velocityY: velocity.y) {
            HCHaptics.light()
            dismiss()
        } else {
            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                dragOffset = .zero
            }
        }
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(HCLightboxInteractionPolicy.backdropOpacity(forDragHeight: dragOffset.height))
                .ignoresSafeArea()
                .onTapGesture {
                    chromeHidden.toggle()
                }
            galleryContent
                .scaleEffect(HCLightboxInteractionPolicy.contentScale(forDragHeight: dragOffset.height))
                .offset(dragOffset)
        }
        .hcLightboxChrome(
            status: currentStatus,
            pageIndicator: pageIndicator,
            isChromeVisible: showsChrome,
            dismiss: { HCHaptics.light(); dismiss() }
        ) {
            chromeActions
        }
        .presentationBackground(.clear)
        #if canImport(AppKit)
        .focusable()
        .focusEffectDisabled()
        .focused($isGalleryFocused)
        .onKeyPress(.leftArrow) {
            guard collection.canGoPrevious(from: currentIndex) else { return .ignored }
            goPrevious()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard collection.canGoNext(from: currentIndex) else { return .ignored }
            goNext()
            return .handled
        }
        #endif
        .onAppear {
            if ownerUserEpoch == nil {
                ownerUserEpoch = store.sharedData.messageCacheUserEpoch
            }
            model.seedNeighborPages(from: collection, around: currentIndex, markdownStore: markdownStore)
            #if canImport(AppKit)
            isGalleryFocused = true
            #endif
        }
        .onChange(of: currentIndex) { _, newIndex in
            zoomScale = 1.0
            dragOffset = .zero
            model.seedNeighborPages(from: collection, around: newIndex, markdownStore: markdownStore)
        }
        .onChange(of: store.loginGeneration) { _, _ in
            model.clearAll()
            dismiss()
        }
        .onChange(of: store.currentUser?.id) { _, _ in
            if let ownerUserEpoch, store.sharedData.messageCacheUserEpoch != ownerUserEpoch {
                model.clearAll()
                dismiss()
            }
        }
        .task(id: currentItem?.id) {
            guard let item = currentItem else { return }
            let capturedEpoch = ownerUserEpoch ?? store.sharedData.messageCacheUserEpoch
            if ownerUserEpoch == nil {
                ownerUserEpoch = capturedEpoch
            }
            await model.loadIfNeeded(
                item,
                store: store,
                host: chatUIHost,
                expectedUserEpoch: capturedEpoch
            )
            model.pruneOutsideNeighbors(items: collection.items, currentIndex: currentIndex)
        }
        .task(id: sharpenKey) {
            guard let item = currentItem else { return }
            await model.updateSharpening(for: item, isZoomed: sharpenKey.isZoomed)
        }
    }

    @ViewBuilder
    private var galleryContent: some View {
        if collection.items.count == 1, let single = collection.items.first {
            ChatImageGalleryPageView(
                pageState: model.pageState(for: single, markdownStore: markdownStore),
                isActivePage: true,
                onSingleTap: { chromeHidden.toggle() },
                onZoomScaleChanged: { zoomScale = $0 },
                onPullDismissChanged: handlePullDismissChanged,
                onPullDismissEnded: handlePullDismissEnded
            )
        } else if collection.isMultiImage {
            #if canImport(UIKit)
            TabView(selection: $currentIndex) {
                ForEach(Array(collection.items.enumerated()), id: \.element.id) { index, item in
                    let isActive = index == currentIndex
                    ChatImageGalleryPageView(
                        pageState: model.pageState(for: item, markdownStore: markdownStore),
                        isActivePage: isActive,
                        onSingleTap: { chromeHidden.toggle() },
                        onZoomScaleChanged: { if isActive { zoomScale = $0 } },
                        onPullDismissChanged: { if isActive { handlePullDismissChanged($0) } },
                        onPullDismissEnded: { offset, velocity in
                            if isActive { handlePullDismissEnded(offset, velocity: velocity) }
                        }
                    )
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            #else
            ZStack {
                if let currentItem {
                    ChatImageGalleryPageView(
                        pageState: model.pageState(for: currentItem, markdownStore: markdownStore),
                        isActivePage: true,
                        onSingleTap: { chromeHidden.toggle() },
                        onZoomScaleChanged: { zoomScale = $0 },
                        onPullDismissChanged: nil,
                        onPullDismissEnded: nil
                    )
                    .id(currentItem.id)
                }
                macNavigationOverlay
            }
            #endif
        } else {
            ChatImageGalleryEmptyStateView()
        }
    }

    #if !canImport(UIKit)
    private var macNavigationOverlay: some View {
        HCGlassEffectGroup(spacing: 12) {
            HStack {
                if collection.canGoPrevious(from: currentIndex) {
                    Button(action: goPrevious) {
                        HCLightboxIconLabel(systemName: "chevron.left")
                    }
                    .hcLightboxGlassButtonStyle()
                    .accessibilityLabel("上一张图片")
                    .accessibilityIdentifier("hc-lightbox-prev")
                }
                Spacer(minLength: 0)
                if collection.canGoNext(from: currentIndex) {
                    Button(action: goNext) {
                        HCLightboxIconLabel(systemName: "chevron.right")
                    }
                    .hcLightboxGlassButtonStyle()
                    .accessibilityLabel("下一张图片")
                    .accessibilityIdentifier("hc-lightbox-next")
                }
            }
        }
        .padding(.horizontal, 16)
        .opacity(showsChrome ? 1 : 0)
        .allowsHitTesting(showsChrome)
    }
    #endif

    @ViewBuilder
    private var chromeActions: some View {
        if let currentItem, let state = currentPageState {
            switch currentItem {
            case let .attachment(chatJid, messageId, attachmentIndex, attachment):
                attachmentActions(
                    chatJid: chatJid,
                    messageId: messageId,
                    attachmentIndex: attachmentIndex,
                    attachment: attachment,
                    state: state
                )
            case let .markdown(_, _, _, _, preloadedData, _, identity, saveKey):
                markdownActions(
                    data: state.fullData ?? preloadedData,
                    identity: identity,
                    saveKey: saveKey
                )
            }
        }
    }

    @ViewBuilder
    private func attachmentActions(
        chatJid: String,
        messageId: String,
        attachmentIndex: Int,
        attachment: MessageAttachment,
        state: ChatImageGalleryPageState
    ) -> some View {
        Button {
            let boundEpoch = ownerUserEpoch ?? store.sharedData.messageCacheUserEpoch
            guard store.taskScope.isActive, store.sharedData.messageCacheUserEpoch == boundEpoch else { return }
            let bytes = state.fullData ?? attachment.decodedData
            if let bytes, HCChatImageShareHelper.copyImageDataToPasteboard(bytes) {
                HCHaptics.success()
                store.showToast(state.fullData != nil ? "已复制原图到剪贴板" : "已复制图片到剪贴板")
            } else {
                store.showToast("复制图片失败")
            }
        } label: { HCLightboxIconLabel(systemName: "doc.on.doc") }
        .hcLightboxGlassButtonStyle()
        .accessibilityLabel("复制图片")

        if HCPhotoLibrarySaver.isSupported {
            Button {
                let boundEpoch = ownerUserEpoch ?? store.sharedData.messageCacheUserEpoch
                let loadedOriginal = state.fullData
                Task {
                    await saveAttachmentToPhotos(
                        store: store,
                        chatJid: chatJid,
                        messageId: messageId,
                        index: attachmentIndex,
                        attachment: attachment,
                        loadedOriginal: loadedOriginal,
                        expectedUserEpoch: boundEpoch
                    )
                }
            } label: { HCLightboxIconLabel(systemName: "square.and.arrow.down") }
            .hcLightboxGlassButtonStyle()
            .accessibilityLabel("保存到相册")
        }

        ShareLink(
            item: attachmentShareTransfer(
                chatJid: chatJid,
                messageId: messageId,
                attachmentIndex: attachmentIndex,
                attachment: attachment,
                loadedOriginal: state.fullData
            ),
            preview: SharePreview("HappyClaw 原图")
        ) {
            HCLightboxIconLabel(systemName: "square.and.arrow.up")
        }
        .hcLightboxGlassButtonStyle()
        .accessibilityLabel("分享图片")
    }

    @ViewBuilder
    private func markdownActions(
        data: Data?,
        identity: String,
        saveKey: String
    ) -> some View {
        Button {
            guard let data else {
                store.showToast("图片尚未加载完成")
                return
            }
            if HCChatImageShareHelper.copyImageDataToPasteboard(data) {
                HCHaptics.success()
                store.showToast("已复制图片到剪贴板")
            } else {
                store.showToast("复制图片失败")
            }
        } label: { HCLightboxIconLabel(systemName: "doc.on.doc") }
        .hcLightboxGlassButtonStyle()
        .disabled(data == nil)
        .accessibilityLabel("复制图片")

        if HCPhotoLibrarySaver.isSupported {
            Button {
                guard let data else {
                    store.showToast("图片尚未加载完成")
                    return
                }
                let showToast: @MainActor (String) -> Void = { store.showToast($0) }
                Task {
                    await HCPhotoLibrarySaver.saveOnce(key: saveKey, toast: showToast) { (data, false) }
                }
            } label: { HCLightboxIconLabel(systemName: "square.and.arrow.down") }
            .hcLightboxGlassButtonStyle()
            .disabled(data == nil)
            .accessibilityLabel("保存到相册")
        }

        if let data {
            ShareLink(
                item: MarkdownImageLightboxView.transfer(data: data, identity: identity),
                preview: SharePreview("HappyClaw 图片")
            ) {
                HCLightboxIconLabel(systemName: "square.and.arrow.up")
            }
            .hcLightboxGlassButtonStyle()
            .accessibilityLabel("分享图片")
        } else {
            HCLightboxIconLabel(systemName: "square.and.arrow.up", includesGlassSurface: true)
                .opacity(0.45)
                .accessibilityLabel("分享图片")
        }
    }

    private func attachmentShareTransfer(
        chatJid: String,
        messageId: String,
        attachmentIndex: Int,
        attachment: MessageAttachment,
        loadedOriginal: Data?
    ) -> HCShareableImageTransfer {
        let format = loadedOriginal.map(HCShareableImageTransfer.Format.sniff)
            ?? HCShareableImageTransfer.Format.fromMimeType(attachment.mimeType)
        let ext = format.fileExtension
        let file = HCChatImageShareHelper.contentScopedFileName(
            identity: "lightbox:\(chatJid)#\(messageId)#\(attachmentIndex)",
            ext: ext
        )
        let scoped = file.hasSuffix("." + ext) ? String(file.dropLast(ext.count + 1)) : file
        let scope = store.taskScope
        let boundEpoch = ownerUserEpoch ?? store.sharedData.messageCacheUserEpoch
        if let loadedOriginal {
            return HCShareableImageTransfer(
                data: loadedOriginal,
                format: format,
                suggestedName: scoped,
                isIdentityValid: { [weak store] in
                    guard let store else { return false }
                    return scope.isActive && store.sharedData.messageCacheUserEpoch == boundEpoch
                }
            )
        }
        return HCShareableImageTransfer(
            base64: attachment.data,
            mimeType: attachment.mimeType,
            suggestedName: scoped,
            isIdentityValid: { [weak store] in
                guard let store else { return false }
                return scope.isActive && store.sharedData.messageCacheUserEpoch == boundEpoch
            }
        ) { [weak store] in
            guard let store, scope.isActive, store.sharedData.messageCacheUserEpoch == boundEpoch else { return nil }
            return await loadOriginalAttachmentBytes(
                store: store,
                chatJid: chatJid,
                messageId: messageId,
                index: attachmentIndex,
                attachment: attachment,
                expectedUserEpoch: boundEpoch
            )
        }
    }
}

private struct ChatImageGalleryPageView: View {
    let pageState: ChatImageGalleryPageState
    let isActivePage: Bool
    let onSingleTap: (() -> Void)?
    let onZoomScaleChanged: ((CGFloat) -> Void)?
    let onPullDismissChanged: ((CGSize) -> Void)?
    let onPullDismissEnded: ((CGSize, CGPoint) -> Void)?

    var body: some View {
        if let bitmap = pageState.displayedBitmap {
            HCZoomableLightboxImage(
                bitmap: bitmap,
                isActivePage: isActivePage,
                animatedData: pageState.isAnimated ? pageState.fullData : nil,
                isAnimated: pageState.isAnimated,
                onSingleTap: onSingleTap,
                onZoomScaleChanged: onZoomScaleChanged,
                onPullDismissChanged: onPullDismissChanged,
                onPullDismissEnded: onPullDismissEnded
            )
        } else if !pageState.hasAttemptedLoad || pageState.isLoadingFull {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ChatImageGalleryEmptyStateView()
        }
    }
}

private struct ChatImageGalleryEmptyStateView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.7))
            Text("无法预览该图片")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
