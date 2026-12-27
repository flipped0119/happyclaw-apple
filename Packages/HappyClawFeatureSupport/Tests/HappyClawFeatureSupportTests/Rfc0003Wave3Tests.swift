import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import HappyClawFeatureSupport

@Suite("RFC-0003 wave 3: outgoing image codec (P0-6)")
struct Rfc0003Wave3ImageCodecTests {
    private func png(width: Int, height: Int) throws -> Data {
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func size(ofBase64 base64: String) throws -> (width: Int, height: Int) {
        let data = try #require(Data(base64Encoded: base64))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(ChatImageCodec.pixelSize(of: source))
    }

    @Test("Small images pass through byte-for-byte without decoding")
    func passthrough() throws {
        let data = try png(width: 64, height: 32)
        let attachment = try #require(ChatImageCodec.makeOutgoingAttachment(from: data, fileName: "a.png"))
        #expect(attachment.mimeType == "image/png")
        #expect(attachment.data == data.base64EncodedString())
    }

    @Test("Oversized images are downscaled to the max dimension as JPEG, keeping aspect ratio")
    func downscale() throws {
        let data = try png(width: 4000, height: 1000)
        let attachment = try #require(ChatImageCodec.makeOutgoingAttachment(from: data, maxDimension: 1000))
        #expect(attachment.mimeType == "image/jpeg")
        let out = try size(ofBase64: attachment.data)
        #expect(out.width == 1000)
        #expect(out.height == 250)
    }

    @Test("Undecodable data is rejected")
    func rejectsGarbage() {
        #expect(ChatImageCodec.makeOutgoingAttachment(from: Data("not an image".utf8)) == nil)
    }

    @Test("Off-main variant returns the same result")
    func offMain() async throws {
        let data = try png(width: 10, height: 10)
        let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: data, fileName: "x.png")
        #expect(attachment?.data == data.base64EncodedString())
    }
}
