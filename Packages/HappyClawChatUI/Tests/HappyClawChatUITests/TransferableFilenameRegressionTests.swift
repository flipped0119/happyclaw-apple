import CoreGraphics
import Foundation
import Testing
@testable import HappyClawChatUI
import HappyClawFeatureSupport
import HappyClawKit

@Suite("Transferable filename sanitization & NSFileWrapper safety (FLP-461)")
struct TransferableFilenameRegressionTests {
    private func makeBitmap() throws -> ChatBitmap {
        let context = try #require(
            CGContext(
                data: nil,
                width: 4,
                height: 4,
                bitsPerComponent: 8,
                bytesPerRow: 16,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        return ChatBitmap(cgImage: try #require(context.makeImage()))
    }

    private func assertValidFileWrapperFilename(_ name: String) {
        let forbiddenScalars: Set<Unicode.Scalar> = ["/", "\\", ":"]
        #expect(!name.isEmpty)
        #expect(name.utf8.count <= HCTransferableFilename.maxUTF8ByteLength)
        #expect(!name.unicodeScalars.allSatisfy { $0 == "." })
        #expect(!name.unicodeScalars.contains { scalar in
            forbiddenScalars.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.newlines.contains(scalar)
        })

        let wrapper = FileWrapper(regularFileWithContents: Data("ok".utf8))
        wrapper.preferredFilename = name
        #expect(wrapper.preferredFilename == name)
    }

    @Test("HCTransferableFilename sanitizes nil, empty, whitespace, separators, dots, and control chars")
    func transferableFilenameSanitizesEdgeCases() {
        #expect(HCTransferableFilename.sanitize(nil) == "file")
        #expect(HCTransferableFilename.sanitize("") == "file")
        #expect(HCTransferableFilename.sanitize("   \t\n\r  ") == "file")
        #expect(HCTransferableFilename.sanitize("/") == "file")
        #expect(HCTransferableFilename.sanitize("///") == "file")
        #expect(HCTransferableFilename.sanitize(" / \\ : ") == "file")
        #expect(HCTransferableFilename.sanitize(".") == "file")
        #expect(HCTransferableFilename.sanitize("..") == "file")
        #expect(HCTransferableFilename.sanitize("...") == "file")
        #expect(HCTransferableFilename.sanitize("  ....  ") == "file")
        #expect(HCTransferableFilename.sanitize("/.") == "file")
        #expect(HCTransferableFilename.sanitize("/..") == "file")
        #expect(HCTransferableFilename.sanitize("/...") == "file")
        #expect(HCTransferableFilename.sanitize("\0\n\r") == "file")

        #expect(HCTransferableFilename.sanitize("/../secret/a.txt") == "..-secret-a.txt")
        #expect(HCTransferableFilename.sanitize("report\0name\nline\r.pdf") == "reportnameline.pdf")
        #expect(HCTransferableFilename.sanitize("2026/12/31: 复盘\\v1.md") == "2026-12-31- 复盘-v1.md")
        #expect(HCTransferableFilename.sanitize(".gitignore") == ".gitignore")
        #expect(HCTransferableFilename.sanitize("", fallback: "/") == "file")
        #expect(HCTransferableFilename.sanitize("...", fallback: "....") == "file")
        #expect(HCTransferableFilename.sanitize("...", fallback: "backup.md") == "backup.md")

        // Combining marks attached to path separators must not bypass scalar-level replacement.
        for combiningInput in ["a/\u{0301}b.txt", "a\\\u{0301}b.txt", "a:\u{0301}b.txt"] {
            let sanitized = HCTransferableFilename.sanitize(combiningInput)
            #expect(sanitized == "a-\u{0301}b.txt")
            assertValidFileWrapperFilename(sanitized)
        }

        #expect(HCTransferableFilename.sanitizeBase(nil, fallback: "HappyClaw-Image", extension: "png") == "HappyClaw-Image.png")
        #expect(HCTransferableFilename.sanitizeBase("", fallback: "HappyClaw-Chat", extension: "txt") == "HappyClaw-Chat.txt")
        #expect(HCTransferableFilename.sanitizeBase("...", fallback: "HappyClaw-Chat", extension: "txt") == "HappyClaw-Chat.txt")
        #expect(HCTransferableFilename.sanitizeBase("...", fallback: "....", extension: "txt") == "file.txt")
        #expect(HCTransferableFilename.sanitizeBase("photo.png", fallback: "HappyClaw-Image", extension: "png") == "photo.png")
        #expect(HCTransferableFilename.sanitizeBase("photo.PNG", fallback: "HappyClaw-Image", extension: "png") == "photo.PNG")
        #expect(HCTransferableFilename.sanitizeBase(".png", fallback: "HappyClaw-Image", extension: "png") == "HappyClaw-Image.png")
        #expect(HCTransferableFilename.sanitizeBase("a/b", fallback: "HappyClaw-Chat", extension: ".txt") == "a-b.txt")
        #expect(HCTransferableFilename.sanitizeBase("diagram", fallback: "HappyClaw-Mermaid", extension: "") == "diagram")
    }

