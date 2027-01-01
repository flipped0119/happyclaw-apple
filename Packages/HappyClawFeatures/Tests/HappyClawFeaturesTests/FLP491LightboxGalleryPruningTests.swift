import CoreGraphics
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import ImageIO
import Testing
@testable import HappyClawFeatures

@MainActor
private final class StubGalleryHost: ChatUIHostContext {
    let accountToken = "test-account"
    let loginGeneration = UUID()
    let markdownImageStore: MarkdownImageStore?
    let taskScope = AccountTaskScope()

    init(markdownImageStore: MarkdownImageStore?) {
        self.markdownImageStore = markdownImageStore
    }

    func showToast(_ message: String) {}
    func loadMarkdownImage(_ source: MarkdownImageSource, sessionKey: String?) async -> Data? { nil }
}

@Suite("FLP-491 Lightbox Gallery Neighbor Memory Pruning & Sharpening")
struct FLP491LightboxGalleryPruningTests {
    private static func makeBitmap(width: Int = 4, height: Int = 4) throws -> ChatBitmap {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.3, green: 0.4, blue: 0.7, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ChatBitmap(cgImage: try #require(ctx.makeImage()))
    }

    private static func makePNGData(width: Int, height: Int) throws -> Data {
        let bitmap = try makeBitmap(width: width, height: height)
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, bitmap.cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private static func makeAnimatedGIFData(width: Int = 8, height: Int = 8, frames: Int = 2) throws -> Data {
        let bitmap = try makeBitmap(width: width, height: height)
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "com.compuserve.gif" as CFString, frames, nil))
        let props = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
        for _ in 0 ..< frames {
            CGImageDestinationAddImage(dest, bitmap.cgImage, props)
        }
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @MainActor
    private static func makeStore() -> AppStore {
        let suite = TestDefaults.suite(named: "flp491-gallery-\(UUID().uuidString)") ?? .standard
        return AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: suite,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            persistsSessionState: false
        )
    }

    @Test("ChatImageGalleryModel retains only active page and immediate neighbors (index-1...index+1)")
    @MainActor
    func galleryModelPrunesOutsideNeighborWindow() throws {
        let bitmap = try Self.makeBitmap()
        let items: [HCImageGalleryItem] = (0 ..< 8).map { i in
            let id = "workspace:img\(i).png"
            return .markdown(
                source: .workspace("img\(i).png"),
                alt: "Image \(i)",
                sessionKey: "s1",
                baseDirectory: nil,
                preloadedData: Data("img-\(i)".utf8),
                preloadedBitmap: bitmap,
                identity: id,
                saveKey: "md:s1|\(id)"
            )
        }
        let collection = HCImageGalleryCollection(items: items, initialIndex: 0)
        let model = ChatImageGalleryModel()

        model.seedNeighborPages(from: collection, around: 0, markdownStore: nil)
        #expect(model.cachedPageIDs == Set([items[0].id, items[1].id]))

        model.seedNeighborPages(from: collection, around: 4, markdownStore: nil)
        #expect(model.cachedPageIDs == Set([items[3].id, items[4].id, items[5].id]))

        model.seedNeighborPages(from: collection, around: 7, markdownStore: nil)
        #expect(model.cachedPageIDs == Set([items[6].id, items[7].id]))
    }

    @Test("Zoom sharpening replaces thumbnail-derived bitmap once original arrives and releases on zoom-out")
    @MainActor
    func sharpeningReplacesSupersededThumbnailAndReleasesOnZoomOut() async throws {
        let thumbData = try Self.makePNGData(width: 64, height: 64)
        let originalData = try Self.makePNGData(width: 512, height: 512)
        let tinyThumbBitmap = try Self.makeBitmap(width: 16, height: 16)
        let originalBitmap = try Self.makeBitmap(width: 512, height: 512)

        let attachment = MessageAttachment(
            type: "image",
            data: thumbData.base64EncodedString(),
            mimeType: "image/png",
            name: "photo.png",
            hasOriginal: true
        )
        let item = HCImageGalleryItem.attachment(
            chatJid: "web:w1",
            messageId: "m1",
            attachmentIndex: 0,
            attachment: attachment
        )
        let collection = HCImageGalleryCollection(items: [item], initialIndex: 0)
        let model = ChatImageGalleryModel()
        model.seedNeighborPages(from: collection, around: 0, markdownStore: nil)
        model.setPageStateForTesting(
            id: item.id,
            thumbnail: tinyThumbBitmap,
            full: nil,
            fullData: nil
        )

        // Zooming while only thumbnail exists sharpens from thumbnail (64x64 > 16x16).
        await model.updateSharpening(for: item, isZoomed: true)
        #expect(model.pageState(for: item, markdownStore: nil).displayedBitmap?.cgImage.width == 64)

        // Original arrives (512x512, already within 2048px page cap): re-running sharpening must NOT
        // keep the old 64x64 thumbnail-derived sharpenedBitmap shadowing the 512x512 original.
        model.setPageStateForTesting(
            id: item.id,
            thumbnail: tinyThumbBitmap,
            full: originalBitmap,
            fullData: originalData
        )
        await model.updateSharpening(for: item, isZoomed: true)
        let afterOriginal = model.pageState(for: item, markdownStore: nil)
        #expect(afterOriginal.sharpenedBitmap == nil)
        #expect(afterOriginal.displayedBitmap?.cgImage.width == 512)

        // Zooming back to 1x releases sharpening signature cleanly.
        model.releaseSharpenedBitmap(for: item.id)
        #expect(model.pageState(for: item, markdownStore: nil).sharpenedBitmap == nil)
    }

