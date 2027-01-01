import Foundation
import Observation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

/// Per-page decoded media cache for one lightbox gallery session.
struct ChatImageGalleryPageState {
    var thumbnailBitmap: ChatBitmap?
    var fullBitmap: ChatBitmap?
    var sharpenedBitmap: ChatBitmap?
    /// Identity of the bytes `sharpenedBitmap` was decoded from (`(hasFullData, byteCount)`),
    /// so arriving original bytes automatically trigger a higher-res sharpen pass.
    var sharpenedSourceSignature: (hasFullData: Bool, byteCount: Int)?
    var fullData: Data?
    var isAnimated = false
    var isLoadingFull = false
    var hasAttemptedLoad = false

    var displayedBitmap: ChatBitmap? {
        sharpenedBitmap ?? fullBitmap ?? thumbnailBitmap
    }
}

/// Screen-scoped `@Observable` state owning per-page decoded bitmaps and bytes, strictly bounded
/// to the active page and its immediate neighbors (`index-1...index+1`) so swiping through long
/// multi-image galleries never causes OOM.
@MainActor
@Observable
final class ChatImageGalleryModel {
    private(set) var statesByID: [String: ChatImageGalleryPageState] = [:]

    var cachedPageIDs: Set<String> {
        Set(statesByID.keys)
    }

    func seedNeighborPages(
        from collection: HCImageGalleryCollection,
        around currentIndex: Int,
        markdownStore: MarkdownImageStore?
    ) {
        let retained = HCLightboxInteractionPolicy.retainedPageIDs(
            items: collection.items,
            currentIndex: currentIndex,
            radius: 1
        )
        for item in collection.items where retained.contains(item.id) {
            guard statesByID[item.id] == nil else { continue }
            statesByID[item.id] = initialState(for: item, markdownStore: markdownStore)
        }
        pruneOutsideNeighbors(items: collection.items, currentIndex: currentIndex)
    }

    /// Drops decoded bitmaps and raw bytes for any page outside `currentIndex - 1 ... currentIndex + 1`,
    /// and releases high-resolution zoomed bitmaps on non-active pages.
    func pruneOutsideNeighbors(items: [HCImageGalleryItem], currentIndex: Int) {
        let retained = HCLightboxInteractionPolicy.retainedPageIDs(
            items: items,
            currentIndex: currentIndex,
            radius: 1
        )
        let activeID = items.indices.contains(currentIndex) ? items[currentIndex].id : nil
        for key in Array(statesByID.keys) {
            if !retained.contains(key) {
                statesByID.removeValue(forKey: key)
            } else if key != activeID, statesByID[key]?.sharpenedBitmap != nil {
                statesByID[key]?.sharpenedBitmap = nil
                statesByID[key]?.sharpenedSourceSignature = nil
            }
        }
    }

    func pageState(for item: HCImageGalleryItem, markdownStore: MarkdownImageStore?) -> ChatImageGalleryPageState {
        if let existing = statesByID[item.id] {
            return existing
        }
        return initialState(for: item, markdownStore: markdownStore)
    }

    private func initialState(for item: HCImageGalleryItem, markdownStore: MarkdownImageStore?) -> ChatImageGalleryPageState {
        var state = ChatImageGalleryPageState()
        switch item {
        case let .attachment(_, _, _, attachment):
            state.thumbnailBitmap = ChatImageCodec.cachedAttachmentBitmap(attachment)
        case let .markdown(_, _, sessionKey, _, preloadedData, preloadedBitmap, identity, _):
            let slot = HCImageGalleryPolicy.markdownSlot(sessionKey: sessionKey, identity: identity)
            let hit = markdownStore?.decoded(forKey: slot)
            // Always prioritize the tapped row's preloaded image bytes/bitmap over a newer shared cache entry.
            if let preloadedBitmap, let preloadedData {
                state.fullBitmap = preloadedBitmap
                state.fullData = preloadedData
                if let hit, hit.data == preloadedData {
                    state.isAnimated = hit.isAnimated
                }
                state.hasAttemptedLoad = true
            } else if let hit {
                state.fullBitmap = hit.bitmap
                state.fullData = hit.data
                state.isAnimated = hit.isAnimated
                state.hasAttemptedLoad = true
            }
        }
        return state
    }

    func clearAll() {
        statesByID.removeAll()
    }