    @Test("HCTransferableFilename bounds ASCII and multibyte UTF-8 lengths while preserving extensions")
    func transferableFilenameBoundsLengthAndPreservesExtensions() {
        let longASCII255 = String(repeating: "a", count: 255)
        let longBaseTxt = HCTransferableFilename.sanitizeBase(longASCII255, fallback: "HappyClaw-Chat", extension: "txt")
        assertValidFileWrapperFilename(longBaseTxt)
        #expect(longBaseTxt.hasSuffix(".txt"))
        #expect(longBaseTxt.utf8.count == HCTransferableFilename.maxUTF8ByteLength)

        let longAlreadySuffixed = HCTransferableFilename.sanitizeBase(
            "\(longASCII255).txt",
            fallback: "HappyClaw-Chat",
            extension: "txt"
        )
        assertValidFileWrapperFilename(longAlreadySuffixed)
        #expect(longAlreadySuffixed.hasSuffix(".txt"))
        #expect(longAlreadySuffixed.utf8.count == HCTransferableFilename.maxUTF8ByteLength)

        let longSanitizeWithExt = HCTransferableFilename.sanitize("\(String(repeating: "x", count: 300)).pdf")
        assertValidFileWrapperFilename(longSanitizeWithExt)
        #expect(longSanitizeWithExt.hasSuffix(".pdf"))
        #expect(longSanitizeWithExt.utf8.count == HCTransferableFilename.maxUTF8ByteLength)

        let longCJK = String(repeating: "复", count: 100) // 300 UTF-8 bytes
        let boundedCJK = HCTransferableFilename.sanitizeBase(longCJK, fallback: "HappyClaw-Chat", extension: "txt")
        assertValidFileWrapperFilename(boundedCJK)
        #expect(boundedCJK.hasSuffix(".txt"))
        #expect(boundedCJK.utf8.count <= HCTransferableFilename.maxUTF8ByteLength)

        let longEmoji = String(repeating: "👨‍👩‍👧‍👦", count: 20) // 500 UTF-8 bytes
        let boundedEmoji = HCTransferableFilename.sanitizeBase(longEmoji, fallback: "HappyClaw-Image", extension: "png")
        assertValidFileWrapperFilename(boundedEmoji)
        #expect(boundedEmoji.hasSuffix(".png"))
        #expect(boundedEmoji.utf8.count <= HCTransferableFilename.maxUTF8ByteLength)

        let dotsThenLetter = String(repeating: ".", count: 260) + "a"
        #expect(HCTransferableFilename.sanitize(dotsThenLetter, fallback: "safe.txt") == "safe.txt")
    }

