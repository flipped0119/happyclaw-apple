import Foundation
import SwiftUI
import Testing
@testable import HappyClawChatUI

@Suite("HCSyntaxHighlighter Alma Parity & Per-Block Wrap Toggle")
struct HCSyntaxHighlighterAndCodeHeaderTests {
    private func kinds(in code: String, language: String, matching needle: String) -> [HCSyntaxHighlighter.TokenKind] {
        let ns = code as NSString
        let target = ns.range(of: needle)
        guard target.location != NSNotFound else { return [] }
        return HCSyntaxHighlighter.tokenize(code, language: language)
            .filter { $0.range == target }
            .map(\.kind)
    }

    @Test("Canonical language aliases cover HTML/XML/SVG, CSS/SCSS, C-family, Java, Kotlin, C#, TOML/INI, and Markdown")
    func canonicalLanguageMappings() {
        for alias in ["html", "HTML", "htm", "xml", "svg", "xhtml", "plist"] {
            #expect(HCSyntaxHighlighter.canonicalLanguage(alias) == "html")
        }
        for alias in ["css", "scss", "sass", "less"] {
            #expect(HCSyntaxHighlighter.canonicalLanguage(alias) == "css")
        }
        for alias in ["c", "h", "cpp", "cc", "cxx", "hpp", "c++", "objc", "objective-c", "m", "mm"] {
            #expect(HCSyntaxHighlighter.canonicalLanguage(alias) == "c")
        }
        #expect(HCSyntaxHighlighter.canonicalLanguage("java") == "java")
        for alias in ["kt", "kts", "kotlin"] {
            #expect(HCSyntaxHighlighter.canonicalLanguage(alias) == "kotlin")
        }
        for alias in ["cs", "csharp", "c#"] {
            #expect(HCSyntaxHighlighter.canonicalLanguage(alias) == "csharp")
        }
        for alias in ["toml", "ini", "cfg", "conf"] {
            #expect(HCSyntaxHighlighter.canonicalLanguage(alias) == "toml")
        }
        for alias in ["md", "markdown", "mdx"] {
            #expect(HCSyntaxHighlighter.canonicalLanguage(alias) == "markdown")
        }
        #expect(HCSyntaxHighlighter.canonicalLanguage("unknown-lang") == nil)
    }

    @Test("Highlights funcName and @attribute tokens while keeping keywords higher precedence")
    func highlightsFuncNameAndAttributes() {
        let swiftCode = """
        @MainActor
        func renderFrame(count: Int) {
            if (count > 0) {
                drawBadge(count)
            }
        }
        """
        let spans = HCSyntaxHighlighter.tokenize(swiftCode, language: "swift")
        #expect(kinds(in: swiftCode, language: "swift", matching: "@MainActor").contains(.attribute))
        #expect(kinds(in: swiftCode, language: "swift", matching: "renderFrame").contains(.funcName))
        #expect(kinds(in: swiftCode, language: "swift", matching: "drawBadge").contains(.funcName))
        // Keywords like `if` appear later in spans so they take final precedence over `funcName`.
        #expect(kinds(in: swiftCode, language: "swift", matching: "if").last == .keyword)
        #expect(!spans.isEmpty)

        // Render produces attributed runs for both light and dark themes without dropping text.
        let renderedDark = HCSyntaxHighlighter.render(code: swiftCode, spans: spans, isDark: true)
        let renderedLight = HCSyntaxHighlighter.render(code: swiftCode, spans: spans, isDark: false)
        #expect(String(renderedDark.characters) == swiftCode)
        #expect(String(renderedLight.characters) == swiftCode)
    }

    @Test("Highlights HTML/XML/SVG tags, attributes, values, and HTML comments")
    func highlightsHTMLAndSVG() {
        let html = """
        <!DOCTYPE html>
        <!-- header comment -->
        <svg viewBox="0 0 24 24" class="icon">
          <path d="M0 0" />
        </svg>
        """
        #expect(kinds(in: html, language: "svg", matching: "svg").contains(.keyword))
        #expect(kinds(in: html, language: "svg", matching: "viewBox").contains(.attribute))
        #expect(kinds(in: html, language: "svg", matching: "\"0 0 24 24\"").contains(.string))
        #expect(kinds(in: html, language: "svg", matching: "<!-- header comment -->").last == .comment)
    }

    @Test("Highlights CSS/SCSS properties, selectors, at-rules, functions, hex colors, and comments")
    func highlightsCSSAndSCSS() {
        let scss = """
        @media (prefers-color-scheme: dark) {
          .card-body {
            background-color: #1e1e1e;
            width: calc(100% - 16px); // inline scss comment
          }
        }
        """
        #expect(kinds(in: scss, language: "scss", matching: "@media").contains(.keyword))
        #expect(kinds(in: scss, language: "scss", matching: ".card-body").contains(.type))
        #expect(kinds(in: scss, language: "scss", matching: "background-color").contains(.attribute))
        #expect(kinds(in: scss, language: "scss", matching: "#1e1e1e").contains(.number))
        #expect(kinds(in: scss, language: "scss", matching: "calc").contains(.funcName))
        #expect(HCSyntaxHighlighter.tokenize(scss, language: "scss").contains { $0.kind == .comment })
    }

