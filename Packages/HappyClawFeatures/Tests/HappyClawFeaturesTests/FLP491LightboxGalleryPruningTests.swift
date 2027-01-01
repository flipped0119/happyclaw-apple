import CoreGraphics
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import ImageIO
import Testing
@testable import HappyClawFeatures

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
        model.setTestStateForSharpening(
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
        model.setTestStateForSharpening(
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
}