    func setPageStateForTesting(
        id: String,
        thumbnail: ChatBitmap?,
        full: ChatBitmap?,
        fullData: Data?
    ) {
        var state = statesByID[id] ?? ChatImageGalleryPageState()
        state.thumbnailBitmap = thumbnail
        state.fullBitmap = full
        state.fullData = fullData
        statesByID[id] = state
    }

    func releaseSharpenedBitmap(for itemID: String) {
        if statesByID[itemID]?.sharpenedBitmap != nil || statesByID[itemID]?.sharpenedSourceSignature != nil {
            statesByID[itemID]?.sharpenedBitmap = nil
            statesByID[itemID]?.sharpenedSourceSignature = nil
        }
    }

    /// Decodes a high-resolution sharpened bitmap off the main actor when zoomed in past 1.05×,
    /// restarts automatically when original `fullData` arrives mid-zoom, discards superseded results,
    /// and releases the high-res bitmap after zoom returns to 1×.
    func updateSharpening(for item: HCImageGalleryItem, isZoomed: Bool) async {
        let id = item.id
        guard isZoomed else {
            guard statesByID[id]?.sharpenedBitmap != nil else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            releaseSharpenedBitmap(for: id)
            return
        }
        guard let state = statesByID[id], !state.isAnimated else { return }
        let (sourceData, hasFullData): (Data?, Bool) = switch item {
        case let .attachment(_, _, _, attachment):
            if let full = state.fullData { (full, true) } else { (attachment.decodedData, false) }
        case let .markdown(_, _, _, _, preloadedData, _, _, _):
            if let full = state.fullData { (full, true) } else { (preloadedData, false) }
        }
        guard let sourceData else { return }
        let signature = (hasFullData: hasFullData, byteCount: sourceData.count)
        if let existingSig = state.sharpenedSourceSignature,
           existingSig.hasFullData == signature.hasFullData,
           existingSig.byteCount == signature.byteCount {
            return
        }
        let currentWidth = state.fullBitmap?.cgImage.width ?? state.thumbnailBitmap?.cgImage.width ?? 0
        let currentHeight = state.fullBitmap?.cgImage.height ?? state.thumbnailBitmap?.cgImage.height ?? 0
        let hiRes = await OffMainWork.run(priority: .userInitiated) {
            ChatImageCodec.bitmap(
                from: sourceData,
                cacheKey: nil,
                maxDimension: HCLightboxInteractionPolicy.sharpenedMaxDimension
            )
        }
        guard !Task.isCancelled, let latest = statesByID[id], !latest.isAnimated else { return }
        // Discard stale thumbnail-derived sharpening if full original bytes arrived while decoding.
        if !hasFullData, latest.fullData != nil { return }
        if hasFullData, latest.fullData?.count != sourceData.count { return }
        if let hiRes, (hiRes.cgImage.width > currentWidth || hiRes.cgImage.height > currentHeight) {
            statesByID[id]?.sharpenedBitmap = hiRes
            statesByID[id]?.sharpenedSourceSignature = signature
        } else {
            // Replacement decode produced no improvement over `fullBitmap`: clear any superseded
            // thumbnail-derived sharpened bitmap so `displayedBitmap` shows the true original.
            statesByID[id]?.sharpenedBitmap = nil
            statesByID[id]?.sharpenedSourceSignature = signature
        }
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
        if !attachment.data.isEmpty, (state.thumbnailBitmap == nil || (!needsOriginal && state.fullData == nil)) {
            let decodedThumb = await OffMainWork.run(priority: .userInitiated) { () -> (ChatBitmap?, Data?, Bool) in
                let raw = attachment.decodedData
                let thumb = ChatImageCodec.attachmentBitmap(attachment)
                let animated = raw.map { MarkdownImageStore.detectAnimatedImage($0) } ?? false
                return (thumb, raw, animated)
            }
            guard !Task.isCancelled, scope.isActive,
                  store.sharedData.messageCacheUserEpoch == expectedUserEpoch else { return }
            var latest = statesByID[id] ?? state
            if let thumb = decodedThumb.0 { latest.thumbnailBitmap = thumb }
            if !needsOriginal {
                latest.fullData = decodedThumb.1
                latest.isAnimated = decodedThumb.2
                latest.hasAttemptedLoad = true
            }
            statesByID[id] = latest
            state = latest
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
        let decoded = await OffMainWork.run(priority: .userInitiated) { () -> (ChatBitmap?, Bool) in
            let bitmap = ChatImageCodec.bitmap(
                from: data,
                cacheKey: nil,
                maxDimension: HCLightboxInteractionPolicy.pageMaxDimension
            )
            let animated = MarkdownImageStore.detectAnimatedImage(data)
            return (bitmap, animated)
        }
        guard !Task.isCancelled, scope.isActive,
              store.sharedData.messageCacheUserEpoch == expectedUserEpoch else { return }

        if !cacheable {
            ChatImageMemoryCache.shared.remove(forKey: originalKey)
        }
        var latest = statesByID[id] ?? state
        if let bitmap = decoded.0 {
            if cacheable {
                ChatImageMemoryCache.shared.store(
                    bitmap.cgImage,
                    forKey: originalKey,
                    byteCost: bitmap.cgImage.bytesPerRow * bitmap.cgImage.height
                )
            }
            latest.fullBitmap = bitmap
            latest.sharpenedBitmap = nil
            latest.sharpenedSourceSignature = nil
        }
        latest.fullData = data
        latest.isAnimated = decoded.1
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
        let markdownStore = host?.markdownImageStore ?? store.accountSession?.markdownImageStore
        let slot = HCImageGalleryPolicy.markdownSlot(sessionKey: sessionKey, identity: identity)
        let hit = markdownStore?.decoded(forKey: slot)

        // Preserve the tapped row's preloaded bytes/bitmap over a refreshed shared cache entry,
        // reusing cached animation metadata only when the bytes match.
        if let preloadedBitmap, let preloadedData {
            state.fullBitmap = preloadedBitmap
            state.fullData = preloadedData
            state.hasAttemptedLoad = true
            if let hit, hit.data == preloadedData {
                state.isAnimated = hit.isAnimated
                statesByID[id] = state
                return
            }
            statesByID[id] = state
            let animated = await OffMainWork.run(priority: .utility) {
                MarkdownImageStore.detectAnimatedImage(preloadedData)
            }
            guard !Task.isCancelled else { return }
            statesByID[id]?.isAnimated = animated
            return
        }

        if let hit {
            state.fullBitmap = hit.bitmap
            state.fullData = hit.data
            state.isAnimated = hit.isAnimated
            state.hasAttemptedLoad = true
            statesByID[id] = state
            return
        }

        if state.fullBitmap != nil, state.fullData != nil { return }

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
            let prepared: MarkdownImageStore.Decoded? = await OffMainWork.run(priority: .userInitiated) {
                guard let bitmap = ChatImageCodec.bitmap(
                    from: cachedBytes,
                    cacheKey: nil,
                    maxDimension: HCLightboxInteractionPolicy.pageMaxDimension
                ) else { return nil }
                return MarkdownImageStore.Decoded.makeOffMain(data: cachedBytes, bitmap: bitmap)
            }
            guard !Task.isCancelled, scope.isActive,
                  store.sharedData.messageCacheUserEpoch == expectedUserEpoch else {
                state.isLoadingFull = false
                statesByID[id] = state
                return
            }
            state.isLoadingFull = false
            state.hasAttemptedLoad = true
            if let prepared {
                state.fullBitmap = prepared.bitmap
                state.fullData = cachedBytes
                state.isAnimated = prepared.isAnimated
                markdownStore?.storeDecoded(prepared, forKey: slot)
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
            let bytes = fetched.data
            let prepared: MarkdownImageStore.Decoded? = await OffMainWork.run(priority: .userInitiated) {
                guard let bitmap = ChatImageCodec.bitmap(
                    from: bytes,
                    cacheKey: nil,
                    maxDimension: HCLightboxInteractionPolicy.pageMaxDimension
                ) else { return nil }
                return MarkdownImageStore.Decoded.makeOffMain(data: bytes, bitmap: bitmap)
            }
            guard !Task.isCancelled, scope.isActive,
                  store.sharedData.messageCacheUserEpoch == expectedUserEpoch,
                  markdownStore.resetGeneration == resetGen else { return }

            var latest = statesByID[id] ?? state
            if let prepared {
                if fetched.cacheable {
                    markdownStore.storeDecoded(
                        prepared,
                        forKey: slot,
                        expectedResetGeneration: resetGen
                    )
                }
                latest.fullBitmap = prepared.bitmap
                latest.fullData = bytes
                latest.isAnimated = prepared.isAnimated
            }
            statesByID[id] = latest
            finishedWithoutCancel = true
        }
    }
}
