import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("Workspace file classification & preview logic")
struct WorkspaceFilePreviewLogicTests {
    @Test("WorkspaceFileKind classifies markdown, csv/tsv, json, text, image, pdf, quickLook, and other")
    func classifiesAllFileKinds() {
        #expect(WorkspaceFileKind.classify("README.md") == .markdown)
        #expect(WorkspaceFileKind.classify("notes.MARKDOWN") == .markdown)
        #expect(WorkspaceFileKind.classify("architecture.mmd") == .mermaid)
        #expect(WorkspaceFileKind.classify("diagrams/flow.MERMAID") == .mermaid)
        #expect(WorkspaceFileKind.isEditable("architecture.mmd") == false)
        #expect(WorkspaceFileKind.isEditable("diagrams/flow.MERMAID") == false)
        #expect(WorkspaceFileKind.classify("report.csv") == .csv)
        #expect(WorkspaceFileKind.classify("metrics.TSV") == .csv)
        #expect(WorkspaceFileKind.classify("config.json") == .json)
        #expect(WorkspaceFileKind.classify("logs.jsonl") == .text)
        #expect(WorkspaceFileKind.classify("App.swift") == .text)
        #expect(WorkspaceFileKind.classify("src/view.vue") == .text)
        #expect(WorkspaceFileKind.classify("Makefile") == .text)
        #expect(WorkspaceFileKind.classify("Dockerfile") == .text)
        #expect(WorkspaceFileKind.classify(".gitignore") == .text)
        #expect(WorkspaceFileKind.classify("photo.heic") == .image)
        #expect(WorkspaceFileKind.classify("paper.pdf") == .pdf)
        for name in ["deck.pptx", "sheet.xlsx", "spec.docx", "doc.pages", "budget.numbers", "slides.key", "demo.mp4", "clip.mov", "song.mp3", "voice.m4a", "logo.svg", "model.usdz", "event.ics"] {
            #expect(WorkspaceFileKind.classify(name) == .quickLook, "Expected quickLook for \(name)")
            #expect(WorkspaceFileKind.classify(name).isPreviewable == true)
            #expect(WorkspaceFileKind.classify(name).isTextBased == false)
        }
        for name in ["archive.zip", "backup.tar.gz", "app.dmg", "blob.bin"] {
            #expect(WorkspaceFileKind.classify(name) == .other, "Expected other for \(name)")
            #expect(WorkspaceFileKind.classify(name).isPreviewable == false)
        }
        #expect(WorkspaceFileKind.markdown.isTextBased == true)
        #expect(WorkspaceFileKind.mermaid.isTextBased == true)
        #expect(WorkspaceFileKind.mermaid.isPreviewable == true)
        #expect(WorkspaceFileKind.csv.isTextBased == true)
        #expect(WorkspaceFileKind.json.isTextBased == true)
        #expect(WorkspaceFileKind.text.isTextBased == true)
        #expect(WorkspaceFileKind.pdf.isPreviewable == true)
    }

    @Test("RFC 4180 CSV parser handles quotes, escaped quotes, embedded delimiters/newlines, CRLF, and BOM")
    func parsesRFC4180CSV() throws {
        let csv = "\u{FEFF}Name,Notes,Amount\r\n\"Alice, Bob\",\"Line 1\r\nLine \"\"2\"\"\",120\r\nCharlie,Simple,300\r\n"
        let parsed = WorkspaceFilePreviewLogic.parseTabular(csv, delimiter: ",")
        #expect(parsed.headers == ["Name", "Notes", "Amount"])
        try #require(parsed.rows.count == 2)
        #expect(parsed.rows[0] == ["Alice, Bob", "Line 1\r\nLine \"2\"", "120"])
        #expect(parsed.rows[1] == ["Charlie", "Simple", "300"])
        #expect(parsed.totalRowCount == 2)
        #expect(parsed.isTruncated == false)
    }

