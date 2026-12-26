import Foundation
import HappyClawKit

public struct ParsedTabularData: Sendable, Equatable {
    public let headers: [String]
    public let rows: [[String]]
    public let totalRowCount: Int
    public let isTruncated: Bool
    public let totalColumnCount: Int
    public let hasTruncatedColumns: Bool
    public let suggestedColumnWidths: [Double]
    public let delimiter: Character

    public init(
        headers: [String],
        rows: [[String]],
        totalRowCount: Int,
        isTruncated: Bool,
        totalColumnCount: Int? = nil,
        hasTruncatedColumns: Bool = false,
        suggestedColumnWidths: [Double] = [],
        delimiter: Character
    ) {
        self.headers = headers
        self.rows = rows
        self.totalRowCount = totalRowCount
        self.isTruncated = isTruncated
        self.totalColumnCount = totalColumnCount ?? headers.count
        self.hasTruncatedColumns = hasTruncatedColumns
        self.suggestedColumnWidths = suggestedColumnWidths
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
    public static let defaultCSVMaxColumns = 100

    /// Returns `\t` for `.tsv` files and `,` for `.csv` or other tabular files.
    public static func csvDelimiter(for path: String) -> Character {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "tsv" ? "\t" : ","
    }

    /// RFC 4180 compliant CSV/TSV parser supporting quoted fields, embedded newlines/delimiters,
    /// escaped quotes (`""`), CRLF/LF/CR line endings, UTF-8 BOM stripping, and both row and column caps
    /// so adversarial wide rows within 512 KB cannot cause quadratic `rows × columns` memory blow-ups.
    public static func parseTabular(
        _ rawText: String,
        delimiter: Character = ",",
        maxRows: Int = defaultCSVMaxRows,
        maxColumns: Int = defaultCSVMaxColumns
    ) -> ParsedTabularData {
        let effectiveMaxRows = max(0, maxRows)
        let effectiveMaxColumns = max(1, maxColumns)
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
        var observedMaxColumns = 0

        var currentRow: [String] = []
        var currentRowTotalColumns = 0
        var currentField = ""
        var inQuotes = false
        var fieldHasContent = false

        func isKeepingCurrentRow() -> Bool {
            headers == nil || dataRows.count < effectiveMaxRows
        }

        func finishField() {
            if isKeepingCurrentRow(), currentRow.count < effectiveMaxColumns {
                currentRow.append(currentField)
            }
            currentRowTotalColumns += 1
            currentField = ""
            fieldHasContent = false
        }

        func commitRowIfNonEmpty() {
            let hadOnlyEmptyField = currentRowTotalColumns == 0 && !fieldHasContent && currentField.isEmpty
            finishField()
            // Skip trailing completely empty line (single empty cell at EOF or blank separator lines at end).
            let isBlankLine = currentRowTotalColumns == 1 && hadOnlyEmptyField
            let row = currentRow
            let rowCols = currentRowTotalColumns
            currentRow = []
            currentRowTotalColumns = 0
            guard !isBlankLine else { return }

            if rowCols > observedMaxColumns { observedMaxColumns = rowCols }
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
            let shouldBuffer = isKeepingCurrentRow() && currentRow.count < effectiveMaxColumns
            if inQuotes {
                if ch == "\"" {
                    if index + 1 < count, chars[index + 1] == "\"" {
                        if shouldBuffer { currentField.append("\"") }
                        index += 2
                        continue
                    } else {
                        inQuotes = false
                        index += 1
                        continue
                    }
                } else {
                    if shouldBuffer { currentField.append(ch) }
                    index += 1
                    continue
                }
            }

            if ch == "\"" && !fieldHasContent && currentField.isEmpty {
                inQuotes = true
                fieldHasContent = true
                index += 1
            } else if ch == delimiter {
                finishField()
                index += 1
            } else if ch == "\r\n" || ch == "\r" || ch == "\n" {
                index += 1
                commitRowIfNonEmpty()
            } else {
                if shouldBuffer { currentField.append(ch) }
                fieldHasContent = true
                index += 1
            }
        }

        if currentRowTotalColumns > 0 || fieldHasContent || !currentField.isEmpty {
            commitRowIfNonEmpty()
        }

        guard var resolvedHeaders = headers else {
            return ParsedTabularData(headers: [], rows: [], totalRowCount: 0, isTruncated: false, delimiter: delimiter)
        }

        let cappedColumns = min(effectiveMaxColumns, max(resolvedHeaders.count, dataRows.map(\.count).max() ?? 0))
        if resolvedHeaders.count < cappedColumns {
            for col in resolvedHeaders.count..<cappedColumns {
                resolvedHeaders.append("列 \(col + 1)")
            }
        }
        let normalizedRows: [[String]] = dataRows.map { row in
            guard row.count < cappedColumns else { return row }
            return row + Array(repeating: "", count: cappedColumns - row.count)
        }

        let sampleRows = normalizedRows.prefix(40)
        let widths: [Double] = (0..<cappedColumns).map { col in
            var maxPoints = estimatedCellWidth(resolvedHeaders[col])
            for row in sampleRows where col < row.count {
                let firstLine = row[col].split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
                let w = estimatedCellWidth(firstLine)
                if w > maxPoints { maxPoints = w }
            }
            return min(240.0, max(84.0, maxPoints + 24.0))
        }

        return ParsedTabularData(
            headers: resolvedHeaders,
            rows: normalizedRows,
            totalRowCount: totalDataRows,
            isTruncated: totalDataRows > normalizedRows.count,
            totalColumnCount: observedMaxColumns,
            hasTruncatedColumns: observedMaxColumns > cappedColumns,
            suggestedColumnWidths: widths,
            delimiter: delimiter
        )
    }

    private static func estimatedCellWidth(_ text: String) -> Double {
        var points = 0.0
        for scalar in text.unicodeScalars {
            points += scalar.value >= 0x2E80 ? 14.0 : 8.5
            if points >= 240.0 { break }
        }
        return points
    }

    /// Pretty-prints JSON safely (strips UTF-8 BOM; never triggers Objective-C `NSInvalidArgumentException` on JSON scalars).
    public static func formatJSON(_ raw: String) -> FormattedJSONResult {
        let stripped = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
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

    /// Returns `true` when the message carries at least one valid, downloadable `send_file` attachment
    /// and its text contains only whitespace or auto-generated `[文件: xxx]` placeholder lines.
    public static func isFilePlaceholderOnly(_ content: String, attachments: [MessageAttachment]?) -> Bool {
        guard attachments?.contains(where: { $0.isFile && relativeAttachmentPath($0.path ?? "") != nil }) == true else {
            return false
        }
        // O(1) fast reject for normal prose messages so long replies with attachments allocate nothing.
        guard let firstVisible = content.first(where: { !$0.isWhitespace }) else { return true }
        guard firstVisible == "[" else { return false }

        var sawNonEmptyLine = false
        for rawLine in content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            sawNonEmptyLine = true
            if !isSingleFilePlaceholderLine(trimmed) { return false }
        }
        return sawNonEmptyLine
    }

    /// Matches `[文件: <name>]` or `[file: <name>]` (half/full-width colon, case-insensitive),
    /// allowing balanced inner brackets like `[文件: report [v2].pdf]` while rejecting trailing prose
    /// such as `[文件: a.pdf] 说明 [v2]`.
    private static func isSingleFilePlaceholderLine(_ line: String) -> Bool {
        guard line.hasPrefix("["), line.hasSuffix("]"), line.count >= 4 else { return false }
        let inner = line.dropFirst().dropLast()
        // Ensure the opening `[` is only closed by the final `]` (balanced inner brackets allowed).
        var depth = 0
        for ch in inner {
            if ch == "[" {
                depth += 1
            } else if ch == "]" {
                depth -= 1
                if depth < 0 { return false }
            }
        }
        guard depth == 0 else { return false }

        let trimmedInner = inner.trimmingCharacters(in: .whitespaces)
        let lower = trimmedInner.lowercased()
        let prefixLen: Int
        if lower.hasPrefix("文件") {
            prefixLen = 2
        } else if lower.hasPrefix("file") {
            prefixLen = 4
        } else {
            return false
        }
        let afterLabel = trimmedInner.dropFirst(prefixLen).trimmingCharacters(in: .whitespaces)
        guard afterLabel.hasPrefix(":") || afterLabel.hasPrefix("：") else { return false }
        let filePart = afterLabel.dropFirst().trimmingCharacters(in: .whitespaces)
        return !filePart.isEmpty
    }

    /// Normalizes a `send_file` attachment path relative to the workspace root.
    /// Unlike `WorkspacePath.relative`, permits colons in timestamps while blocking traversal,
    /// directory dot segments (`.`, `..`), trailing slashes, and control characters.
    public static func relativeAttachmentPath(_ raw: String) -> String? {
        guard !raw.contains("\r"), !raw.contains("\n"), !raw.contains("\0"), !raw.contains("\\") else { return nil }
        var path = raw.trimmingCharacters(in: .whitespaces)
        if path.hasPrefix("/workspace/group/") {
            path = String(path.dropFirst("/workspace/group/".count))
        }
        while path.hasPrefix("./") {
            path = String(path.dropFirst(2))
        }
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/") else { return nil }
        let components = path.components(separatedBy: "/")
        guard !components.contains(".."), !components.contains("."), !components.contains("") else { return nil }
        return path
    }

    /// Chooses the string carrying the best file extension for classification/badges:
    /// prefers `path` when it classifies as a known kind (or has a meaningful extension while `name` does not),
    /// otherwise falls back to `name` when `name` yields a recognized file kind or extension.
    public static func classificationSource(for attachment: MessageAttachment) -> String {
        let trimmedPath = attachment.path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = attachment.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let path = trimmedPath, !path.isEmpty {
            if WorkspaceFileKind.classify(path) != .other { return path }
            if let name = trimmedName, !name.isEmpty, WorkspaceFileKind.classify(name) != .other { return name }
            if !(path as NSString).pathExtension.isEmpty { return path }
            if let name = trimmedName, !(name as NSString).pathExtension.isEmpty { return name }
            return path
        }
        return displayFileName(for: attachment)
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
        case .mermaid: ("图表", "源码")
        case .csv: ("表格", "源码")
        case .json: ("格式化", "原样")
        case .text, .image, .pdf, .quickLook, .other: nil
        }
    }

    public static func symbolName(for kind: WorkspaceFileKind, path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch kind {
        case .markdown: return "doc.richtext"
        case .mermaid: return "point.3.connected.trianglepath.dotted"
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
