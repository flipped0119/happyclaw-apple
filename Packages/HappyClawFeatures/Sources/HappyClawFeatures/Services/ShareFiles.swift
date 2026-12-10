import Foundation
import CoreText
import ImageIO
import HappyClawCore

/// Files outlive the originating sheet because the OS may read them after dismissal.
enum ShareFiles {
    static func write(_ data: Data, name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HappyClawShare/\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent((name as NSString).lastPathComponent)
        try data.write(to: file, options: .atomic)
        return file
    }

    static func cleanExpired() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HappyClawShare", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) {
            if let date = try url.resourceValues(forKeys: [.creationDateKey]).creationDate, date < cutoff {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}

/// Core Text and ImageIO can lay out, rasterize and encode off the main actor.
/// Export expands tables to labeled rows so long cells wrap rather than clip.
enum ReplyImageEncoder {
    static func png(content: String, dark: Bool) throws -> Data {
        guard content.count <= 24_000 else { throw ExportError.tooLarge }
        let foreground = CGColor(gray: dark ? 0.94 : 0.12, alpha: 1)
        let background = CGColor(gray: dark ? 0.09 : 0.99, alpha: 1)
        let document = NSMutableAttributedString(string: "")
        func append(_ text: String, size: CGFloat = 18, mono: Bool = false) {
            let font = CTFontCreateWithName((mono ? "Menlo" : "Helvetica") as CFString, size, nil)
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): foreground
            ]
            document.append(NSAttributedString(string: text + "\n\n", attributes: attributes))
        }
        append("HappyClaw", size: 24)
        for block in MarkdownReader.parse(content) {
            switch block {
            case let .heading(_, level, text): append(text, size: level == 1 ? 28 : 22)
            case let .bullet(_, text): append("• " + text)
            case let .numbered(_, number, text): append(number + ". " + text)
            case let .task(_, checked, text): append((checked ? "☑ " : "☐ ") + text)
            case let .blockquote(_, text): append("▎ " + text)
            case let .codeBlock(_, language, code): append(language + "\n" + code, size: 15, mono: true)
            case let .table(_, headers, rows):
                if rows.isEmpty { append(headers.joined(separator: " | ")) }
                for row in rows {
                    append(headers.enumerated().map { index, title in title + ": " + (index < row.count ? row[index] : "") }.joined(separator: "\n"), size: 16)
                }
            case let .paragraph(_, text), let .math(_, text): append(text)
            case .divider: append("──────────────────")
            case let .image(_, alt, _): append("[图片" + (alt.isEmpty ? "" : "：" + alt) + "]")
            }
        }
        let framesetter = CTFramesetterCreateWithAttributedString(document)
        let width: CGFloat = 720, inset: CGFloat = 28
        let size = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil, CGSize(width: width - inset * 2, height: .greatestFiniteMagnitude), nil)
        let height = ceil(size.height) + inset * 2
        guard height <= 8_000 else { throw ExportError.tooLarge }
        guard let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ExportError.failed }
        context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let path = CGPath(rect: CGRect(x: inset, y: inset, width: width - inset * 2, height: height - inset * 2), transform: nil)
        CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(), path, nil), context)
        guard let image = context.makeImage() else { throw ExportError.failed }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { throw ExportError.failed }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ExportError.failed }
        return output as Data
    }
    private enum ExportError: LocalizedError {
        case tooLarge, failed
        var errorDescription: String? {
            switch self {
            case .tooLarge: "回复图片过长，请分享 Markdown 完整内容。"
            case .failed: "图片生成失败，请重试或分享 Markdown。"
            }
        }
    }
}
