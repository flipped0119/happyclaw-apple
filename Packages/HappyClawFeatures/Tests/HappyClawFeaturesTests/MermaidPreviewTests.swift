import Foundation
import Testing
@testable import HappyClawFeatures

@Suite("Mermaid preview parser & memo")
struct MermaidPreviewTests {
    @Test("isMermaidLanguage matches case-insensitively and ignores info string arguments")
    func matchesMermaidInfoStrings() {
        #expect(HCMermaidParser.isMermaidLanguage("mermaid"))
        #expect(HCMermaidParser.isMermaidLanguage(" Mermaid "))
        #expect(HCMermaidParser.isMermaidLanguage("mermaid title=\"系统架构\""))
        #expect(!HCMermaidParser.isMermaidLanguage("mermaidjs"))
        #expect(!HCMermaidParser.isMermaidLanguage("swift"))
    }

    @Test("Flowchart supports multi-char delimiters, unquoted parens, CJK IDs, chains, semicolons, fan-out, dashed/thick arrows, and hyphen labels")
    func flowchartRichSyntax() {
        let source = """
        flowchart LR
          网关[API 网关] -- "重试 1-2 次" --> 认证([OAuth2 认证 (PKCE)])
          认证 -. 异步校验 .-> 缓存[(Redis 缓存)] --> 结束((完成))
          A --> B; B ==>|同步| C
          X & Y --> Z
          %% comment A --> ShouldIgnore
          style 网关 fill:#fff
        """
        let diagram = HCMermaidParser.parseDiagram(source)
        #expect(diagram.title == "流程结构预览 · Flowchart")
        #expect(!diagram.hasMoreEdges)
        #expect(diagram.edges.count == 7)

        #expect(diagram.edges[0].from == "API 网关")
        #expect(diagram.edges[0].label == "重试 1-2 次")
        #expect(diagram.edges[0].to == "OAuth2 认证 (PKCE)")

        #expect(diagram.edges[1].from == "OAuth2 认证 (PKCE)")
        #expect(diagram.edges[1].label == "异步校验")
        #expect(diagram.edges[1].to == "Redis 缓存")

        #expect(diagram.edges[2].from == "Redis 缓存")
        #expect(diagram.edges[2].to == "完成")

        #expect(diagram.edges[3].from == "A" && diagram.edges[3].to == "B")
        #expect(diagram.edges[4].from == "B" && diagram.edges[4].label == "同步" && diagram.edges[4].to == "C")

        #expect(diagram.edges[5].from == "X" && diagram.edges[5].to == "Z")
        #expect(diagram.edges[6].from == "Y" && diagram.edges[6].to == "Z")
    }

    @Test("Sequence, state, class, and ER diagrams resolve aliases and relation operators")
    func sequenceStateClassAndER() {
        let seq = """
        sequenceDiagram
          participant U as 用户
          actor S as 服务端
          U->>S: 发起请求
          S-->>U: 返回结果
        """
        let seqDiagram = HCMermaidParser.parseDiagram(seq)
        #expect(seqDiagram.title == "时序结构预览 · Sequence")
        #expect(seqDiagram.edges.count == 2)
        #expect(seqDiagram.edges[0].from == "用户")
        #expect(seqDiagram.edges[0].to == "服务端")
        #expect(seqDiagram.edges[0].label == "发起请求")
        #expect(seqDiagram.edges[1].from == "服务端")
        #expect(seqDiagram.edges[1].to == "用户")
        #expect(seqDiagram.edges[1].label == "返回结果")

        let state = """
        stateDiagram-v2
          state "等待输入" as Idle
          [*] --> Idle
          Idle --> [*] : 超时
        """
        let stateDiagram = HCMermaidParser.parseDiagram(state)
        #expect(stateDiagram.title == "状态结构预览 · State")
        #expect(stateDiagram.edges.count == 2)
        #expect(stateDiagram.edges[0].from == "开始")
        #expect(stateDiagram.edges[0].to == "等待输入")
        #expect(stateDiagram.edges[1].from == "等待输入")
        #expect(stateDiagram.edges[1].to == "结束")
        #expect(stateDiagram.edges[1].label == "超时")

        let er = """
        erDiagram
          USER ||--o{ ORDER : places
        """
        let erDiagram = HCMermaidParser.parseDiagram(er)
        #expect(erDiagram.title == "实体关系预览 · ER")
        #expect(erDiagram.edges.count == 1)
        #expect(erDiagram.edges[0].from == "USER")
        #expect(erDiagram.edges[0].to == "ORDER")
        #expect(erDiagram.edges[0].label == "places")

        let cls = """
        classDiagram
          Animal <|-- Dog : inherits
          Order *-- LineItem
        """
        let clsDiagram = HCMermaidParser.parseDiagram(cls)
        #expect(clsDiagram.title == "类结构预览 · Class")
        #expect(clsDiagram.edges.count == 2)
        #expect(clsDiagram.edges[0].from == "Animal" && clsDiagram.edges[0].to == "Dog" && clsDiagram.edges[0].label == "inherits")
        #expect(clsDiagram.edges[1].from == "Order" && clsDiagram.edges[1].to == "LineItem")
    }