    @Test("HCExportableFile handles filename fallbacks and root URL boundary safely")
    func exportableFileFilenameAndRootURLFallbacks() {
        let regularURL = URL(fileURLWithPath: "/tmp/HappyClawShare/report.xlsx")
        #expect(HCExportableFile(url: regularURL).filename == "report.xlsx")
        #expect(HCExportableFile(url: regularURL, filename: "custom.xlsx").filename == "custom.xlsx")
        #expect(HCExportableFile(url: regularURL, filename: "   ").filename == "report.xlsx")
        #expect(HCExportableFile(url: regularURL, filename: "/").filename == "report.xlsx")
        #expect(HCExportableFile(url: regularURL, filename: ".").filename == "report.xlsx")
        #expect(HCExportableFile(url: regularURL, filename: "..").filename == "report.xlsx")
        #expect(HCExportableFile(url: regularURL, filename: "...").filename == "report.xlsx")

        let rootURL = URL(fileURLWithPath: "/")
        #expect(HCExportableFile(url: rootURL).filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "   \n\t  ").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "/").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "..").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "...").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "/../secret/a.txt").filename == "..-secret-a.txt")
        #expect(HCExportableFile(url: rootURL, filename: "a\0b\nc.pdf").filename == "abc.pdf")
        #expect(HCExportableFile(url: rootURL, filename: "a/\u{0301}b.txt").filename == "a-\u{0301}b.txt")
    }

    @Test("All Transferable export types produce FileWrapper-safe preferredFilename values")
    func allTransferableExportsProduceValidFileWrapperPreferredFilenames() throws {
        let bitmap = try makeBitmap()
        let rootURL = URL(fileURLWithPath: "/")
        let payload = Data("ok".utf8)
        let encoded = payload.base64EncodedString()

        let adversarialInputs: [String?] = [
            nil,
            "",
            "   \t\n\r ",
            "/",
            "///",
            "/../secret/a.txt",
            ".",
            "..",
            "...",
            "\0\n\r",
            "a\0/b\\c:d\ne",
            "a/\u{0301}b.txt",
            "a\\\u{0301}b.txt",
            "a:\u{0301}b.txt",
            ".png",
            "already.png",
            "chat.txt",
            "技术复盘",
            String(repeating: "a", count: 255),
            String(repeating: "复", count: 100),
        ]

        for raw in adversarialInputs {
            let exportable = HCExportableFile(url: rootURL, filename: raw)
            assertValidFileWrapperFilename(exportable.filename)

            let defaultFilename = HCTransferableFilename.sanitize(raw, fallback: "file")
            assertValidFileWrapperFilename(defaultFilename)

            let rawValue = raw ?? ""
            for format in HCShareableImageTransfer.Format.allCases {
                let imageTransfer = HCShareableImageTransfer(data: payload, format: format, suggestedName: rawValue)
                assertValidFileWrapperFilename(imageTransfer.suggestedName)
                assertValidFileWrapperFilename(imageTransfer.exportFilename)
                #expect(imageTransfer.exportFilename.lowercased().hasSuffix(".\(format.fileExtension)"))
            }

            let base64Transfer = HCShareableImageTransfer(base64: encoded, mimeType: "image/png", suggestedName: rawValue)
            assertValidFileWrapperFilename(base64Transfer.exportFilename)

            let mermaidTransfer = HCMermaidPNGTransfer(bitmap: bitmap, suggestedName: rawValue)
            assertValidFileWrapperFilename(mermaidTransfer.suggestedName)
            assertValidFileWrapperFilename(mermaidTransfer.exportFilename)
            #expect(mermaidTransfer.exportFilename.lowercased().hasSuffix(".png"))

            let markdownExport = HCConversationMarkdownExport(title: rawValue, workspaceName: "HappyClaw", messages: [])
            assertValidFileWrapperFilename(markdownExport.exportFilename)
            #expect(markdownExport.exportFilename.lowercased().hasSuffix(".txt"))
        }
    }
}
