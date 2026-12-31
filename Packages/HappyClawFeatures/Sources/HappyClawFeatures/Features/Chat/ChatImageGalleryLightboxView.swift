import Foundation
import Observation
import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

/// Per-page decoded media cache for one lightbox gallery session.
private struct ChatImageGalleryPageState {
    var thumbnailBitmap: ChatBitmap?
    var fullBitmap: ChatBitmap?
    var fullData: Data?
    var isLoadingFull = false
    var hasAttemptedLoad = false

    var displayedBitmap: ChatBitmap? {
        fullBitmap ?? thumbnailBitmap
    }
}

/// Screen-scoped `@Observable` state owning per-page decoded bitmaps and bytes so swiping back
/// to a previously viewed page renders immediately without refetching.
@MainActor
@Observable
private final class ChatImageGalleryModel {
    private var statesByID: [String: ChatImageGalleryPageState] = [:]

    func seedInitialPages(from collection: HCImageGalleryCollection, markdownStore: MarkdownImageStore?) {
        for item in collection.items {
            guard statesByID[item.id] == nil else { continue }
            var state = ChatImageGalleryPageState()
            switch item {
            case let .attachment(_, _, _, attachment):
                state.thumbnailBitmap = ChatImageCodec.cachedAttachmentBitmap(attachment)
            case let .markdown(_, _, sessionKey, _, preloadedData, preloadedBitmap, identity, _):
                if let preloadedBitmap, let preloadedData {
                    state.fullBitmap = preloadedBitmap
                    state.fullData = preloadedData
                    state.hasAttemptedLoad = true
                } else {
                    let slot = HCImageGalleryPolicy.markdownSlot(sessionKey: sessionKey, identity: identity)
                    if let hit = markdownStore?.decoded(forKey: slot) {
                        state.fullBitmap = hit.bitmap
                        state.fullData = hit.data
                        state.hasAttemptedLoad = true
                    }
                }
            }
            statesByID[item.id] = state
        }
    }

    func pageState(for item: HCImageGalleryItem, markdownStore: MarkdownImageStore?) -> ChatImageGalleryPageState {
        if let existing = statesByID[item.id] {
            return existing
        }
        var state = ChatImageGalleryPageState()
        switch item {
        case let .attachment(_, _, _, attachment):
            state.thumbnailBitmap = ChatImageCodec.cachedAttachmentBitmap(attachment)
        case let .markdown(_, _, sessionKey, _, preloadedData, preloadedBitmap, identity, _):
            if let preloadedBitmap, let preloadedData {
                state.fullBitmap = preloadedBitmap
                state.fullData = preloadedData
                state.hasAttemptedLoad = true
            } else {
                let slot = HCImageGalleryPolicy.markdownSlot(sessionKey: sessionKey, identity: identity)
                if let hit = markdownStore?.decoded(forKey: slot) {
                    state.fullBitmap = hit.bitmap
                    state.fullData = hit.data
                    state.hasAttemptedLoad = true
                }
            }
        }
        return state
    }

    func clearAll() {
        statesByID.removeAll()
    }

    func loadIfNeeded(
        _ item: HCImageGalleryItem,
        store: AppStore,
        host: (any ChatUIHostContext)?,
        expectedUserEpoch: UInt64
    ) async {
        switch item {
        case let .attachment(chatJid, messageId, attachmentIndex, attachment):
            await loadAttachment(
                id: item.id,
                chatJid: chatJid,
                messageId: messageId,
                attachmentIndex: attachmentIndex,
                attachment: attachment,
                store: store,
                expectedUserEpoch: expectedUserEpoch
            )
        case let .markdown(source, _, sessionKey, baseDirectory, preloadedData, preloadedBitmap, identity, _):
            await loadMarkdown(
                id: item.id,
                source: source,
                sessionKey: sessionKey,
                baseDirectory: baseDirectory,
                preloadedData: preloadedData,
                preloadedBitmap: preloadedBitmap,
                identity: identity,
                store: store,
                host: host,
                expectedUserEpoch: expectedUserEpoch
            )
        }
    }

