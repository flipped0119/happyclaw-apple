import Foundation
import Testing
@testable import HappyClawCore

@Suite("Batch 3 reading logic")
struct ReviewTests {
    @Test func diffCoordinatesRespectHeadersAndHunks() {
        let lines = UnifiedDiffLine.parse("--- a/a\n+++ b/a\n@@ -3,2 +8,3 @@ section\n keep\n-old\n+new\n+++literal\n\\ No newline at end of file\n@@ -20 +30 @@\n-last\n+next")
        #expect(lines[0].kind == .header)
        #expect(lines[1].kind == .header)
        #expect(lines[3].oldLine == 3 && lines[3].newLine == 8)
        #expect(lines[4].oldLine == 4 && lines[4].newLine == nil)
        #expect(lines[5].newLine == 9)
        #expect(lines[6].kind == .addition && lines[6].newLine == 10)
        #expect(lines[7].kind == .note && lines[7].oldLine == nil)
        #expect(lines[9].oldLine == 20 && lines[10].newLine == 30)
    }
    @Test func markdownStructuresAndEscapedTableCells() {
        let blocks = MarkdownReader.parse("# 标题\n- [x] 完成\n* [ ] 待办\n> 引用\n> **粗体**\n\n| A | B |\n| :--- | ---: |\n| a\\|b | `c|d` |\n\n---\n```ts\nconst x = 1\n```\n$$x^2$$\n1. 一\n2. 二")
        #expect(blocks.contains(.task(id: 1, checked: true, text: "完成")))
        #expect(blocks.contains(.task(id: 2, checked: false, text: "待办")))
        #expect(blocks.contains(.blockquote(id: 3, text: "引用\n**粗体**")))
        #expect(blocks.contains(.table(id: 4, headers: ["A", "B"], rows: [["a|b", "`c|d`"]], alignments: [.leading, .trailing])))
        #expect(blocks.contains(.divider(id: 5)))
        #expect(blocks.contains(.codeBlock(id: 6, language: "ts", code: "const x = 1")))
        #expect(blocks.contains(.math(id: 7, source: "$$x^2$$")))
        #expect(blocks.count == 10)
        #expect(MarkdownReader.containsInlineMath("公式 $x^2$"))
        #expect(!MarkdownReader.containsInlineMath(#"转义 \$x\$"#))
        #expect(!MarkdownReader.isDivider("- - x"))
        #expect(MarkdownReader.tableCells(#"| \alpha | a\|b |"#) == [#"\alpha"#, "a|b"])
    }
    @Test func mathFenceAndUnclosedCodeRemainReadable() {
        let blocks = MarkdownReader.parse("\\[\na+b\n\\]\n~~~python\nprint(42)")
        #expect(blocks == [.math(id: 0, source: "\\[\na+b\n\\]"), .codeBlock(id: 1, language: "python", code: "print(42)")])
    }
    @Test("Highlighter preserves source and separates comments/strings", arguments: ["swift", "ts", "js", "py", "go", "rust", "json", "yaml", "bash", "sql"])
    func syntax(language: String) {
        let comment = ["py", "yaml", "bash"].contains(language) ? "# comment" : language == "sql" ? "-- comment" : "// comment"
        let code = "let value = \"https://example.test\" + 42\n\(comment)"
        let tokens = LightweightSyntax.tokens(code, language: language)
        #expect(tokens.map(\.text).joined() == code)
        #expect(tokens.contains { $0.kind == .string && $0.text == "\"https://example.test\"" })
        #expect(tokens.contains { $0.kind == .comment && $0.text == comment })
        #expect(tokens.contains { $0.kind == .number && $0.text == "42" })
    }
    @Test func lightweightSyntaxHighlightsAtUTF8Limit() {
        let prefix = "let value = 42\n"
        let source = prefix + String(repeating: " ", count: 16_384 - prefix.utf8.count)
        let tokens = LightweightSyntax.tokens(source, language: "swift")
        #expect(tokens.map(\.text).joined() == source)
        #expect(tokens.contains { $0.kind == .keyword && $0.text == "let" })
        #expect(tokens.contains { $0.kind == .number && $0.text == "42" })
    }

    @Test func lightweightSyntaxFallsBackOneByteOverLimit() {
        let prefix = "let value = 42\n"
        let source = prefix + String(repeating: " ", count: 16_385 - prefix.utf8.count)
        assertUncachedPlainSyntax(source)
    }