    @Test("Preloaded tapped markdown image takes precedence over overwritten shared cache in same slot")
    @MainActor
    func markdownPreloadedVersionWinsOverOverwrittenSharedCache() async throws {
        let sessionKey = "s1"
        let identity = "workspace:chart.png"
        let slot = HCImageGalleryPolicy.markdownSlot(sessionKey: sessionKey, identity: identity)

        let v1Data = try Self.makeAnimatedGIFData(width: 12, height: 12, frames: 2)
        let v1Bitmap = try Self.makeBitmap(width: 12, height: 12)
        let v2Data = try Self.makePNGData(width: 48, height: 48)
        let v2Bitmap = try Self.makeBitmap(width: 48, height: 48)

        let markdownStore = MarkdownImageStore()
        markdownStore.storeDecoded(
            MarkdownImageStore.Decoded.makeOffMain(data: v2Data, bitmap: v2Bitmap),
            forKey: slot
        )

        let tappedOlderItem = HCImageGalleryItem.markdown(
            source: .workspace("chart.png"),
            alt: "chart v1",
            sessionKey: sessionKey,
            baseDirectory: nil,
            preloadedData: v1Data,
            preloadedBitmap: v1Bitmap,
            identity: identity,
            saveKey: "md:\(slot)|msg-old"
        )
        let unpreloadedNewerItem = HCImageGalleryItem.markdown(
            source: .workspace("chart.png"),
            alt: "chart v2",
            sessionKey: sessionKey,
            baseDirectory: nil,
            preloadedData: nil,
            preloadedBitmap: nil,
            identity: identity,
            saveKey: "md:\(slot)|msg-new"
        )

        let collection = HCImageGalleryCollection(
            items: [tappedOlderItem, unpreloadedNewerItem],
            initialIndex: 0
        )
        let model = ChatImageGalleryModel()
        let appStore = Self.makeStore()
        let host = StubGalleryHost(markdownImageStore: markdownStore)
        let epoch = appStore.sharedData.messageCacheUserEpoch

        // Initial seeding and synchronous pageState must use the tapped v1 bytes/bitmap, not cached v2.
        model.seedNeighborPages(from: collection, around: 0, markdownStore: markdownStore)
        let seededOld = model.pageState(for: tappedOlderItem, markdownStore: markdownStore)
        #expect(seededOld.fullData == v1Data)
        #expect(seededOld.fullBitmap?.cgImage === v1Bitmap.cgImage)
        #expect(seededOld.hasAttemptedLoad)

        // Neighbor without preloaded data still falls back to the shared cache (v2).
        let seededNew = model.pageState(for: unpreloadedNewerItem, markdownStore: markdownStore)
        #expect(seededNew.fullData == v2Data)
        #expect(seededNew.fullBitmap?.cgImage === v2Bitmap.cgImage)
        #expect(!seededNew.isAnimated)
        #expect(seededNew.hasAttemptedLoad)

        // Async loadIfNeeded must preserve v1 over the overwritten cache and detect v1's animation flag.
        await model.loadIfNeeded(tappedOlderItem, store: appStore, host: host, expectedUserEpoch: epoch)
        let loadedOld = model.pageState(for: tappedOlderItem, markdownStore: markdownStore)
        #expect(loadedOld.fullData == v1Data)
        #expect(loadedOld.fullBitmap?.cgImage === v1Bitmap.cgImage)
        #expect(loadedOld.isAnimated)
        #expect(loadedOld.hasAttemptedLoad)

        // Fresh model calling loadIfNeeded directly (without prior seed) also prefers preloaded v1.
        let directModel = ChatImageGalleryModel()
        await directModel.loadIfNeeded(tappedOlderItem, store: appStore, host: host, expectedUserEpoch: epoch)
        let directLoaded = directModel.pageState(for: tappedOlderItem, markdownStore: markdownStore)
        #expect(directLoaded.fullData == v1Data)
        #expect(directLoaded.fullBitmap?.cgImage === v1Bitmap.cgImage)
        #expect(directLoaded.isAnimated)

        // Cancelled loadIfNeeded keeps preloaded v1 and never overwrites it with cached v2.
        let cancelledModel = ChatImageGalleryModel()
        let cancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await cancelledModel.loadIfNeeded(tappedOlderItem, store: appStore, host: host, expectedUserEpoch: epoch)
        }
        await cancelledTask.value
        let cancelledState = cancelledModel.pageState(for: tappedOlderItem, markdownStore: markdownStore)
        #expect(cancelledState.fullData == v1Data)
        #expect(cancelledState.fullBitmap?.cgImage === v1Bitmap.cgImage)
    }
}
