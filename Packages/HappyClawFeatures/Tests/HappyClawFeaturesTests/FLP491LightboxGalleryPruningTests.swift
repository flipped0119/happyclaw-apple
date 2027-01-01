import CoreGraphics
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import Testing
@testable import HappyClawFeatures

@Suite("FLP-491 Lightbox Gallery Neighbor Memory Pruning")
struct FLP491LightboxGalleryPruningTests {
    private static func makeBitmap() throws -> ChatBitmap {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.3, green: 0.4, blue: 0.7, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return ChatBitmap(cgImage: try #require(ctx.makeImage()))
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
}