    @Test("Parser bounds edge count, flags truncation, handles ReDoS inputs, and memo skips oversized sources")
    func limitsTruncationAndSafety() {
        var lines = ["flowchart TD"]
        for i in 0..<(HCMermaidParser.maxParsedEdges + 10) {
            lines.append("N\(i) --> N\(i + 1)")
        }
        let output = HCMermaidParser.parseDiagram(lines.joined(separator: "\n"))
        #expect(output.edges.count == HCMermaidParser.maxParsedEdges)
        #expect(output.hasMoreEdges)

        let pathological = "flowchart LR\n  A[" + String(repeating: "\"", count: 80) + "-->B"
        #expect(HCMermaidParser.parseEdges(pathological).isEmpty)

        #expect(HCMermaidParser.stableKey(for: "A-->B", prefix: "mermaid") == HCMermaidParser.stableKey(for: "A-->B", prefix: "mermaid"))
        #expect(HCMermaidParser.stableKey(for: "A-->B", prefix: "mermaid") != HCMermaidParser.stableKey(for: "A-->C", prefix: "mermaid"))
    }

    @Test("Lexer handles escaped quotes, inline comments, bracket fallbacks, pipe quotes, mixed chains, and aliases")
    func lexerEdgeCases() {
        // Escaped quotes & `%%` inside quotes
        let escaped = """
        flowchart LR
          A["a \\" b %% c"] --> B["10\\" monitor"] %% trailing comment
          C["10\\" screen"] --> D
        """
        let escapedEdges = HCMermaidParser.parseEdges(escaped)
        #expect(escapedEdges.count == 2)
        #expect(escapedEdges[0].from == "a \" b %% c")
        #expect(escapedEdges[0].to == "10\" monitor")
        #expect(escapedEdges[1].from == "10\" screen")
        #expect(escapedEdges[1].to == "D")

        // Explicit alias not clobbered by colon message or arrow label text
        let alias = """
        sequenceDiagram
          participant S as 服务端
          actor U as 用户
          U->>S: S(v2) 请求
        """
        let aliasEdges = HCMermaidParser.parseEdges(alias)
        #expect(aliasEdges.count == 1)
        #expect(aliasEdges[0].from == "用户" && aliasEdges[0].to == "服务端")

        let arrowLabel = """
        flowchart LR
          A[起点] -- "check A(1)" --> B[终点]
          A -->|B(2)| C
        """
        let arrowLabelEdges = HCMermaidParser.parseEdges(arrowLabel)
        #expect(arrowLabelEdges.count == 2)
        #expect(arrowLabelEdges[0].from == "起点" && arrowLabelEdges[0].to == "终点")
        #expect(arrowLabelEdges[1].from == "起点" && arrowLabelEdges[1].to == "C")

        // `End` / `class` as node IDs must not be skipped, while tab-separated directives are skipped
        let keywords = """
        flowchart TD
          Start --> End
          End --> Cleanup
          style\tStart fill:#fff
        """
        let kwEdges = HCMermaidParser.parseEdges(keywords)
        #expect(kwEdges.count == 2)
        #expect(kwEdges[1].from == "End" && kwEdges[1].to == "Cleanup")

        // Mixed chained labeled connector & quoted arrow/pipe labels
        let mixed = """
        flowchart LR
          A -- first --- B --> C
          X -- "a --> b" --> Y
          P -->|"x|y"| Q
        """
        let mixedEdges = HCMermaidParser.parseEdges(mixed)
        #expect(mixedEdges.count == 4)
        #expect(mixedEdges[0].from == "A" && mixedEdges[0].label == "first" && mixedEdges[0].to == "B")
        #expect(mixedEdges[1].from == "B" && mixedEdges[1].to == "C")
        #expect(mixedEdges[2].from == "X" && mixedEdges[2].label == "a --> b" && mixedEdges[2].to == "Y")
        #expect(mixedEdges[3].from == "P" && mixedEdges[3].label == "x|y" && mixedEdges[3].to == "Q")

        // Bracket fallbacks & flag shape with interior `>`
        let shapes = """
        flowchart LR
          A[(v1) 网关] --> B>x > 0]
          C["多行\n标签"] --> D
        """
        let shapeEdges = HCMermaidParser.parseEdges(shapes)
        #expect(shapeEdges.count == 2)
        #expect(shapeEdges[0].from == "(v1) 网关" && shapeEdges[0].to == "x > 0")
        #expect(shapeEdges[1].from == "多行 标签" && shapeEdges[1].to == "D")

        // State alias containing `" as "` and ER dashed connector
        let state = """
        stateDiagram-v2
          state "save as draft" as Draft
          [*] --> Draft
        """
        let stateEdges = HCMermaidParser.parseEdges(state)
        #expect(stateEdges.count == 1)
        #expect(stateEdges[0].from == "开始" && stateEdges[0].to == "save as draft")

        let erDashed = "erDiagram\n  USER ||..o{ ORDER : places"
        #expect(HCMermaidParser.parseEdges(erDashed).count == 1)
    }

