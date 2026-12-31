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
        #expect(!name.isEmpty)
        #expect(name != ".")
        #expect(name != "..")
        #expect(!name.contains("/"))
        #expect(!name.contains("\\"))
        #expect(!name.contains(":"))
        #expect(!name.contains("\0"))
        #expect(!name.contains("\n"))
        #expect(!name.contains("\r"))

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
        #expect(HCTransferableFilename.sanitize("/.") == "file")
        #expect(HCTransferableFilename.sanitize("/..") == "file")
        #expect(HCTransferableFilename.sanitize("\0\n\r") == "file")

        #expect(HCTransferableFilename.sanitize("/../secret/a.txt") == "..-secret-a.txt")
        #expect(HCTransferableFilename.sanitize("report\0name\nline\r.pdf") == "reportnameline.pdf")
        #expect(HCTransferableFilename.sanitize("2026/12/31: 复盘\\v1.md") == "2026-12-31- 复盘-v1.md")
        #expect(HCTransferableFilename.sanitize(".gitignore") == ".gitignore")
        #expect(HCTransferableFilename.sanitize("", fallback: "/") == "file")

        #expect(HCTransferableFilename.sanitizeBase(nil, fallback: "HappyClaw-Image", extension: "png") == "HappyClaw-Image.png")
        #expect(HCTransferableFilename.sanitizeBase("", fallback: "HappyClaw-Chat", extension: "txt") == "HappyClaw-Chat.txt")
        #expect(HCTransferableFilename.sanitizeBase("photo.png", fallback: "HappyClaw-Image", extension: "png") == "photo.png")
        #expect(HCTransferableFilename.sanitizeBase("photo.PNG", fallback: "HappyClaw-Image", extension: "png") == "photo.PNG")
        #expect(HCTransferableFilename.sanitizeBase(".png", fallback: "HappyClaw-Image", extension: "png") == "HappyClaw-Image.png")
        #expect(HCTransferableFilename.sanitizeBase("a/b", fallback: "HappyClaw-Chat", extension: ".txt") == "a-b.txt")
        #expect(HCTransferableFilename.sanitizeBase("diagram", fallback: "HappyClaw-Mermaid", extension: "") == "diagram")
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

        let rootURL = URL(fileURLWithPath: "/")
        #expect(HCExportableFile(url: rootURL).filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "   \n\t  ").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "/").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "..").filename == "file")
        #expect(HCExportableFile(url: rootURL, filename: "/../secret/a.txt").filename == "..-secret-a.txt")
        #expect(HCExportableFile(url: rootURL, filename: "a\0b\nc.pdf").filename == "abc.pdf")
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
            "\0\n\r",
            "a\0/b\\c:d\ne",
            ".png",
            "already.png",
            "chat.txt",
            "技术复盘",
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
