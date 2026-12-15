import Foundation
import HappyClawKit

public struct ParsedTabularData: Sendable, Equatable {
    public let headers: [String]
    public let rows: [[String]]
    public let totalRowCount: Int
    public let isTruncated: Bool
    public let delimiter: Character

    public init(
        headers: [String],
        rows: [[String]],
        totalRowCount: Int,
        isTruncated: Bool,
        delimiter: Character
    ) {
        self.headers = headers
        self.rows = rows
        self.totalRowCount = totalRowCount
        self.isTruncated = isTruncated
        self.delimiter = delimiter
    }
}

public struct FormattedJSONResult: Sendable, Equatable {
    public let prettyText: String
    public let isValid: Bool
    public let errorDescription: String?

    public init(prettyText: String, isValid: Bool, errorDescription: String? = nil) {
        self.prettyText = prettyText
        self.isValid = isValid
        self.errorDescription = errorDescription
    }
}

/// Pure logic for `send_file` attachment cards, CSV/TSV parsing, JSON formatting, and placeholder folding.
public enum WorkspaceFilePreviewLogic {
    public static let defaultCSVMaxRows = 500

    /// Returns `\t` for `.tsv` files and `,` for `.csv` or other tabular files.
    public static func csvDelimiter(for path: String) -> Character {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "tsv" ? "\t" : ","
    }

    /// RFC 4180 compliant CSV/TSV parser supporting quoted fields, embedded newlines/delimiters,
    /// escaped quotes (`""`), CRLF/LF/CR line endings, UTF-8 BOM stripping, and a data row cap.
    public static func parseTabular(
        _ rawText: String,
        delimiter: Character = ",",
        maxRows: Int = defaultCSVMaxRows
    ) -> ParsedTabularData {
        let effectiveMaxRows = max(0, maxRows)
        let text: String
        if rawText.hasPrefix("\u{FEFF}") {
            text = String(rawText.dropFirst())
        } else {
            text = rawText
        }
        guard !text.isEmpty else {
            return ParsedTabularData(headers: [], rows: [], totalRowCount: 0, isTruncated: false, delimiter: delimiter)
        }

        let chars = Array(text)
        let count = chars.count
        var index = 0

        var headers: [String]?
        var dataRows: [[String]] = []
        var totalDataRows = 0

        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false
        var fieldHasContent = false

        func commitRowIfNonEmpty() {
            currentRow.append(currentField)
            currentField = ""
            fieldHasContent = false
            // Skip trailing completely empty line (single empty cell at EOF or blank separator lines at end).
            let isBlankLine = currentRow.count == 1 && currentRow[0].isEmpty
            let row = currentRow
            currentRow = []
            guard !isBlankLine else { return }

            if headers == nil {
                headers = row
            } else {
                totalDataRows += 1
                if dataRows.count < effectiveMaxRows {
                    dataRows.append(row)
                }
            }
        }

        while index < count {
            let ch = chars[index]
            if inQuotes {
                if ch == "\"" {
                    if index + 1 < count, chars[index + 1] == "\"" {
                        currentField.append("\"")
                        index += 2
                        continue
                    } else {
                        inQuotes = false
                        index += 1
                        continue
                    }
                } else {
                    currentField.append(ch)
                    index += 1
                    continue
                }
            }

            if ch == "\"" && !fieldHasContent && currentField.isEmpty {
                inQuotes = true
                fieldHasContent = true
                index += 1
            } else if ch == delimiter {
                currentRow.append(currentField)
                currentField = ""
                fieldHasContent = false
                index += 1
            } else if ch == "\r\n" || ch == "\r" || ch == "\n" {
                index += 1
                commitRowIfNonEmpty()
            } else {
                currentField.append(ch)
                fieldHasContent = true
                index += 1
            }
        }

        if !currentRow.isEmpty || fieldHasContent || !currentField.isEmpty {
            commitRowIfNonEmpty()
        }

        guard var resolvedHeaders = headers else {
            return ParsedTabularData(headers: [], rows: [], totalRowCount: 0, isTruncated: false, delimiter: delimiter)
        }

        let maxColumns = max(resolvedHeaders.count, dataRows.map(\.count).max() ?? 0)
        if resolvedHeaders.count < maxColumns {
            for col in resolvedHeaders.count..<maxColumns {
                resolvedHeaders.append("列 \(col + 1)")
            }
        }
        let normalizedRows: [[String]] = dataRows.map { row in
            guard row.count < maxColumns else { return row }
            return row + Array(repeating: "", count: maxColumns - row.count)
        }

        return ParsedTabularData(
            headers: resolvedHeaders,
            rows: normalizedRows,
            totalRowCount: totalDataRows,
            isTruncated: totalDataRows > normalizedRows.count,
            delimiter: delimiter
        )
    }