    private func loadAttachment(
        id: String,
        chatJid: String,
        messageId: String,
        attachmentIndex: Int,
        attachment: MessageAttachment,
        store: AppStore,
        expectedUserEpoch: UInt64
    ) async {
        let needsOriginal = attachment.hasOriginal == true || attachment.ref != nil
        var state = statesByID[id] ?? ChatImageGalleryPageState()
        if state.fullBitmap != nil, state.fullData != nil { return }
        if !needsOriginal, state.hasAttemptedLoad, state.thumbnailBitmap != nil { return }

        if state.thumbnailBitmap == nil {
            state.thumbnailBitmap = ChatImageCodec.cachedAttachmentBitmap(attachment)
        }
        statesByID[id] = state

        let scope = store.taskScope
        if state.thumbnailBitmap == nil, !attachment.data.isEmpty {
            let decodedThumbnail = await OffMainWork.run(priority: .userInitiated) {
                ChatImageCodec.attachmentBitmap(attachment)
            }
            guard !Task.isCancelled, scope.isActive,
                  store.sharedData.messageCacheUserEpoch == expectedUserEpoch else { return }
            if let decodedThumbnail {
                state.thumbnailBitmap = decodedThumbnail
                statesByID[id] = state
            }
        }

        guard needsOriginal else {
            state.hasAttemptedLoad = true
            statesByID[id] = state
            return
        }

        let userTag = store.currentUser?.id ?? ""
        let originalKey = "original:\(store.identityNamespace):\(userTag):\(chatJid):\(messageId):\(attachmentIndex)"
        if state.fullBitmap == nil, let hit = ChatImageMemoryCache.shared.image(forKey: originalKey) {
            state.fullBitmap = ChatBitmap(cgImage: hit)
        }
        state.isLoadingFull = true
        statesByID[id] = state

        var finishedWithoutCancel = false
        defer {
            var latest = statesByID[id] ?? state
            latest.isLoadingFull = false
            if finishedWithoutCancel {
                latest.hasAttemptedLoad = true
            }
            statesByID[id] = latest
        }

        guard let loaded = await loadOriginalAttachmentBytesWithPolicy(
            store: store,
            chatJid: chatJid,
            messageId: messageId,
            index: attachmentIndex,
            attachment: attachment,
            expectedUserEpoch: expectedUserEpoch
        ) else {
            finishedWithoutCancel = !Task.isCancelled
            return
        }

        let data = loaded.data
        let cacheable = loaded.cacheable
        let bitmap = await OffMainWork.run(priority: .userInitiated) {
            ChatImageCodec.bitmap(from: data, cacheKey: nil)
        }
        guard !Task.isCancelled, scope.isActive,
              store.sharedData.messageCacheUserEpoch == expectedUserEpoch else { return }

        if !cacheable {
            ChatImageMemoryCache.shared.remove(forKey: originalKey)
        }
        var latest = statesByID[id] ?? state
        if let bitmap {
            if cacheable {
                ChatImageMemoryCache.shared.store(
                    bitmap.cgImage,
                    forKey: originalKey,
                    byteCost: bitmap.cgImage.bytesPerRow * bitmap.cgImage.height
                )
            }
            latest.fullBitmap = bitmap
        }
        latest.fullData = data
        statesByID[id] = latest
        finishedWithoutCancel = true
    }

    private func loadMarkdown(
        id: String,
        source: MarkdownImageSource,
        sessionKey: String?,
        baseDirectory: String?,
        preloadedData: Data?,
        preloadedBitmap: ChatBitmap?,
        identity: String,
        store: AppStore,
        host: (any ChatUIHostContext)?,
        expectedUserEpoch: UInt64
    ) async {
        var state = statesByID[id] ?? ChatImageGalleryPageState()
        if state.fullBitmap != nil, state.fullData != nil { return }

        if let preloadedBitmap, let preloadedData {
            state.fullBitmap = preloadedBitmap
            state.fullData = preloadedData
            state.hasAttemptedLoad = true
            statesByID[id] = state
            return
        }

        let markdownStore = host?.markdownImageStore ?? store.accountSession?.markdownImageStore
        let slot = HCImageGalleryPolicy.markdownSlot(sessionKey: sessionKey, identity: identity)
        if let hit = markdownStore?.decoded(forKey: slot) {
            state.fullBitmap = hit.bitmap
            state.fullData = hit.data
            state.hasAttemptedLoad = true
            statesByID[id] = state
            return
        }

        let scope = store.taskScope
        switch source {
        case .remote(let url):
            // Never initiate an unapproved remote fetch from the gallery; only decode already-cached bytes.
            guard MarkdownImageStore.allowsRemoteURL(url),
                  let cachedBytes = markdownStore?.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) else {
                state.hasAttemptedLoad = true
                statesByID[id] = state
                return
            }
            state.isLoadingFull = true
            statesByID[id] = state
            let bitmap = await OffMainWork.run(priority: .userInitiated) {
                ChatImageCodec.bitmap(from: cachedBytes, cacheKey: nil, maxDimension: 2048)
            }
            guard !Task.isCancelled, scope.isActive,
                  store.sharedData.messageCacheUserEpoch == expectedUserEpoch else {
                state.isLoadingFull = false
                statesByID[id] = state
                return
            }
            state.isLoadingFull = false
            state.hasAttemptedLoad = true
            if let bitmap {
                state.fullBitmap = bitmap
                state.fullData = cachedBytes
                markdownStore?.storeDecoded(.init(data: cachedBytes, bitmap: bitmap), forKey: slot)
            }
            statesByID[id] = state

        case .workspace(let path):
            guard MarkdownImageStore.isImagePath(path), let markdownStore else {
                state.hasAttemptedLoad = true
                statesByID[id] = state
                return
            }
            let effectiveSource: MarkdownImageSource = {
                guard let base = baseDirectory?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
                      !base.isEmpty,
                      !path.hasPrefix(base + "/"),
                      let combined = MarkdownImageSource.resolve(base + "/" + path) else {
                    return source
                }
                return combined
            }()

            let resetGen = markdownStore.resetGeneration
            state.isLoadingFull = true
            statesByID[id] = state

            var finishedWithoutCancel = false
            defer {
                var latest = statesByID[id] ?? state
                latest.isLoadingFull = false
                if finishedWithoutCancel {
                    latest.hasAttemptedLoad = true
                }
                statesByID[id] = latest
            }

            let fetchResult: (MarkdownImageSource) async -> MarkdownImageStore.CachedDownloadResult? = { target in
                if let host {
                    return await host.loadMarkdownImageWithPolicy(target, sessionKey: sessionKey)
                }
                return await markdownStore.loadWithPolicy(target, sessionKey: sessionKey, for: store)
            }

            var fetched = await fetchResult(effectiveSource)
            if fetched == nil, effectiveSource != source, !Task.isCancelled {
                fetched = await fetchResult(source)
            }
            guard let fetched else {
                finishedWithoutCancel = !Task.isCancelled
                return
            }
            guard !Task.isCancelled, scope.isActive,
                  store.sharedData.messageCacheUserEpoch == expectedUserEpoch,
                  markdownStore.resetGeneration == resetGen else { return }

            if !fetched.cacheable {
                markdownStore.evictDecoded(forKey: slot)
            }
            let bitmap = await OffMainWork.run(priority: .userInitiated) {
                ChatImageCodec.bitmap(from: fetched.data, cacheKey: nil, maxDimension: 2048)
            }
            guard !Task.isCancelled, scope.isActive,
                  store.sharedData.messageCacheUserEpoch == expectedUserEpoch,
                  markdownStore.resetGeneration == resetGen else { return }

            var latest = statesByID[id] ?? state
            if let bitmap {
                if fetched.cacheable {
                    markdownStore.storeDecoded(
                        .init(data: fetched.data, bitmap: bitmap),
                        forKey: slot,
                        expectedResetGeneration: resetGen
                    )
                }
                latest.fullBitmap = bitmap
                latest.fullData = fetched.data
            }
            statesByID[id] = latest
            finishedWithoutCancel = true
        }
    }
}

