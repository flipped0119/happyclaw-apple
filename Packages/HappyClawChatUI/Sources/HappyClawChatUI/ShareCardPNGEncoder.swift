import Accelerate
import Compression
import Foundation

/// Writes a PNG (8-bit RGB, sRGB) a band of rows at a time, so a very tall share card is never
/// held as one bitmap: only the band being drawn and the compressed output stay in memory.
///
/// Rows arrive as 4-byte pixels (RGBX or RGBA with opaque alpha; the fourth byte is dropped),
/// top row first. Each row is stored with PNG's "Up" filter, which suits text on flat colour.
/// The fourth byte is dropped with vImage; the filter is a byte-wise loop the compiler vectorizes.
public final class HCStreamingPNGEncoder {
    public enum Failure: Error, Equatable {
        case invalidSize
        case tooManyRows
        case shortRow
        case incomplete(rowsWritten: Int)
        case finished
        case deflate
        case convert
    }

    public let width: Int
    public let height: Int
    public private(set) var rowsWritten = 0

    private var output = Data()
    private let sink = Sink()
    private let filter: OutputFilter
    private var adler = Adler32()
    /// The previous row's RGB bytes (zero before the first row, as the filter defines).
    private var previousRow: [UInt8]
    /// The row being written, as RGB.
    private var rgbRow: [UInt8]
    /// The filter-type byte followed by the filtered row.
    private var currentRow: [UInt8]
    private var isFinished = false
    /// Compressed bytes are flushed into IDAT chunks of about this size.
    private static let chunkSize = 256 * 1024

    private final class Sink {
        var pending = Data()
    }

    public init(width: Int, height: Int) throws {
        // A PNG dimension is a 31-bit number; the row buffers must also stay allocatable.
        guard width > 0, height > 0, width <= 1 << 20, height <= Int(Int32.max) else { throw Failure.invalidSize }
        self.width = width
        self.height = height
        previousRow = Array(repeating: 0, count: width * 3)
        rgbRow = Array(repeating: 0, count: width * 3)
        currentRow = Array(repeating: 0, count: 1 + width * 3)
        let sink = self.sink
        do {
            filter = try OutputFilter(.compress, using: .zlib) { chunk in
                if let chunk { sink.pending.append(chunk) }
            }
        } catch {
            throw Failure.deflate
        }
        output.append(contentsOf: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var header = Data()
        header.appendBigEndian(UInt32(width))
        header.appendBigEndian(UInt32(height))
        header.append(contentsOf: [8, 2, 0, 0, 0]) // 8-bit, truecolour, deflate, adaptive filtering, no interlace
        writeChunk("IHDR", header)
        writeChunk("sRGB", Data([0])) // perceptual
        // zlib stream header (deflate, 32 KB window, default level); the body comes from `filter`.
        sink.pending.append(contentsOf: [0x78, 0x9C])
    }

    /// Appends `rows` rows of 4-byte pixels, `bytesPerRow` apart, starting at `pixels`.
    public func append(pixels: UnsafeRawBufferPointer, bytesPerRow: Int, rows: Int) throws {
        guard !isFinished else { throw Failure.finished }
        guard rows >= 0 else { return }
        guard rowsWritten + rows <= height else { throw Failure.tooManyRows }
        guard bytesPerRow >= width * 4, pixels.count >= (rows > 0 ? (rows - 1) * bytesPerRow + width * 4 : 0) else {
            throw Failure.shortRow
        }
        guard rows > 0, let source = pixels.baseAddress else { return }
        for row in 0..<rows {
            try convert(UnsafeMutableRawPointer(mutating: source + row * bytesPerRow))
            currentRow.withUnsafeMutableBufferPointer { current in
                rgbRow.withUnsafeBufferPointer { rgb in
                    previousRow.withUnsafeBufferPointer { previous in
                        current[0] = 2 // Up
                        for i in 0..<rgb.count { current[i + 1] = rgb[i] &- previous[i] }
                    }
                }
            }
            swap(&previousRow, &rgbRow)
            adler.update(currentRow)
            do { try filter.write(currentRow) } catch { throw Failure.deflate }
            rowsWritten += 1
            flushCompressed(final: false)
        }
    }

    /// Ends the image and returns the PNG; every row must have been appended.
    public func finish() throws -> Data {
        guard !isFinished else { throw Failure.finished }
        guard rowsWritten == height else { throw Failure.incomplete(rowsWritten: rowsWritten) }
        isFinished = true
        do { try filter.finalize() } catch { throw Failure.deflate }
        sink.pending.appendBigEndian(adler.value)
        flushCompressed(final: true)
        writeChunk("IEND", Data())
        let png = output
        output = Data()
        return png
    }

    /// Drops the fourth byte of the `width` pixels at `line` into `rgbRow`.
    private func convert(_ line: UnsafeMutableRawPointer) throws {
        let width = vImagePixelCount(width)
        let error: vImage_Error = rgbRow.withUnsafeMutableBytes { rgb in
            var source = vImage_Buffer(data: line, height: 1, width: width, rowBytes: Int(width) * 4)
            var destination = vImage_Buffer(data: rgb.baseAddress, height: 1, width: width, rowBytes: rgb.count)
            return vImageConvert_RGBA8888toRGB888(&source, &destination, vImage_Flags(kvImageNoFlags))
        }
        guard error == kvImageNoError else { throw Failure.convert }
    }

    private func flushCompressed(final: Bool) {
        while sink.pending.count >= Self.chunkSize || (final && !sink.pending.isEmpty) {
            let count = min(sink.pending.count, Self.chunkSize)
            writeChunk("IDAT", sink.pending.prefix(count))
            sink.pending.removeFirst(count)
        }
    }

    private func writeChunk(_ type: String, _ data: Data) {
        let typeBytes = Data(type.utf8)
        output.appendBigEndian(UInt32(data.count))
        output.append(typeBytes)
        output.append(data)
        var crc = CRC32()
        crc.update(typeBytes)
        crc.update(data)
        output.appendBigEndian(crc.value)
    }
}

/// CRC-32 (ISO 3309), as PNG chunks use.
public struct CRC32 {
    private static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    private var crc: UInt32 = 0xFFFF_FFFF
    public var value: UInt32 { crc ^ 0xFFFF_FFFF }

    public mutating func update<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        for byte in bytes { crc = Self.table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    }
}

/// Adler-32, the zlib stream checksum.
public struct Adler32 {
    private var a: UInt32 = 1
    private var b: UInt32 = 0
    public var value: UInt32 { b << 16 | a }

    public mutating func update(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { buffer in
            // 5552 bytes is the most that can be summed before the 32-bit sums must be reduced.
            var index = 0
            while index < buffer.count {
                let end = min(index + 5552, buffer.count)
                for i in index..<end {
                    a &+= UInt32(buffer[i])
                    b &+= a
                }
                a %= 65521
                b %= 65521
                index = end
            }
        }
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        append(contentsOf: [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }
}