    /// Pretty-prints JSON safely (never triggers Objective-C `NSInvalidArgumentException` on JSON scalars).
    public static func formatJSON(_ raw: String) -> FormattedJSONResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return FormattedJSONResult(prettyText: raw, isValid: false, errorDescription: "内容为空")
        }
        do {
            let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            guard JSONSerialization.isValidJSONObject(object) else {
                // Valid JSON scalar (e.g. "hello", 42, true, null): return trimmed representation directly.
                return FormattedJSONResult(prettyText: trimmed, isValid: true, errorDescription: nil)
            }
            let prettyData = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            let prettyText = String(data: prettyData, encoding: .utf8) ?? raw
            return FormattedJSONResult(prettyText: prettyText, isValid: true, errorDescription: nil)
        } catch {
            return FormattedJSONResult(
                prettyText: raw,
                isValid: false,
                errorDescription: error.localizedDescription
            )
        }
    }

    private static let placeholderLineRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\[(?:文件|file)\s*[:：]\s*[^\]\r\n]+\]$"#,
        options: [.caseInsensitive]
    )

    /// Returns `true` when the message carries at least one `send_file` attachment and its text
    /// contains only whitespace or auto-generated `[文件: xxx]` placeholder lines.
    public static func isFilePlaceholderOnly(_ content: String, attachments: [MessageAttachment]?) -> Bool {
        guard attachments?.contains(where: \.isFile) == true else { return false }
        let nonEmptyLines = content
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmptyLines.isEmpty else { return true }
        guard let regex = placeholderLineRegex else { return false }
        return nonEmptyLines.allSatisfy { line in
            let range = NSRange(line.startIndex..., in: line)
            return regex.firstMatch(in: line, range: range) != nil
        }
    }

    /// Normalizes a `send_file` attachment path relative to the workspace root.
    /// Unlike `WorkspacePath.relative`, permits colons in timestamps while still blocking traversal.
    public static func relativeAttachmentPath(_ raw: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("/workspace/group/") {
            path = String(path.dropFirst("/workspace/group/".count))
        }
        while path.hasPrefix("./") {
            path = String(path.dropFirst(2))
        }
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains("\0"),
              !path.components(separatedBy: "/").contains("..")
        else { return nil }
        return path
    }

    public static func displayFileName(for attachment: MessageAttachment) -> String {
        if let name = attachment.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let path = attachment.path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            let component = (path as NSString).lastPathComponent
            if !component.isEmpty { return component }
        }
        return "文件"
    }

    public static func displayDirectory(for attachment: MessageAttachment) -> String? {
        guard let rawPath = attachment.path, let normalized = relativeAttachmentPath(rawPath) else { return nil }
        let parent = (normalized as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != "." else { return nil }
        return parent
    }

    public static func fileExtensionBadge(for path: String) -> String? {
        let ext = (path as NSString).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ext.isEmpty, ext.count <= 8 else { return nil }
        return ext.uppercased()
    }

    public static func formattedByteCount(_ bytes: Int?) -> String? {
        guard let bytes, bytes >= 0 else { return nil }
        if bytes < 1024 { return "\(bytes) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1024.0
        var unitIndex = 0
        while value >= 1024.0 && unitIndex < units.count - 1 {
            value /= 1024.0
            unitIndex += 1
        }
        if value >= 100 || value.truncatingRemainder(dividingBy: 1) < 0.05 {
            return "\(Int(value.rounded())) \(units[unitIndex])"
        }
        return String(format: "%.1f %@", value, units[unitIndex])
    }

    public static func previewModeTitles(for kind: WorkspaceFileKind) -> (primary: String, raw: String)? {
        switch kind {
        case .markdown: ("渲染", "源码")
        case .csv: ("表格", "源码")
        case .json: ("格式化", "原样")
        case .text, .image, .pdf, .quickLook, .other: nil
        }
    }

    public static func symbolName(for kind: WorkspaceFileKind, path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch kind {
        case .markdown: return "doc.richtext"
        case .csv: return "tablecells"
        case .json: return "curlybraces"
        case .text: return "doc.text"
        case .image: return "photo"
        case .pdf: return "doc.text.fill"
        case .quickLook:
            switch ext {
            case "mp4", "mov", "m4v": return "film"
            case "mp3", "m4a", "wav", "aac", "flac", "aiff", "aif", "caf": return "waveform"
            case "xls", "xlsx", "numbers": return "tablecells.fill"
            case "ppt", "pptx", "key": return "rectangle.on.rectangle.angled"
            case "svg": return "scribble.variable"
            case "usdz", "reality": return "cube"
            case "ics": return "calendar"
            case "vcf": return "person.crop.square"
            default: return "doc.richtext.fill"
            }
        case .other:
            if ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "pkg", "ipa", "apk"].contains(ext) {
                return "doc.zipper"
            }
            return "doc"
        }
    }
}
