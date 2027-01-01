import CoreGraphics
import Foundation
import HappyClawKit
import HappyClawSession
import ImageIO
import Testing
@testable import HappyClawFeatureSupport

@Suite("FLP-491 MarkdownImageStore Off-Main Fingerprint, Animated Detection & Bounded LRU")
struct FLP491MarkdownImageStoreLRUTests {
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
        ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return ChatBitmap(cgImage: try #require(ctx.makeImage()))
    }

    private static func makeGIF(frames: Int) throws -> Data {
        let bitmap = try makeBitmap()
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "com.compuserve.gif" as CFString, frames, nil))
        let props = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
        for _ in 0 ..< frames {
            CGImageDestinationAddImage(dest, bitmap.cgImage, props)
        }
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test("makeOffMain precomputes SHA-256 fingerprint and animated flag off the main actor")
    func offMainPreparedDecodedCarriesFingerprintAndAnimationFlag() throws {
        let bitmap = try Self.makeBitmap()
        let animatedGIF = try Self.makeGIF(frames: 2)
        let staticGIF = try Self.makeGIF(frames: 1)

        let preparedAnimated = MarkdownImageStore.Decoded.makeOffMain(data: animatedGIF, bitmap: bitmap)
        #expect(preparedAnimated.isAnimated)
        #expect(!preparedAnimated.fingerprint.isEmpty)

        let preparedStatic = MarkdownImageStore.Decoded.makeOffMain(data: staticGIF, bitmap: bitmap)
        #expect(!preparedStatic.isAnimated)
        #expect(!preparedStatic.fingerprint.isEmpty)
        #expect(preparedAnimated.fingerprint != preparedStatic.fingerprint)
    }

    @Test("decodedKeysByFingerprint stays strictly bounded under LRU cap and cleans up on evictDecoded")
    @MainActor
    func decodedFingerprintIndexIsBoundedByLRU() throws {
        let store = MarkdownImageStore()
        let bitmap = try Self.makeBitmap()
        let total = MarkdownImageStore.decodedFingerprintLimit + 80

        for i in 0 ..< total {
            let payload = Data("unique-image-payload-\(i)".utf8)
            let decoded = MarkdownImageStore.Decoded(
                data: payload,
                bitmap: bitmap,
                fingerprint: "fp-\(i)",
                isAnimated: false
            )
            store.storeDecoded(decoded, forKey: "slot-\(i)")
        }

        #expect(store.decodedFingerprintCount <= MarkdownImageStore.decodedFingerprintLimit)
        #expect(store.decodedFingerprintCount > 0)

        // Evicting a slot removes its fingerprint when no other slot references it.
        let beforeEvict = store.decodedFingerprintCount
        store.evictDecoded(forKey: "slot-\(total - 1)")
        #expect(store.decodedFingerprintCount == beforeEvict - 1)

        // Identical bytes loaded under hundreds of distinct slots also stay bounded by decodedSlotLimit,
        // and pruned slots are evicted from decodedCache together with their reverse mappings.
        let repeatedStore = MarkdownImageStore()
        let sharedBytes = Data("same-bytes-every-slot".utf8)
        for i in 0 ..< (MarkdownImageStore.decodedSlotLimit + 90) {
            let decoded = MarkdownImageStore.Decoded(
                data: sharedBytes,
                bitmap: bitmap,
                fingerprint: "shared-fp",
                isAnimated: false
            )
            repeatedStore.storeDecoded(decoded, forKey: "repeated-slot-\(i)")
        }
        #expect(repeatedStore.decodedFingerprintCount == 1)
        #expect(repeatedStore.decodedSlotMappingCount <= MarkdownImageStore.decodedSlotLimit)
        // Oldest pruned slot was evicted from decodedCache in lockstep with its mapping.
        #expect(repeatedStore.decoded(forKey: "repeated-slot-0") == nil)
        #expect(repeatedStore.decoded(forKey: "repeated-slot-\(MarkdownImageStore.decodedSlotLimit + 89)") != nil)
    }

    @Test("No-store workspace response evicts previously cached decoded bitmaps")
    @MainActor
    func noStoreWorkspaceResponseEvictsPreviouslyCachedDecodedBitmap() async throws {
        let bitmap = try Self.makeBitmap()
        let payload = Data("sensitive-no-store-image".utf8)
        let store = MarkdownImageStore()
        let prepared = MarkdownImageStore.Decoded.makeOffMain(data: payload, bitmap: bitmap)
        store.storeDecoded(prepared, forKey: "slot-no-store")
        #expect(store.decoded(forKey: "slot-no-store") != nil)

        let client = HappyClawAPIClient(baseURL: try #require(URL(string: "https://example.com")))
        let workspace = MarkdownImageStore.WorkspaceContext(
            client: client,
            workspaceJid: "web:w1",
            sessionId: "s1",
            cachedDownload: { _, _, _ in
                MarkdownImageStore.CachedDownloadResult(data: payload, cacheable: false)
            }
        )
        let scope = AccountTaskScope()
        let result = await store.loadWithPolicy(.workspace("secret.png"), workspace: workspace, scope: scope)
        #expect(result?.cacheable == false)
        #expect(store.decoded(forKey: "slot-no-store") == nil)
    }
}