    @Test("TSV parser uses tab delimiter and normalizes jagged columns")
    func parsesTSVAndNormalizesColumns() {
        #expect(WorkspaceFilePreviewLogic.csvDelimiter(for: "data/scores.tsv") == "\t")
        #expect(WorkspaceFilePreviewLogic.csvDelimiter(for: "data/scores.csv") == ",")

        let tsv = "ID\tName\n1\tAlpha\tExtra\n2"
        let parsed = WorkspaceFilePreviewLogic.parseTabular(tsv, delimiter: "\t")
        #expect(parsed.headers == ["ID", "Name", "列 3"])
        #expect(parsed.rows == [
            ["1", "Alpha", "Extra"],
            ["2", "", ""],
        ])
    }

    @Test("CSV parser enforces maxRows cap (including 0) and preserves trailing empty cells")
    func enforcesCSVRowCap() {
        let lines = ["col1,col2"] + (1...12).map { "r\($0),\($0)" }
        let parsed = WorkspaceFilePreviewLogic.parseTabular(lines.joined(separator: "\n"), maxRows: 5)
        #expect(parsed.headers == ["col1", "col2"])
        #expect(parsed.rows.count == 5)
        #expect(parsed.rows.first == ["r1", "1"])
        #expect(parsed.rows.last == ["r5", "5"])
        #expect(parsed.totalRowCount == 12)
        #expect(parsed.isTruncated == true)

        let zeroCap = WorkspaceFilePreviewLogic.parseTabular("a,b\n1,2\n3,4", maxRows: 0)
        #expect(zeroCap.headers == ["a", "b"])
        #expect(zeroCap.rows.isEmpty)
        #expect(zeroCap.totalRowCount == 2)
        #expect(zeroCap.isTruncated == true)

        let trailingEmpty = WorkspaceFilePreviewLogic.parseTabular("a,b\n1,")
        #expect(trailingEmpty.headers == ["a", "b"])
        #expect(trailingEmpty.rows == [["1", ""]])

        // Adversarial wide single row + many short rows must cap columns in O(rows * maxColumns) memory.
        let wideRow = (1...1200).map { "c\($0)" }.joined(separator: ",")
        let shortRows = Array(repeating: "x,y", count: 40).joined(separator: "\n")
        let wideParsed = WorkspaceFilePreviewLogic.parseTabular(wideRow + "\n" + shortRows, maxRows: 50, maxColumns: 100)
        #expect(wideParsed.headers.count == 100)
        #expect(wideParsed.totalColumnCount == 1200)
        #expect(wideParsed.hasTruncatedColumns == true)
        #expect(wideParsed.rows.count == 40)
        #expect(wideParsed.rows.allSatisfy { $0.count == 100 })
        #expect(wideParsed.suggestedColumnWidths.count == 100)

        // Rows beyond maxRows still contribute to totalColumnCount without allocating cell buffers.
        let beyondCap = WorkspaceFilePreviewLogic.parseTabular("a,b\n1,2\n1,2,3,4,5", maxRows: 1, maxColumns: 3)
        #expect(beyondCap.rows == [["1", "2"]])
        #expect(beyondCap.totalRowCount == 2)
        #expect(beyondCap.isTruncated == true)
        #expect(beyondCap.totalColumnCount == 5)
        #expect(beyondCap.hasTruncatedColumns == true)
    }

    @Test("Bare inline code identifiers like process.env or dict.key are not misclassified as workspace files")
    func bareInlineCodeAmbiguousExtensionsExcluded() {
        let prose = "检查 `process.env`、`dict.key` 和 `mutex.lock`，但保留 `README.md` 与 `docs/deck.key`。"
        #expect(WorkspacePath.references(in: prose) == ["README.md", "docs/deck.key"])
    }

    @Test("CSV parser handles empty input and unclosed quote without crashing")
    func handlesEmptyAndMalformedCSV() {
        let empty = WorkspaceFilePreviewLogic.parseTabular("")
        #expect(empty.headers.isEmpty)
        #expect(empty.rows.isEmpty)

        let unclosed = WorkspaceFilePreviewLogic.parseTabular("a,b\n1,\"unterminated")
        #expect(unclosed.headers == ["a", "b"])
        #expect(unclosed.rows == [["1", "unterminated"]])
    }

    @Test("JSON formatter pretty-prints containers, handles scalar fragments safely, and reports invalid JSON")
    func formatsJSONSafely() {
        let objectResult = WorkspaceFilePreviewLogic.formatJSON(#"{"b":1,"a":"https://example.test/x"}"#)
        #expect(objectResult.isValid == true)
        #expect(objectResult.errorDescription == nil)
        #expect(objectResult.prettyText.contains("\"a\" : \"https://example.test/x\""))
        #expect(objectResult.prettyText.contains("\n"))

        // UTF-8 BOM prefixed JSON must parse and pretty-print cleanly.
        let bomResult = WorkspaceFilePreviewLogic.formatJSON("\u{FEFF}{\"ok\":true}")
        #expect(bomResult.isValid == true)
        #expect(bomResult.prettyText.contains("\"ok\" : true"))

        // Scalar JSON fragments must not trigger NSInvalidArgumentException in JSONSerialization.data.
        for scalar in ["true", "42", "\"hello\"", "null"] {
            let result = WorkspaceFilePreviewLogic.formatJSON(scalar)
            #expect(result.isValid == true, "Scalar \(scalar) should be valid")
            #expect(result.prettyText == scalar)
        }

        let invalid = WorkspaceFilePreviewLogic.formatJSON("{broken:")
        #expect(invalid.isValid == false)
        #expect(invalid.prettyText == "{broken:")
        #expect(invalid.errorDescription != nil)

        let empty = WorkspaceFilePreviewLogic.formatJSON("   ")
        #expect(empty.isValid == false)
    }

    @Test("isFilePlaceholderOnly folds auto-generated file placeholders and keeps real prose")
    func detectsFilePlaceholderOnly() {
        let fileAttachment = MessageAttachment(type: "file", data: "", mimeType: "application/pdf", name: "report.pdf", path: "output/report.pdf")
        let imageAttachment = MessageAttachment(type: "image", data: "AAAA", mimeType: "image/png")

        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("[文件: report.pdf]", attachments: [fileAttachment]) == true)
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("[文件：report.pdf]\n[文件: data.csv]", attachments: [fileAttachment]) == true)
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("  [File: report.pdf]  \n", attachments: [fileAttachment]) == true)
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("[文件: report [v2].pdf]", attachments: [fileAttachment]) == true)
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("   ", attachments: [fileAttachment]) == true)

        // Real prose stays visible, including prose after a bracketed placeholder.
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("已生成报告，请查收：\n[文件: report.pdf]", attachments: [fileAttachment]) == false)
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("[文件: report.pdf] 已更新", attachments: [fileAttachment]) == false)
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("[文件: a.pdf] 说明 [v2]", attachments: [fileAttachment]) == false)
        // Without a valid downloadable file attachment, do not hide the text.
        let invalidPathFile = MessageAttachment(type: "file", data: "", mimeType: nil, name: "bad.pdf", path: "../secret.pdf")
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("[文件: bad.pdf]", attachments: [invalidPathFile]) == false)
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("[文件: report.pdf]", attachments: [imageAttachment]) == false)
        #expect(WorkspaceFilePreviewLogic.isFilePlaceholderOnly("[文件: report.pdf]", attachments: nil) == false)
    }

    @Test("Attachment path normalization allows timestamp colons and rejects traversal, dot segments, and newlines")
    func normalizesAttachmentPaths() {
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("output/report.pdf") == "output/report.pdf")
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("./output/2026-12-15T10:30:00.csv") == "output/2026-12-15T10:30:00.csv")
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("/workspace/group/exports/a.xlsx") == "exports/a.xlsx")
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("../secret.txt") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("/etc/passwd") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("a\\b.txt") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath(".") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("./") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("output/.") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("output/") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("output//a.txt") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("a\nb.txt") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("a\rb.txt") == nil)
        #expect(WorkspaceFilePreviewLogic.relativeAttachmentPath("") == nil)
    }

    @Test("Metadata helpers format file names, directories, extensions, sizes, and symbols")
    func formatsAttachmentMetadata() {
        let attachment = MessageAttachment(type: "file", data: "", mimeType: nil, name: nil, path: "output/reports/summary.xlsx", size: 1_572_864)
        #expect(WorkspaceFilePreviewLogic.displayFileName(for: attachment) == "summary.xlsx")
        #expect(WorkspaceFilePreviewLogic.displayDirectory(for: attachment) == "output/reports")
        #expect(WorkspaceFilePreviewLogic.fileExtensionBadge(for: "output/reports/summary.xlsx") == "XLSX")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(0) == "0 B")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(512) == "512 B")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(1023) == "1023 B")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(1024) == "1 KB")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(2048) == "2 KB")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(1_048_575) == "1024 KB")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(1_048_576) == "1 MB")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(attachment.size) == "1.5 MB")
        #expect(WorkspaceFilePreviewLogic.formattedByteCount(-1) == nil)
        #expect(WorkspaceFilePreviewLogic.symbolName(for: .other, path: "release.zip") == "doc.zipper")
        #expect(WorkspaceFilePreviewLogic.symbolName(for: .quickLook, path: "demo.mp4") == "film")
        #expect(WorkspaceFilePreviewLogic.symbolName(for: .mermaid, path: "arch.mmd") == "point.3.connected.trianglepath.dotted")
        #expect(WorkspaceFilePreviewLogic.previewModeTitles(for: .csv)?.primary == "表格")
        #expect(WorkspaceFilePreviewLogic.previewModeTitles(for: .json)?.primary == "格式化")
        #expect(WorkspaceFilePreviewLogic.previewModeTitles(for: .markdown)?.primary == "渲染")
        #expect(WorkspaceFilePreviewLogic.previewModeTitles(for: .mermaid)?.primary == "图表")
        #expect(WorkspaceFilePreviewLogic.previewModeTitles(for: .mermaid)?.raw == "源码")
        #expect(WorkspaceFilePreviewLogic.previewModeTitles(for: .text) == nil)

        let extFromName = MessageAttachment(type: "file", data: "", mimeType: nil, name: "Q4 Report.pdf", path: "blobs/tmp_12345")
        #expect(WorkspaceFilePreviewLogic.classificationSource(for: extFromName) == "Q4 Report.pdf")
        #expect(WorkspaceFileKind.classify(WorkspaceFilePreviewLogic.classificationSource(for: extFromName)) == .pdf)

        let numericSuffixPath = MessageAttachment(type: "file", data: "", mimeType: nil, name: "report.pdf", path: "blobs/v1.2")
        #expect(WorkspaceFilePreviewLogic.classificationSource(for: numericSuffixPath) == "report.pdf")
        #expect(WorkspaceFileKind.classify(WorkspaceFilePreviewLogic.classificationSource(for: numericSuffixPath)) == .pdf)
    }
}