    @Test("Source-only chart kinds never emit bogus edges even when titles contain arrows")
    func sourceOnlyKindsEmitNoEdges() {
        let gantt = "gantt\n  title 计划\n  Migrate A --> B : a1, 2026-01-01, 3d"
        let mindmap = "mindmap\n  root((A --> B))"
        let pie = "pie\n  \"A --> B\" : 40"
        let git = "gitGraph\n  commit id: \"A --> B\""
        let xy = "xychart-beta\n  x-axis [A --> B, C]"
        for src in [gantt, mindmap, pie, git, xy] {
            #expect(HCMermaidParser.parseDiagram(src).edges.isEmpty)
        }
    }

    @Test("Comment quotes/semicolons, whitespace before quotes/colons/pipes, fan-out budget, long labeled arrows, word boundaries, and unescape work cleanly")
    func remainingLexerHardeningCases() {
        // Odd quote and semicolon inside `%%` comment must not swallow or fabricate edges.
        let commentCases = """
        flowchart LR
          A --> B %% TODO: "unclosed; X --> Y
          C --> D
        """
        let commentEdges = HCMermaidParser.parseEdges(commentCases)
        #expect(commentEdges.count == 2)
        #expect(commentEdges[0].from == "A" && commentEdges[0].to == "B")
        #expect(commentEdges[1].from == "C" && commentEdges[1].to == "D")

        // Spaces before `"`, `|`, `:` must not corrupt alias collection.
        let spaced = """
        flowchart LR
          A -- "B(1)" --> B[Real]
          C[c] : D(fake)
          E[e] |F(fake)|
          D --> F
        """
        let spacedEdges = HCMermaidParser.parseEdges(spaced)
        #expect(spacedEdges.count == 2)
        #expect(spacedEdges[0].to == "Real")
        #expect(spacedEdges[1].from == "D" && spacedEdges[1].to == "F")

        // Fan-out stops immediately at maxParsedEdges without allocating millions of tuples.
        let left = (0..<120).map { "L\($0)" }.joined(separator: " & ")
        let right = (0..<120).map { "R\($0)" }.joined(separator: " & ")
        let fanOut = HCMermaidParser.parseDiagram("flowchart LR\n  \(left) --> \(right)")
        #expect(fanOut.edges.count == HCMermaidParser.maxParsedEdges)
        #expect(fanOut.hasMoreEdges)

        // Extended labeled arrow `--->` must not be truncated by `---`.
        let longArrow = HCMermaidParser.parseEdges("flowchart LR\n  A -- retry ---> B")
        #expect(longArrow.count == 1)
        #expect(longArrow[0].from == "A" && longArrow[0].label == "retry" && longArrow[0].to == "B")

        // Node names starting with chart keywords and keyword nodes with inline labels keep their edges.
        let headerWord = HCMermaidParser.parseDiagram("PieChart --> API")
        #expect(headerWord.edges.count == 1)
        let keywordInline = HCMermaidParser.parseEdges("flowchart TD\n  End[结束] --> Cleanup")
        #expect(keywordInline.count == 1 && keywordInline[0].from == "结束" && keywordInline[0].to == "Cleanup")

        // Unescape `\\` and `\"` in one pass.
        let escapedBS = HCMermaidParser.parseEdges("flowchart LR\n  A[\"path\\\\\"] --> B[\"a \\\\\\\" b\"]")
        #expect(escapedBS.count == 1)
        #expect(escapedBS[0].from == "path\\")
        #expect(escapedBS[0].to == "a \\\" b")
    }
}
