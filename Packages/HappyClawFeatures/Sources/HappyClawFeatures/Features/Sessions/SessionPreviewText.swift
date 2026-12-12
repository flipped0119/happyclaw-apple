import Foundation

/// Turns the server's raw last-message preview into one plain line for the conversation list:
/// the first non-empty line with Markdown syntax (emphasis, code, headings, quotes, list markers,
/// links, images, tables) removed. Pure and cheap; runs once per row build, never in `body`.
enum SessionPreviewText {
    static func plain(_ raw: String?) -> String? {
        guard let raw else { return nil }
        for rawLine in raw.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            // Fence lines carry no text; the code inside them is still a fair preview.
            if line.hasPrefix("```") || line.hasPrefix("~~~") { continue }
            line = stripLinePrefix(line)
            line = stripInline(line)
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || isTableRule(line) { continue }
            return line
        }
        return nil
    }

    private static func stripLinePrefix(_ line: String) -> String {
        var s = Substring(line)
        // Quotes and headings may stack: "> ## title".
        while true {
            if s.hasPrefix(">") { s = s.dropFirst().drop(while: { $0 == " " }); continue }
            if s.hasPrefix("#") {
                let hashes = s.prefix(while: { $0 == "#" })
                let rest = s.dropFirst(hashes.count)
                if hashes.count <= 6, rest.isEmpty || rest.hasPrefix(" ") {
                    s = rest.drop(while: { $0 == " " }); continue
                }
            }
            break
        }
        for marker in ["- [ ] ", "- [x] ", "- [X] ", "- ", "* ", "+ "] where s.hasPrefix(marker) {
            s = s.dropFirst(marker.count)
            break
        }
        // Ordered list "12. ".
        let digits = s.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count <= 3, s.dropFirst(digits.count).hasPrefix(". ") {
            s = s.dropFirst(digits.count + 2)
        }
        if s.hasPrefix("|") {
            return s.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return String(s)
    }

    private static func stripInline(_ line: String) -> String {
        var s = line
        // ![alt](url) -> alt, [text](url) -> text
        s = s.replacingOccurrences(of: #"!\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        for token in ["**", "__", "~~", "`"] {
            s = s.replacingOccurrences(of: token, with: "")
        }
        // Single * or _ emphasis around words: *x* / _x_.
        s = s.replacingOccurrences(of: #"(?<![\w*])\*(?=\S)([^*]+?)(?<=\S)\*(?!\w)"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?<!\w)_(?=\S)([^_]+?)(?<=\S)_(?!\w)"#, with: "$1", options: .regularExpression)
        return s
    }

    private static func isTableRule(_ line: String) -> Bool {
        line.allSatisfy { "|-: ".contains($0) } && line.contains("-")
    }
}
