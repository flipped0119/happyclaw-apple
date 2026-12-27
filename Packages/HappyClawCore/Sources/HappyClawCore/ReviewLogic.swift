import Foundation

public enum WorkspaceFileKind: Sendable, Equatable {
    case text, markdown, mermaid, csv, json, image, pdf, quickLook, other

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "tif", "tiff", "avif",
    ]

    private static let quickLookExtensions: Set<String> = [
        // Office & Rich Text
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "rtf",
        // Apple iWork
        "pages", "numbers", "key",
        // Audio
        "mp3", "m4a", "wav", "aac", "flac", "aiff", "aif", "caf",
        // Video
        "mp4", "mov", "m4v",
        // Vector & 3D
        "svg", "usdz", "reality",
        // Calendar / Contacts
        "ics", "vcf",
    ]

    private static let textExtensions: Set<String> = [
        "txt", "js", "ts", "jsx", "tsx", "mjs", "cjs", "mts", "cts",
        "css", "scss", "sass", "less", "html", "htm", "xhtml", "xml", "vue", "svelte", "astro",
        "py", "go", "rs", "java", "kt", "kts", "scala", "cs", "rb", "php", "pl", "pm", "lua", "r",
        "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm", "swift", "dart", "zig", "nim",
        "ex", "exs", "erl", "hrl", "hs", "ml", "clj", "cljs", "groovy", "gradle",
        "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd",
        "yaml", "yml", "toml", "ini", "conf", "cfg", "env", "properties", "plist", "xcconfig",
        "pbxproj", "entitlements", "gitignore", "gitattributes", "editorconfig", "dockerignore",
        "log", "sql", "graphql", "gql", "proto", "prisma", "tf", "tfvars", "hcl", "nix",
        "jsonl", "ndjson", "jsonc", "json5", "mdx", "rst", "adoc", "org", "tex", "bib",
        "diff", "patch", "cmake", "mk", "dockerfile", "makefile", "srt", "vtt", "lrc", "lock",
    ]

    private static let textBasenames: Set<String> = [
        "dockerfile", "makefile", "procfile", "gemfile", "podfile", "rakefile", "vagrantfile",
        "license", "readme", "changelog", ".env", ".gitignore", ".gitattributes", ".dockerignore", ".editorconfig",
    ]

    public static func classify(_ path: String) -> Self {
        let nsPath = path as NSString
        let ext = nsPath.pathExtension.lowercased()
        if ext == "md" || ext == "markdown" { return .markdown }
        if ext == "mmd" || ext == "mermaid" { return .mermaid }
        if ext == "csv" || ext == "tsv" { return .csv }
        if ext == "json" { return .json }
        if imageExtensions.contains(ext) { return .image }
        if ext == "pdf" { return .pdf }
        if quickLookExtensions.contains(ext) { return .quickLook }
        if textExtensions.contains(ext) { return .text }
        if ext.isEmpty, textBasenames.contains(nsPath.lastPathComponent.lowercased()) { return .text }
        return .other
    }

    /// Text-based kinds loaded via `/files/content` or UTF-8 download.
    public var isTextBased: Bool {
        switch self {
        case .text, .markdown, .mermaid, .csv, .json: true
        case .image, .pdf, .quickLook, .other: false
        }
    }

    /// Whether the app provides an in-app or native QuickLook preview (rather than download-only).
    public var isPreviewable: Bool {
        self != .other
    }

    /// Server's text-content edit endpoint allowlist (excludes `.svg`, `.mmd`, `.mermaid`, `.markdown`,
    /// `.tsv`, etc., which are not in `/files/content` allowlist; text-based kinds still preview via UTF-8 `/files/download`).
    public static func isEditable(_ path: String) -> Bool {
        ["txt", "md", "json", "js", "ts", "jsx", "tsx", "css", "html", "xml", "py", "go", "rs", "java", "c", "cpp", "h", "sh", "yaml", "yml", "toml", "ini", "conf", "log", "csv"].contains((path as NSString).pathExtension.lowercased())
    }
}

public enum WorkspaceLinkTarget: Sendable, Equatable {
    /// A path relative to the session's file root; the preview can request it.
    case workspace(String)
    /// An absolute host path the app cannot map into the files API root (it only serves that root).
    case unmapped(String)
}

