import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import HappyClawFeatures

struct ShareCardPNGEncoderTests {
    /// RGBX pixels of a `width` x `height` test pattern: every pixel distinct per row and column.
    private func pattern(width: Int, height: Int, startRow: Int = 0) -> [UInt8] {
        var bytes: [UInt8] = []
        for y in startRow..<(startRow + height) {
            for x in 0..<width {
                bytes += [UInt8((x * 7 + y) & 0xFF), UInt8((y * 13) & 0xFF), UInt8((x ^ y) & 0xFF), 0xAA]
            }
        }
        return bytes
    }

    private func decode(_ png: Data) throws -> (width: Int, height: Int, rgba: [UInt8]) {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        #expect(drawn)
        return (image.width, image.height, rgba)
    }

    private func append(_ encoder: HCStreamingPNGEncoder, _ bytes: [UInt8], width: Int, rows: Int) throws {
        try bytes.withUnsafeBytes { try encoder.append(pixels: $0, bytesPerRow: width * 4, rows: rows) }
    }

    @Test func bandsDecodeToTheSamePixels() throws {
        let width = 37, height = 50
        let encoder = try HCStreamingPNGEncoder(width: width, height: height)
        // Uneven bands, as the exporter produces at the last band.
        var row = 0
        for rows in [16, 16, 16, 2] {
            try append(encoder, pattern(width: width, height: rows, startRow: row), width: width, rows: rows)
            row += rows
        }
        let png = try encoder.finish()
        #expect(Array(png.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let decoded = try decode(png)
        #expect(decoded.width == width && decoded.height == height)
        let expected = pattern(width: width, height: height)
        for i in stride(from: 0, to: expected.count, by: 4) {
            #expect(Array(decoded.rgba[i..<i + 3]) == Array(expected[i..<i + 3]), "pixel \(i / 4)")
            #expect(decoded.rgba[i + 3] == 255) // stored without alpha: opaque
        }
    }

    @Test func paddedRowsAreRead() throws {
        // A CGContext may pad rows; only the first width * 4 bytes of each row are pixels.
        let width = 3, height = 2, stride = 16
        var bytes = [UInt8](repeating: 0xEE, count: stride * height)
        for y in 0..<height { for x in 0..<width { bytes[y * stride + x * 4] = UInt8(10 * y + x) } }
        let encoder = try HCStreamingPNGEncoder(width: width, height: height)
        try bytes.withUnsafeBytes { try encoder.append(pixels: $0, bytesPerRow: stride, rows: height) }
        let decoded = try decode(try encoder.finish())
        #expect(decoded.rgba[0] == 0 && decoded.rgba[4] == 1 && decoded.rgba[12] == 10 && decoded.rgba[20] == 12)
    }

    @Test func largeImageSpansSeveralDataChunks() throws {
        // Noise does not compress, so the output passes the 256 KB IDAT chunk size.
        let width = 400, height = 300
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<(width * height * 4)).map { _ in UInt8.random(in: 0...255, using: &generator) }
        let encoder = try HCStreamingPNGEncoder(width: width, height: height)
        try append(encoder, bytes, width: width, rows: height)
        let png = try encoder.finish()
        #expect(png.count > 256 * 1024)
        let decoded = try decode(png)
        #expect(decoded.rgba[0] == bytes[0] && decoded.rgba[decoded.rgba.count - 2] == bytes[bytes.count - 2])
    }

    @Test func rejectsBadSizesExtraRowsAndEarlyFinish() throws {
        #expect(throws: HCStreamingPNGEncoder.Failure.invalidSize) { try HCStreamingPNGEncoder(width: 0, height: 5) }
        #expect(throws: HCStreamingPNGEncoder.Failure.invalidSize) { try HCStreamingPNGEncoder(width: 5, height: -1) }
        let encoder = try HCStreamingPNGEncoder(width: 2, height: 2)
        #expect(throws: HCStreamingPNGEncoder.Failure.tooManyRows) {
            try append(encoder, pattern(width: 2, height: 3), width: 2, rows: 3)
        }
        #expect(throws: HCStreamingPNGEncoder.Failure.shortRow) {
            try [UInt8](repeating: 0, count: 4).withUnsafeBytes { try encoder.append(pixels: $0, bytesPerRow: 8, rows: 1) }
        }
        try append(encoder, pattern(width: 2, height: 1), width: 2, rows: 1)
        #expect(throws: HCStreamingPNGEncoder.Failure.incomplete(rowsWritten: 1)) { try encoder.finish() }
        try append(encoder, pattern(width: 2, height: 1, startRow: 1), width: 2, rows: 1)
        _ = try encoder.finish()
        #expect(throws: HCStreamingPNGEncoder.Failure.finished) { try encoder.finish() }
        #expect(throws: HCStreamingPNGEncoder.Failure.finished) { try append(encoder, pattern(width: 2, height: 1), width: 2, rows: 1) }
    }

    @Test func checksumsMatchKnownValues() {
        var crc = CRC32()
        crc.update(Array("123456789".utf8))
        #expect(crc.value == 0xCBF4_3926)
        var adler = Adler32()
        adler.update(Array("Wikipedia".utf8))
        #expect(adler.value == 0x11E6_0398)
        // Long input exercises the periodic reduction.
        var long = Adler32()
        long.update([UInt8](repeating: 0xFF, count: 100_000))
        var reference: (a: UInt64, b: UInt64) = (1, 0)
        for _ in 0..<100_000 { reference.a = (reference.a + 0xFF) % 65521; reference.b = (reference.b + reference.a) % 65521 }
        #expect(long.value == UInt32(reference.b << 16 | reference.a))
    }
}