/// Full-screen swipeable image gallery lightbox supporting attachments and Markdown images.
struct ChatImageGalleryLightboxView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let collection: HCImageGalleryCollection
    @State private var currentIndex: Int
    @State private var model = ChatImageGalleryModel()
    @State private var ownerUserEpoch: UInt64?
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

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            galleryContent
        }
        .hcLightboxChrome(
            status: currentStatus,
            pageIndicator: pageIndicator,
            dismiss: { HCHaptics.light(); dismiss() }
        ) {
            chromeActions
        }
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
            model.seedInitialPages(from: collection, markdownStore: markdownStore)
            #if canImport(AppKit)
            isGalleryFocused = true
            #endif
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
        }
    }

    @ViewBuilder
    private var galleryContent: some View {
        if collection.items.count == 1, let single = collection.items.first {
            ChatImageGalleryPageView(
                pageState: model.pageState(for: single, markdownStore: markdownStore),
                isActivePage: true
            )
        } else if collection.isMultiImage {
            #if canImport(UIKit)
            TabView(selection: $currentIndex) {
                ForEach(Array(collection.items.enumerated()), id: \.element.id) { index, item in
                    ChatImageGalleryPageView(
                        pageState: model.pageState(for: item, markdownStore: markdownStore),
                        isActivePage: index == currentIndex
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
                        isActivePage: true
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
        HStack {
            if collection.canGoPrevious(from: currentIndex) {
                Button(action: goPrevious) {
                    HCLightboxIconLabel(systemName: "chevron.left")
                }
                .buttonStyle(HCTactileButtonStyle(.icon))
                .accessibilityLabel("上一张图片")
                .accessibilityIdentifier("hc-lightbox-prev")
            }
            Spacer(minLength: 0)
            if collection.canGoNext(from: currentIndex) {
                Button(action: goNext) {
                    HCLightboxIconLabel(systemName: "chevron.right")
                }
                .buttonStyle(HCTactileButtonStyle(.icon))
                .accessibilityLabel("下一张图片")
                .accessibilityIdentifier("hc-lightbox-next")
            }
        }
        .padding(.horizontal, 16)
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
        .buttonStyle(HCTactileButtonStyle(.icon))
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
            .buttonStyle(HCTactileButtonStyle(.icon))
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
        .buttonStyle(HCTactileButtonStyle(.icon))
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
            .buttonStyle(HCTactileButtonStyle(.icon))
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
            .accessibilityLabel("分享图片")
        } else {
            HCLightboxIconLabel(systemName: "square.and.arrow.up")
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

    var body: some View {
        if let bitmap = pageState.displayedBitmap {
            HCZoomableLightboxImage(bitmap: bitmap, isActivePage: isActivePage)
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