    @Test("Highlights C/C++/ObjC, Java, Kotlin, C#, TOML/INI, and Markdown")
    func highlightsExtendedLanguageFamily() {
        let cpp = "#include <vector>\nint computeSum(int n) { return n + 1; }"
        #expect(kinds(in: cpp, language: "cpp", matching: "#include").contains(.attribute))
        #expect(kinds(in: cpp, language: "cpp", matching: "computeSum").contains(.funcName))
        #expect(kinds(in: cpp, language: "cpp", matching: "return").last == .keyword)

        let java = "@Override\npublic String buildTitle() { return \"ok\"; }"
        #expect(kinds(in: java, language: "java", matching: "@Override").contains(.attribute))
        #expect(kinds(in: java, language: "java", matching: "buildTitle").contains(.funcName))

        let kotlin = "@Composable\nfun CardRow() { val count = 3 }"
        #expect(kinds(in: kotlin, language: "kotlin", matching: "@Composable").contains(.attribute))
        #expect(kinds(in: kotlin, language: "kotlin", matching: "fun").last == .keyword)

        let csharp = "[Serializable]\npublic async Task RunAsync() { await Execute(); }"
        #expect(kinds(in: csharp, language: "c#", matching: "[Serializable]").contains(.attribute))
        #expect(kinds(in: csharp, language: "c#", matching: "async").last == .keyword)

        let toml = "[package]\nname = \"happyclaw\"\nenabled = true # flag\n; ini comment"
        #expect(kinds(in: toml, language: "toml", matching: "[package]").contains(.keyword))
        #expect(kinds(in: toml, language: "toml", matching: "name").contains(.attribute))
        #expect(kinds(in: toml, language: "toml", matching: "\"happyclaw\"").contains(.string))
        #expect(HCSyntaxHighlighter.tokenize(toml, language: "ini").filter { $0.kind == .comment }.count == 2)

        let md = "# Heading\n- **Bold** `code` [link](https://example.com)\n> quote"
        #expect(kinds(in: md, language: "markdown", matching: "# Heading").contains(.keyword))
        #expect(kinds(in: md, language: "markdown", matching: "`code`").contains(.string))
        #expect(kinds(in: md, language: "markdown", matching: "[link](https://example.com)").contains(.funcName))
        #expect(kinds(in: md, language: "markdown", matching: "> quote").contains(.comment))
    }

    @Test("Allows highlighting up to 65,536 bytes and safely skips payloads over 65,536 bytes")
    func enforces65536ByteCeiling() {
        #expect(HCSyntaxHighlighter.maxHighlightBytes == 65_536)

        let prefix = "let answer = 42\n"
        let atLimit = prefix + String(repeating: " ", count: HCSyntaxHighlighter.maxHighlightBytes - prefix.utf8.count)
        #expect(atLimit.utf8.count == 65_536)
        #expect(!HCSyntaxHighlighter.tokenize(atLimit, language: "swift").isEmpty)

        let overLimit = atLimit + " "
        #expect(overLimit.utf8.count == 65_537)
        #expect(HCSyntaxHighlighter.tokenize(overLimit, language: "swift").isEmpty)
    }

    @Test("Per-block wrap toggle overrides global default cleanly and isolates blocks in ChatRowUIStateStore")
    @MainActor
    func perBlockWrapTogglePolicyAndStoreIsolation() {
        #expect(HCCodeBlockWrapPolicy.effectiveWrap(override: nil, globalDefault: false) == false)
        #expect(HCCodeBlockWrapPolicy.effectiveWrap(override: nil, globalDefault: true) == true)
        #expect(HCCodeBlockWrapPolicy.toggledOverride(currentOverride: nil, globalDefault: false) == .wrapped)
        #expect(HCCodeBlockWrapPolicy.toggledOverride(currentOverride: .wrapped, globalDefault: false) == nil)
        #expect(HCCodeBlockWrapPolicy.toggledOverride(currentOverride: nil, globalDefault: true) == .unwrapped)
        #expect(HCCodeBlockWrapPolicy.toggledOverride(currentOverride: .unwrapped, globalDefault: true) == nil)

        let store = ChatRowUIStateStore()
        var localA: HCCodeBlockWrapOverride? = nil
        var localB: HCCodeBlockWrapOverride? = nil
        let bindingA = HCCodeBlockWrapPolicy.binding(
            store: store,
            scope: "msg-1",
            foldKey: "code:b0",
            globalDefault: false,
            localOverride: Binding(get: { localA }, set: { localA = $0 })
        )
        let bindingB = HCCodeBlockWrapPolicy.binding(
            store: store,
            scope: "msg-1",
            foldKey: "code:b1",
            globalDefault: false,
            localOverride: Binding(get: { localB }, set: { localB = $0 })
        )
        #expect(bindingA.wrappedValue == false)
        #expect(bindingB.wrappedValue == false)
        bindingA.wrappedValue.toggle()
        #expect(bindingA.wrappedValue == true)
        #expect(bindingB.wrappedValue == false)
        bindingA.wrappedValue.toggle()
        #expect(bindingA.wrappedValue == false)
    }

    @Test("Merges nested single-quoted strings inside double-quoted strings so URLs are never misclassified as comments")
    func overlappingStringRangesProtectURLsFromCommentDetection() {
        let code = #"let url = "prefix 'a' 'b' https://example.com/path""#
        let spans = HCSyntaxHighlighter.tokenize(code, language: "swift")
        let commentSpans = spans.filter { $0.kind == .comment }
        #expect(commentSpans.isEmpty)
        let stringSpans = spans.filter { $0.kind == .string }
        #expect(!stringSpans.isEmpty)
    }
}
