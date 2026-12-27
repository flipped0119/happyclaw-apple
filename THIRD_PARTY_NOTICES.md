# Third-Party Notices

HappyClaw iOS is released under the MIT License (see `LICENSE`). The UI patterns and components listed below are adapted from open-source projects and remain under their respective licenses.

## Persona (`nwverse/persona`)

- Source: https://github.com/nwverse/persona
- License: MIT License

Adapted components in `Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/PersonaAdaptedComponents.swift`:

- `HCSheetClose` / `HCSheetConfirm` — adapted from `apple/Persona/DesignSystem/SheetActions.swift` (consistent iOS 26 `Button(role: .close)` high-contrast close action and confirm/busy toolbar control).
- `HCApprovalCard` / `HCApprovalQuestion` / `HCApprovalAnswers` — adapted from `apple/Packages/BeautifulUI/Sources/BeautifulUI/Components/ApprovalCard.swift` (single/multi-choice agent questions with detail subtitles, recommended tags, and free-text fallback).
- `HCTaskRows` / `HCTaskItem` — adapted from `apple/Packages/BeautifulUI/Sources/BeautifulUI/Components/TaskRows.swift` (live subagent/workflow progress capsules with pending/running/completed/failed states and expandable detail rows).
- `HCConfirmationQueue` — adapted from `apple/Persona/App/PhoneConfirmations.swift` (FIFO single-dialog confirmation queue backed by `CheckedContinuation`).
- `HCToastCapsule` — adapted from `apple/Persona/DesignSystem/Toasts.swift` (semantic Liquid Glass toast capsule with action hit-targets).
- `StreamReveal` / `StreamWords` (`Packages/HappyClawKit/Sources/HappyClawKit/`) — adapted from `apple/Packages/PersonaKit/Sources/PersonaKit/StreamReveal.swift` and `StreamWords.swift` (even, word-by-word reveal of a streaming reply).
- `HCStateCache` / `HCCoalescedRefresh` (`Packages/HappyClawCore/Sources/HappyClawCore/StateCache.swift`) — adapted from `apple/Packages/PersonaWire/Sources/PersonaWire/StateCache.swift` and `apple/Persona/App/CoalescedRefresh.swift` (serial atomic SWR disk snapshots and coalesced refresh deduplication).
- `HCAnswerParts` (`Packages/HappyClawCore/Sources/HappyClawCore/AnswerParts.swift`) — adapted from `apple/Packages/PersonaKit/Sources/PersonaKit/AnswerParts.swift` (long finished replies cut between top-level Markdown blocks into separate chat-list rows, so only the parts near the screen are laid out).
- `HCMainThreadStack` (`Packages/HappyClawDiagnostics/Sources/HappyClawDiagnostics/MainThreadStack.swift`) and the stack sample in `HCHangWatchdog` — adapted from `apple/Persona/App/MainThreadStack.swift` and `apple/Persona/App/MainThreadWatchdog.swift` (suspend the main Mach thread past the hang threshold, copy its frame-pointer chain without allocating, resume, then symbolicate with `dladdr` and the image UUID).
- MetricKit past-payload pickup and content-digest deduplication in `HCCrashDiagnosticsCenter` — adapted from `apple/Persona/DevMode/DevMetrics.swift` (`pastDiagnosticPayloads`, FNV-1a digest of the payload JSON).
- `HCMermaidRenderer` & `HCMermaidSidewaysScroll` (`Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/HCMermaidRenderer.swift`, `HCMermaidInlinePreview.swift`) — adapted from `apple/Persona/Views/Chat/RenderedMarkdown.swift` and `apple/Persona/DesignSystem/SidewaysScroll.swift` (single-instance offscreen `WKWebView` with zero-network CSP/rule-list sandbox, serial render queue, concurrent request deduplication, cancellation-safe waiters, two-tier memory/disk PNG cache, and edge-fade horizontal scroll).
- Patterns, not code: keeping per-token reads in small leaf views and measuring with an in-app scripted scroll (`ChatActiveTodosStrip`, `ChatStressAutopilot`) follow `docs/apple/performance.md` (rules P5 and P7, "Measuring") and `apple/Persona/Views/Chat/FrameStats.swift`.

## Mermaid (`mermaid-js/mermaid`)

- Source: https://github.com/mermaid-js/mermaid
- Version: `11.16.1`
- License: MIT License (full text bundled at `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Resources/Mermaid/mermaid-LICENSE.txt`)
- Bundled asset: `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Resources/Mermaid/mermaid.min.js` (loaded strictly offline inside a zero-network `WKWebView` sandbox by `HCMermaidRenderer`).

## Hermex (`uzairansaruzi/hermex`)

- Source: https://github.com/uzairansaruzi/hermex
- License: MIT License

Adapted patterns and components:
- `HCHaptics` (`Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/Haptics.swift`) — modeled after `SessionHaptics.swift` and `ChatHaptics.swift`.
- `HCTactileButtonStyle` (`Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/TactileButtonStyle.swift`) — adapted from `ChatTactileButtonStyle.swift`.
- `HCContextWindowRingView` (`Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/ContextWindowRingView.swift`) — adapted from `ContextWindowIndicatorView.swift`.
- `HCChatScrollPolicy` (`Packages/HappyClawCore/Sources/HappyClawCore/ChatScrollPolicy.swift`) — adapted from `ChatScrollPolicy.swift`.
- `HCFontFamily`, `HCMotion.freshRowTransition`, `HCNetworkPathMonitor`, and favorite model pinning — inspired by `AppFont.swift`, `ChatMotion.swift`, `NetworkPathMonitor`, and `DefaultModelPickerView.swift`.

## Scarf (`awizemann/scarf`) & Orca (`stablyai/orca`)

- Sources: https://github.com/awizemann/scarf, https://github.com/stablyai/orca
- License: MIT License

Adapted patterns:
- Per-tab isolated `NavigationStack` architecture, compact list density (`hcListDensity` / `hcCompactListRow`), and tool-category icon tinting — inspired by `ScarfGoTabRoot.swift`, `ListDensity.swift`, and `ToolKind+Tone.swift`.
- Bounded in-memory diagnostic ring buffer (`HCDiagnosticsLog`) and in-app connection log viewer — inspired by `ScarfMonRingBuffer.swift` and Orca `mobile/app/connection-log.tsx`.

```text
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## 批次 3：数学公式与 Mermaid 的选择

- **数学公式**：Apple 客户端不打包 KaTeX，公式采用原生格式器展示并保留“在浏览器中查看”入口。
- **Mermaid 图表**：自 Mermaid 离线渲染升级起，客户端内置 MIT 许可的离线 `mermaid.min.js`（v11.16.1，零网络 CSP + `WKContentRuleList` 严格离线沙箱、单实例串行渲染与二级 PNG 缓存），同时保留 `HCMermaidParser` 零等待结构预览与源码降级，不依赖任何外部 CDN 或网络请求。
- 原生 Markdown、代码高亮、Diff、PDF 预览与分享不依赖第三方渲染器。

文件编辑通过标准版 content GET/PUT 完成。保存前比较最新正文与打开时的正文；发现差异时保留草稿并提示重新加载。
服务端没有 expectedRevision、ETag/If-Match 或其他原子条件写入字段，因此此检查不能消除 GET 与 PUT 之间的竞态。
