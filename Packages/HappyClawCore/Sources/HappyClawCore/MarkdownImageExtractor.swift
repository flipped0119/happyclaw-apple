import Foundation

/// Extracts Markdown images `![alt](src)` from arbitrary inline prose (standalone, multi-image
/// lines, inline prose, list items, table cells, and linked badges `[![alt](img)](href)`),
/// skipping inline code spans and escaped `\![` markers.
public enum MarkdownImageExtractor {
    public struct Extracted: Sendable, Equatable {
        public let alt: String
        public let source: MarkdownImageSource

        public init(alt: String, source: MarkdownImageSource) {
            self.alt = alt
            self.source = source
        }
    }

    public struct Result: Sendable, Equatable {
        public let cleanedText: String
        public let images: [Extracted]

        public init(cleanedText: String, images: [Extracted]) {
            self.cleanedText = cleanedText
            self.images = images
        }
    }

    /// Scans `text` for Markdown image references outside inline code spans.
    /// Returns the remaining text with extracted image syntax removed, plus all valid images in order.
    public static func extract(from text: String) -> Result {
        guard text.contains("![") else { return Result(cleanedText: text, images: []) }
        let chars = Array(text)
        let n = chars.count
        var out = ""
        out.reserveCapacity(text.count)
        var images: [Extracted] = []
        var i = 0

        while i < n {
            // Skip escaped characters (e.g. `\![alt](src)`)
            if chars[i] == "\\", i + 1 < n {
                out.append(chars[i])
                out.append(chars[i + 1])
                i += 2
                continue
            }
            // Skip inline code spans (matching exact backtick run length)
            if chars[i] == "`" {
                var runEnd = i
                while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                let runLen = runEnd - i
                var scan = runEnd
                var closeEnd: Int?
                while scan < n {
                    if chars[scan] == "`" {
                        var end = scan
                        while end < n, chars[end] == "`" { end += 1 }
                        if end - scan == runLen { closeEnd = end; break }
                        scan = end
                    } else {
                        scan += 1
                    }
                }
                let stop = closeEnd ?? runEnd
                out.append(contentsOf: chars[i..<stop])
                i = stop
                continue
            }
            // Linked image badge: `[![alt](img)](href)` -> extract image and keep `[alt](href)` or drop badge shell
            if chars[i] == "[", i + 2 < n, chars[i + 1] == "!", chars[i + 2] == "[",
               let parsed = parseImage(chars, at: i + 1),
               parsed.nextIndex < n, chars[parsed.nextIndex] == "]",
               parsed.nextIndex + 1 < n, chars[parsed.nextIndex + 1] == "(",
               let linkClose = findMatchingParen(chars, openParen: parsed.nextIndex + 1) {
                images.append(parsed.image)
                i = linkClose + 1
                continue
            }
            // Standard image: `![alt](src)`
            if chars[i] == "!", i + 1 < n, chars[i + 1] == "[",
               let parsed = parseImage(chars, at: i) {
                images.append(parsed.image)
                i = parsed.nextIndex
                continue
            }
            out.append(chars[i])
            i += 1
        }

        let cleaned = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return Result(cleanedText: cleaned, images: images)
    }

    public static func containsImage(in headers: [String], rows: [[String]]) -> Bool {
        if headers.contains(where: { !extract(from: $0).images.isEmpty }) { return true }
        for row in rows {
            if row.contains(where: { !extract(from: $0).images.isEmpty }) { return true }
        }
        return false
    }

    private static func parseImage(_ chars: [Character], at start: Int) -> (image: Extracted, nextIndex: Int)? {
        let n = chars.count
        guard start + 1 < n, chars[start] == "!", chars[start + 1] == "[" else { return nil }
        // Parse alt text (supports one level of balanced `[...]`, rejects newlines)
        var j = start + 2
        var bracketDepth = 0
        var altEnd: Int?
        while j < n {
            let c = chars[j]
            if c == "\n" { return nil }
            if c == "\\", j + 1 < n { j += 2; continue }
            if c == "[" { bracketDepth += 1; j += 1; continue }
            if c == "]" {
                if bracketDepth == 0 { altEnd = j; break }
                bracketDepth -= 1
                j += 1
                continue
            }
            j += 1
        }
        guard let altEnd, altEnd + 1 < n, chars[altEnd + 1] == "(" else { return nil }
        guard let closeParen = findMatchingParen(chars, openParen: altEnd + 1) else { return nil }

        let alt = String(chars[(start + 2)..<altEnd])
        let innerRaw = String(chars[(altEnd + 2)..<closeParen]).trimmingCharacters(in: .whitespaces)
        guard let srcString = extractSourcePath(from: innerRaw),
              let source = MarkdownImageSource.resolve(srcString) else { return nil }
        return (Extracted(alt: alt, source: source), closeParen + 1)
    }

    private static func findMatchingParen(_ chars: [Character], openParen: Int) -> Int? {
        let n = chars.count
        guard openParen < n, chars[openParen] == "(" else { return nil }
        var j = openParen + 1
        var depth = 0
        var quote: Character?
        while j < n {
            let c = chars[j]
            if c == "\n" { return nil }
            if c == "\\", j + 1 < n { j += 2; continue }
            if let q = quote {
                if c == q { quote = nil }
                j += 1
                continue
            }
            if c == "\"" || c == "'" {
                // Only treat as title quote when preceded by whitespace (keeps `it's.png` intact)
                if j > openParen + 1, chars[j - 1].isWhitespace {
                    quote = c
                    j += 1
                    continue
                }
            }
            if c == "(" { depth += 1 }
            else if c == ")" {
                if depth == 0 { return j }
                depth -= 1
            }
            j += 1
        }
        return nil
    }

    /// Splits `<path>` or `path "optional title"` / `path 'optional title'`, allowing unescaped spaces
    /// in workspace image paths such as `docs/my chart.png`.
    private static func extractSourcePath(from inner: String) -> String? {
        guard !inner.isEmpty else { return nil }
        if inner.hasPrefix("<") {
            guard let end = inner.firstIndex(of: ">") else { return nil }
            let inside = String(inner[inner.index(after: inner.startIndex)..<end]).trimmingCharacters(in: .whitespaces)
            return inside.isEmpty ? nil : inside
        }
        // Strip optional trailing title `"..."` or `'...'` preceded by whitespace
        var candidate = inner
        for q in ["\"", "'"] {
            if candidate.hasSuffix(q), candidate.count >= 3 {
                let withoutTrailing = candidate.dropLast()
                if let openIdx = withoutTrailing.lastIndex(of: Character(q)),
                   openIdx > withoutTrailing.startIndex,
                   withoutTrailing[withoutTrailing.index(before: openIdx)].isWhitespace {
                    candidate = String(withoutTrailing[..<openIdx]).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        return candidate.isEmpty ? nil : candidate
    }
}