public enum WorkspacePath {
    /// Classifies a tapped Markdown link URL: file URLs by their path, others by the (percent-decoded) link text.
    /// `root` is the workspace's host working directory, when known; absolute paths under it map into the workspace.
    public static func linkTarget(_ url: URL, root: String? = nil) -> WorkspaceLinkTarget? {
        linkTarget(url.isFileURL ? url.absoluteString : (url.relativeString.removingPercentEncoding ?? url.relativeString), root: root)
    }
    /// Classifies a tapped link. `nil` means it is not a file link at all (web URLs and the like).
    public static func linkTarget(_ raw: String, root: String? = nil) -> WorkspaceLinkTarget? {
        var path = raw
        if path.lowercased().hasPrefix("file:") {
            path = String(path.dropFirst("file:".count))
            if path.hasPrefix("//") {
                path = String(path.dropFirst(2))
                if path.lowercased().hasPrefix("localhost/") { path = String(path.dropFirst("localhost".count)) }
            }
            if let cut = path.firstIndex(where: { $0 == "#" || $0 == "?" }) { path = String(path[..<cut]) }
            path = path.removingPercentEncoding ?? path
            // A file URL is never handed to the system: either it maps into the workspace or the app says it cannot.
            guard path.hasPrefix("/") else { return .unmapped(path) }
            return absoluteTarget(stripLineSuffix(path), root: root)
        }
        // Relative paths first, so `README.md:3` is not mistaken for a URL scheme.
        if let relative = relative(path) { return .workspace(relative) }
        if path.hasPrefix("/"), !path.contains("\0") { return absoluteTarget(stripLineSuffix(path), root: root) }
        return nil
    }
    private static func absoluteTarget(_ path: String, root: String?) -> WorkspaceLinkTarget {
        if let relative = relative(path) { return .workspace(relative) }
        if let root = normalizedRoot(root), path.hasPrefix(root + "/"),
           let relative = relative(String(path.dropFirst(root.count + 1))) {
            return .workspace(relative)
        }
        return .unmapped(path)
    }
    private static func normalizedRoot(_ root: String?) -> String? {
        guard var root = root?.trimmingCharacters(in: .whitespacesAndNewlines), root.hasPrefix("/") else { return nil }
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return root == "/" ? nil : root
    }
    private static func stripLineSuffix(_ raw: String) -> String {
        var path = raw
        if let range = path.range(of: #":\d+(?::\d+)?$"#, options: .regularExpression) { path.removeSubrange(range) }
        return path
    }
    public static func relative(_ raw: String) -> String? {
        var path = raw
        if path.hasPrefix("/workspace/group/") { path = String(path.dropFirst("/workspace/group/".count)) }
        if let range = path.range(of: #":\d+(?::\d+)?$"#, options: .regularExpression) { path.removeSubrange(range) }
        while path.hasPrefix("./") { path = String(path.dropFirst(2)) }
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
              !path.components(separatedBy: "/").contains(".."), !path.contains(":"), !path.contains("\0") else { return nil }
        return path
    }
    /// Paths in inline code, @ references, and Markdown links. Plain absolute container paths are also recognized.
    static let referenceCache = TextMemo<[String]>()
    private static let referenceRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"`([^`\n]+)`|@"([^"\n]+)"|\]\(([^)\n]+)\)|(/workspace/group/[^\s`"<>]+)|(?<![\w:/.-])((?:\./)?(?:[\p{L}\p{N}_.-]+/)+[\p{L}\p{N}_.-]+\.[A-Za-z0-9]+(?::\d+(?::\d+)?)?)"#
    )
    public static func references(in content: String) -> [String] {
        referenceCache.value(for: content) { uncachedReferences(in: content) }
    }
    /// Short or code-identifier-like extensions (e.g. `process.env`, `dict.key`, `mutex.lock`)
    /// require a `/` path separator when matched inside bare inline code spans so normal prose code
    /// references are not mistaken for workspace files.
    private static let bareInlineCodeExcludedExtensions: Set<String> = [
        "key", "env", "lock", "r", "m", "ex", "mk", "h", "c",
    ]

    private static func uncachedReferences(in content: String) -> [String] {
        guard let regex = referenceRegex else { return [] }
        var result: [String] = []
        for match in regex.matches(in: content, range: NSRange(content.startIndex..., in: content)) {
            for index in 1..<match.numberOfRanges where match.range(at: index).location != NSNotFound {
                guard let range = Range(match.range(at: index), in: content), let path = relative(String(content[range])),
                      !(path as NSString).pathExtension.isEmpty, !path.contains("\n"), !result.contains(path) else { continue }
                if index == 1, !path.contains("/") {
                    let ext = (path as NSString).pathExtension.lowercased()
                    if WorkspaceFileKind.classify(path) == .other || bareInlineCodeExcludedExtensions.contains(ext) {
                        continue
                    }
                }
                result.append(path)
            }
        }
        return result
    }
    public static func validDirectoryName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }
}

public struct UnifiedDiffLine: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable { case header, hunk, context, addition, deletion, note }
    public let id: Int
    public let text: String
    public let oldLine: Int?
    public let newLine: Int?
    public let kind: Kind
    public static func parse(_ diff: String) -> [Self] {
        var old = 0, new = 0
        var inHunk = false
        let hunk = try? NSRegularExpression(pattern: #"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@"#)
        return diff.components(separatedBy: "\n").enumerated().map { index, line in
            var kind: Kind = .header
            var oldNumber: Int?, newNumber: Int?
            if let match = hunk?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let a = Range(match.range(at: 1), in: line), let b = Range(match.range(at: 2), in: line) {
                old = Int(line[a]) ?? 0; new = Int(line[b]) ?? 0; inHunk = true; kind = .hunk
            } else if line.hasPrefix("diff --git ") { inHunk = false
            } else if inHunk {
                if line.hasPrefix("+") { kind = .addition; newNumber = new; new += 1 }
                else if line.hasPrefix("-") { kind = .deletion; oldNumber = old; old += 1 }
                else if line.hasPrefix(" ") { kind = .context; oldNumber = old; newNumber = new; old += 1; new += 1 }
                else { kind = .note }
            }
            return Self(id: index, text: line, oldLine: oldNumber, newLine: newNumber, kind: kind)
        }
    }
}

public enum CodeTokenKind: Sendable { case plain, keyword, string, comment, number }
public struct CodeToken: Sendable, Equatable {
    public let text: String
    public let kind: CodeTokenKind
}
public enum LightweightSyntax {
    // 分享页同步渲染，单独限制正则输入；超出预算仍显示完整纯文本。
    private static let maximumSourceBytes = 16_384
    static let tokenCache = TextMemo<[CodeToken]>()
    private static let regexes: [String: NSRegularExpression] = {
        let suffix = #"|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`|\b\d+(?:\.\d+)?\b|\b[A-Za-z_][A-Za-z_0-9]*\b"#
        return ["sql": #"--[^\n]*|/\*[\s\S]*?\*/"#, "hash": #"[#][^\n]*"#, "slash": #"//[^\n]*|/\*[\s\S]*?\*/"#]
            .compactMapValues { try? NSRegularExpression(pattern: $0 + suffix) }
    }()

    public static func tokens(_ code: String, language: String) -> [CodeToken] {
        guard code.utf8.count <= maximumSourceBytes else {
            return [CodeToken(text: code, kind: .plain)]
        }
        return tokenCache.value(for: language + "\0" + code) { uncachedTokens(code, language: language) }
    }
    private static func uncachedTokens(_ code: String, language: String) -> [CodeToken] {
        let lang = language.lowercased()
        let supported = ["swift", "ts", "typescript", "tsx", "js", "javascript", "jsx", "py", "python", "go", "rust", "rs", "json", "yaml", "yml", "bash", "sh", "shell", "sql"]
        guard supported.contains(lang) else { return [CodeToken(text: code, kind: .plain)] }
        let hashComments = ["py", "python", "yaml", "yml", "bash", "sh", "shell"].contains(lang)
        guard let regex = regexes[lang == "sql" ? "sql" : hashComments ? "hash" : "slash"] else { return [CodeToken(text: code, kind: .plain)] }
        let keywords = Set("actor async await break case catch class const continue def defer delete do else enum export extension false fn for from func function guard if impl import in init interface is let match mut nil none null package private protocol pub public raise return select self static struct super switch then throw throws trait true try type typeof undefined var void when where while with yield as and or not elif except finally pass lambda nonlocal global print echo done fi local source declare select insert update delete from where join left right inner outer on into values create table drop alter group by order having limit distinct union all set begin commit rollback".split(separator: " ").map(String.init))
        var result: [CodeToken] = [], cursor = code.startIndex
        for match in regex.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
            guard let range = Range(match.range, in: code) else { continue }
            if cursor < range.lowerBound { result.append(CodeToken(text: String(code[cursor..<range.lowerBound]), kind: .plain)) }
            let text = String(code[range]); let kind: CodeTokenKind
            if text.hasPrefix("//") || text.hasPrefix("/*") || (hashComments && text.hasPrefix("#")) || (lang == "sql" && text.hasPrefix("--")) { kind = .comment }
            else if ["\"", "'", "`"].contains(String(text.prefix(1))) { kind = .string }
            else if text.first?.isNumber == true { kind = .number }
            else if keywords.contains(lang == "sql" ? text.lowercased() : text) { kind = .keyword }
            else { kind = .plain }
            result.append(CodeToken(text: text, kind: kind)); cursor = range.upperBound
        }
        if cursor < code.endIndex { result.append(CodeToken(text: String(code[cursor...]), kind: .plain)) }
        return result
    }
}