    @Test func oversizedLightweightSyntaxKeepsSourceWithoutCaching() throws {
        let source = "let value = 42\n" + String(repeating: "中", count: 5_500)
        try #require(source.count < 16_384 && source.utf8.count > 16_384)
        assertUncachedPlainSyntax(source)
    }

    private func assertUncachedPlainSyntax(_ source: String) {
        let tokens = LightweightSyntax.tokens(source, language: "swift")
        #expect(tokens == [CodeToken(text: source, kind: .plain)])
        #expect(!LightweightSyntax.tokenCache.contains("swift\0" + source))
    }

    @Test func workspaceReferencesNeverAcceptTraversalOrExternalURLs() {
        let text = #"查看 `src/a.ts` 与 @"中文/readme.md" [说明](docs/file.pdf)，`../secret.txt`，`/etc/passwd`，[外链](https://e.test/a.md) 和 /workspace/group/out/image.png"#
        #expect(WorkspacePath.references(in: text) == ["src/a.ts", "中文/readme.md", "docs/file.pdf", "out/image.png"])
        #expect(WorkspacePath.references(in: "查看 src/App.swift:12:4 和 `lib/a.ts:8` 与 https://example.test/docs/a.md") == ["src/App.swift", "lib/a.ts"])
        // Agent replies on Host workspaces link files by absolute host path.
        let root = "/Users/me/code/repo/"
        #expect(WorkspacePath.linkTarget("file:///Users/me/code/repo/internal/plan/plan_test.go", root: root) == .workspace("internal/plan/plan_test.go"))
        #expect(WorkspacePath.linkTarget("/Users/me/code/repo/a.go:12", root: root) == .workspace("a.go"))
        #expect(WorkspacePath.linkTarget("file:///Users/me/code/repo2/a.go", root: root) == .unmapped("/Users/me/code/repo2/a.go"))
        #expect(WorkspacePath.linkTarget("/Users/me/code/repo/../x/a.go", root: root) == .unmapped("/Users/me/code/repo/../x/a.go"))
        #expect(WorkspacePath.linkTarget("file:///Users/me/code/repo/internal/plan/plan_test.go") == .unmapped("/Users/me/code/repo/internal/plan/plan_test.go"))
        #expect(WorkspacePath.linkTarget("/Users/me/code/repo/a.go:12") == .unmapped("/Users/me/code/repo/a.go"))
        #expect(WorkspacePath.linkTarget("file:///workspace/group/src/a%20b.ts") == .workspace("src/a b.ts"))
        #expect(WorkspacePath.linkTarget("file://localhost/workspace/group/a.md") == .workspace("a.md"))
        #expect(WorkspacePath.linkTarget("file:/workspace/group/a.md") == .workspace("a.md"))
        #expect(WorkspacePath.linkTarget("file://host/share/a.md") == .unmapped("host/share/a.md"))
        #expect(WorkspacePath.linkTarget("/workspace/group/src/a.ts:3") == .workspace("src/a.ts"))
        #expect(WorkspacePath.linkTarget("internal/plan/plan_test.go") == .workspace("internal/plan/plan_test.go"))
        #expect(WorkspacePath.linkTarget("https://example.test/a.md") == nil)
        #expect(WorkspacePath.linkTarget("mailto:a@example.test") == nil)
        #expect(WorkspacePath.linkTarget("README.md:3") == .workspace("README.md"))
        #expect(WorkspacePath.linkTarget("file:///Users/me/repo/a.go#L12") == .unmapped("/Users/me/repo/a.go"))
        #expect(WorkspacePath.linkTarget("file:///workspace/group/../etc/passwd") == .unmapped("/workspace/group/../etc/passwd"))
        // Markdown hands relative links over percent-encoded; file URLs keep their absolute form.
        #expect(WorkspacePath.linkTarget(URL(string: "%E4%B8%AD%E6%96%87/read%20me.md", relativeTo: URL(string: "https://host.test/"))!) == .workspace("中文/read me.md"))
        #expect(WorkspacePath.linkTarget(URL(string: "file:///Users/me/code/repo/x.go")!, root: root) == .workspace("x.go"))
        #expect(WorkspacePath.linkTarget(URL(string: "https://example.test/a.md")!) == nil)
        #expect(!WorkspacePath.validDirectoryName(".."))
        #expect(!WorkspacePath.validDirectoryName("a/b"))
        #expect(WorkspacePath.validDirectoryName("新目录"))
        #expect(!WorkspaceFileKind.isEditable("App.swift"))
        #expect(WorkspaceFileKind.classify("App.swift") == .text)
    }
}
