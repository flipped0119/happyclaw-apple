import Foundation

public struct HCTerminalSanitizedOutput: Equatable, Sendable {
    public let text: String
    public let lineCount: Int

    public init(text: String, lineCount: Int) {
        self.text = text
        self.lineCount = lineCount
    }
}

public enum HCTerminalOutputSanitizer {
    // Match control strings before their two-byte introducers. OSC also accepts BEL.
    private static let ansi = #"\x1B\][\s\S]*?(?:\x07|\x1B\\)|\x1B[PX^_][\s\S]*?\x1B\\|\x1B\[[0-?]*[ -/]*[@-~]|\x1B[()*+][0-9A-Za-z]|\x1B[@-Z\\^_=>]"#

    public static func sanitize(_ raw: String) -> HCTerminalSanitizedOutput {
        var text = raw
        if raw.utf8.contains(27) {
            text = raw.replacingOccurrences(of: ansi, with: "", options: .regularExpression)
        }
        if text.utf8.contains(13) {
            // Split bytes: Swift treats CRLF as one Character, even after removing
            // the last CR of a CR CR LF sequence. Trailing CRs include the CR of CRLF.
            text = text.utf8.split(separator: 10, omittingEmptySubsequences: false).map { line in
                var visible = line
                while visible.last == 13 { visible.removeLast() }
                if let cr = visible.lastIndex(of: 13) {
                    visible = visible[visible.index(after: cr)...]
                }
                return String(decoding: visible, as: UTF8.self)
            }.joined(separator: "\n")
        }
        let breaks = text.utf8.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
        let count = text.isEmpty || text.hasSuffix("\n") ? breaks : breaks + 1
        return HCTerminalSanitizedOutput(text: text, lineCount: count)
    }
}
