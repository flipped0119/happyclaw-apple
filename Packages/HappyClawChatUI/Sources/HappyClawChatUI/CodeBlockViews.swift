import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawSession
import HappyClawFeatureSupport

/// Pieces every code block draws, whole (`MarkdownCodeBlockView`) or as line chunks
/// (`ChatCodeChunkView`), so a chunked block looks exactly like a whole one.

/// Per-block line-wrap override stored in `ChatRowUIStateStore` (`nil` inherits `palette.wrapsCodeLines`).
public enum HCCodeBlockWrapOverride: String, Sendable, Equatable {
    case wrapped
    case unwrapped
}

public enum HCCodeBlockWrapPolicy {
    public static func statePart(for foldKey: String) -> String {
        foldKey.isEmpty ? "code:wrap" : "\(foldKey)|wrap"
    }

    public static func effectiveWrap(override: HCCodeBlockWrapOverride?, globalDefault: Bool) -> Bool {
        switch override {
        case .wrapped: true
        case .unwrapped: false
        case nil: globalDefault
        }
    }

    public static func toggledOverride(currentOverride: HCCodeBlockWrapOverride?, globalDefault: Bool) -> HCCodeBlockWrapOverride? {
        let next = !effectiveWrap(override: currentOverride, globalDefault: globalDefault)
        if next == globalDefault { return nil }
        return next ? .wrapped : .unwrapped
    }

    @MainActor
    public static func binding(
        store: ChatRowUIStateStore?,
        scope: String?,
        foldKey: String,
        globalDefault: Bool,
        localOverride: Binding<HCCodeBlockWrapOverride?>
    ) -> Binding<Bool> {
        let part = statePart(for: foldKey)
        if let store, let scope, !scope.isEmpty {
            let key = ChatRowUIStateStore.key(scope: scope, part: part)
            return Binding(
                get: {
                    let override = store.choiceValue(key).flatMap(HCCodeBlockWrapOverride.init(rawValue:))
                    return effectiveWrap(override: override, globalDefault: globalDefault)
                },
                set: { newValue in
                    let nextOverride: HCCodeBlockWrapOverride? = (newValue == globalDefault)
                        ? nil
                        : (newValue ? .wrapped : .unwrapped)
                    store.setChoiceValue(key, nextOverride?.rawValue)
                }
            )
        }
        return Binding(
            get: { effectiveWrap(override: localOverride.wrappedValue, globalDefault: globalDefault) },
            set: { newValue in
                localOverride.wrappedValue = (newValue == globalDefault)
                    ? nil
                    : (newValue ? .wrapped : .unwrapped)
            }
        )
    }
}

/// Language label, optional accessory ("收起"), optional per-block wrap toggle, HTML preview, and
/// native borderless copy button. `code` is read only on demand.
public struct HCCodeBlockHeader<Accessory: View>: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let language: String
    public let code: () -> String
    public var allowHTMLPreview: Bool = true
    /// Optional precomputed HTML/SVG preview eligibility flag (computed once during chunking) so
    /// collapsed/expanded chunked blocks never re-assemble and scan all chunks in SwiftUI `body`.
    public var precomputedHTMLPreviewable: Bool? = nil
    public var wrapsLines: Binding<Bool>? = nil
    @ViewBuilder public var accessory: () -> Accessory
    @State private var copied = false
    @State private var showingHTMLPreview = false

    public init(
        language: String,
        code: @escaping () -> String,
        allowHTMLPreview: Bool = true,
        precomputedHTMLPreviewable: Bool? = nil,
        wrapsLines: Binding<Bool>? = nil,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.language = language
        self.code = code
        self.allowHTMLPreview = allowHTMLPreview
        self.precomputedHTMLPreviewable = precomputedHTMLPreviewable
        self.wrapsLines = wrapsLines
        self.accessory = accessory
    }

    private var canPreviewHTML: Bool {
        guard allowHTMLPreview else { return false }
        if let precomputedHTMLPreviewable {
            return precomputedHTMLPreviewable
        }
        guard HCHTMLSandboxPreviewPolicy.isPreviewableLanguage(language) else {
            return false
        }
        return HCHTMLSandboxPreviewPolicy.isPreviewable(language: language, code: code())
    }

    public var body: some View {
        VStack(spacing: 0) {
            bar
            Divider().overlay(palette.border.opacity(0.45))
        }
        .sheet(isPresented: $showingHTMLPreview) {
            HCHTMLSandboxPreviewSheet(language: language, code: code())
        }
    }

    private var bar: some View {
        HStack(spacing: 4) {
            Text(language.isEmpty ? "code" : language)
                .font(.caption2.weight(.semibold).monospaced())
                .foregroundStyle(palette.textMuted)
                .lineLimit(1)
            Spacer(minLength: 4)
            accessory()
            if let wrapsLines {
                let isWrapped = wrapsLines.wrappedValue
                Button {
                    HCHaptics.selection()
                    wrapsLines.wrappedValue.toggle()
                } label: {
                    Image(systemName: "arrow.turn.down.left")
                        .hcScaledFont(size: 11, weight: isWrapped ? .semibold : .regular)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .tint(isWrapped ? palette.accent : palette.textSecondary)
                .accessibilityLabel(isWrapped ? "取消自动换行" : "开启自动换行")
                .help(isWrapped ? "取消自动换行" : "自动换行")
            }
            if canPreviewHTML {
                Button {
                    HCHaptics.light()
                    showingHTMLPreview = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "eye")
                            .hcScaledFont(size: 10, weight: .semibold)
                        Text("预览")
                            .font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .tint(palette.textSecondary)
                .accessibilityLabel("预览 \(language.uppercased()) 内容")
            }
            Button {
                HCClipboard.copy(code())
                HCHaptics.success()
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) { copied = true }
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) { copied = false }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .hcScaledFont(size: 10, weight: .semibold)
                        .hcSymbolReplace()
                    Text(copied ? "已复制" : "复制")
                        .font(.caption2.weight(.medium))
                }
                .padding(.horizontal, 8)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .tint(copied ? palette.success : palette.textSecondary)
            .accessibilityLabel(copied ? "代码已复制" : "复制代码块")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(palette.surface.opacity(0.65))
    }
}

extension HCCodeBlockHeader where Accessory == EmptyView {
    public init(
        language: String,
        code: @escaping () -> String,
        allowHTMLPreview: Bool = true,
        precomputedHTMLPreviewable: Bool? = nil,
        wrapsLines: Binding<Bool>? = nil
    ) {
        self.init(
            language: language,
            code: code,
            allowHTMLPreview: allowHTMLPreview,
            precomputedHTMLPreviewable: precomputedHTMLPreviewable,
            wrapsLines: wrapsLines
        ) { EmptyView() }
    }
}

public enum HCCodeBlockMetrics {
    public static func cornerRadius(_ palette: HappyClawPalette) -> CGFloat { max(10, palette.cardCornerRadius - 2) }
    public static let borderLineWidth: CGFloat = 0.5
    public static let padding: CGFloat = 12
    public static let fadeHeight: CGFloat = 56
    /// Gap between a diff's runs (`HCDiffCodeText`), kept where a chunk edge cuts a block.
    public static let diffRunSpacing: CGFloat = 2
    /// How far a continuing chunk's background reaches up over the chunk above it.
    public static let seamOverlap: CGFloat = 1
}

/// Code shown highlighted when its highlighting is known (`HighlightedCodeCache`), plain until
/// then. Highlighting only colours the text, so the switch never changes its height. It is
/// computed off the main actor and kept by this view when the shared cache does not keep it.
public struct HCHighlightedCodeText: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcNativeProseRow) private var nativeProseRow
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    public let code: String
    public let language: String
    public var deferHighlighting = false
    /// Off for the sealed chunks of a streaming block, like the rest of a streaming reply.
    public var selectable = true
    /// Optional per-block wrap override (`nil` inherits `palette.wrapsCodeLines`).
    public var wrapsLines: Bool? = nil
    @State private var localHighlight: HighlightedCode?

    public init(code: String, language: String, deferHighlighting: Bool = false, selectable: Bool = true, wrapsLines: Bool? = nil) {
        self.code = code
        self.language = language
        self.deferHighlighting = deferHighlighting
        self.selectable = selectable
        self.wrapsLines = wrapsLines
    }

    public nonisolated static func == (lhs: HCHighlightedCodeText, rhs: HCHighlightedCodeText) -> Bool {
        lhs.code == rhs.code && lhs.language == rhs.language && lhs.deferHighlighting == rhs.deferHighlighting
            && lhs.selectable == rhs.selectable && lhs.wrapsLines == rhs.wrapsLines
    }

    @ViewBuilder
    public var body: some View {
        if !deferHighlighting, HCLongCodeSlicePlan.shouldSlice(code) {
            HCLongCodeSlicedView(
                code: code,
                language: language,
                selectable: selectable,
                wrapsLines: wrapsLines
            )
            .equatable()
        } else {
            // A block seen before (this view or a recycled one) is highlighted on its first frame.
            let display = HighlightedCodeCache.prepareDisplay(
                code: code, language: language, isDark: palette.isDark,
                deferHighlighting: deferHighlighting, local: localHighlight
            )
            let shown = display.shown
            #if DEBUG
            let _ = shown.map { _ in RenderProbe.hit(RenderProbe.highlightedCodeShown, scope: probeScope) }
            #endif
            codeText(shown)
                .task(id: shown == nil ? display.key : nil) {
                    guard let cacheKey = display.key, shown == nil else { return }
                    let rawCode = code
                    let rawLang = language
                    let dark = palette.isDark
                    // Tokenizing and attributing both run off the main actor; the result is shared
                    // when it fits the cache and held by this view either way.
                    let result = await OffMainWork.run(priority: .utility) {
                        HighlightedCodeCache.highlight(code: rawCode, key: cacheKey) {
                            HCSyntaxHighlighter.highlight(rawCode, language: rawLang, isDark: dark)
                        }
                    }
                    guard !Task.isCancelled else { return }
                    localHighlight = result
                }
        }
    }
}

extension HCHighlightedCodeText {
    @ViewBuilder
    fileprivate func codeText(_ shown: AttributedString?) -> some View {
        #if canImport(UIKit)
        if nativeProseRow, !HCNativeProseKillSwitch.isDisabled {
            // Drawn natively like the prose around it; copy and "自由选择文本" replace in-place selection.
            let font = palette.codeUIFont(dynamicTypeSize: dynamicTypeSize)
            HCNativeAttributedText(
                text: HCNativeCode.text(shown, code: code, font: font, color: UIColor(palette.textPrimary)),
                key: HCNativeCode.key(code: code, highlighted: shown != nil, font: font),
                wraps: wrapsLines ?? palette.wrapsCodeLines
            )
        } else {
            swiftUICodeText(shown)
        }
        #else
        swiftUICodeText(shown)
        #endif
    }

    private func swiftUICodeText(_ shown: AttributedString?) -> some View {
        Text(shown ?? AttributedString(code))
            .font(palette.codeFont)
            .foregroundStyle(palette.textPrimary)
            .modifier(HCCodeTextSelection(enabled: selectable))
    }
}

/// A diff or patch: one Text per run of same-kind lines instead of one Text + shape per line
/// (RFC-0003 P0-5), so a 400-line patch is a handful of views, not 800.
public struct HCDiffCodeText: View, Equatable {
    @Environment(\.hcPalette) private var palette
    public let code: String

    public init(code: String) {
        self.code = code
    }

    public nonisolated static func == (lhs: HCDiffCodeText, rhs: HCDiffCodeText) -> Bool { lhs.code == rhs.code }

    public static func isDiff(_ language: String) -> Bool {
        let lower = language.trimmingCharacters(in: .whitespaces).lowercased()
        return lower == "diff" || lower == "patch"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: HCCodeBlockMetrics.diffRunSpacing) {
            ForEach(HCDiffRun.runs(in: code)) { run in
                runRow(run)
            }
        }
        .textSelection(.enabled)
    }

    private func runRow(_ run: HCDiffRun) -> some View {
        let fg: Color = switch run.kind {
        case .added: palette.success
        case .removed: palette.danger
        case .hunk: palette.accent
        case .context: palette.textPrimary
        }
        let bg: Color = switch run.kind {
        case .added: palette.success.opacity(palette.isDark ? 0.16 : 0.12)
        case .removed: palette.danger.opacity(palette.isDark ? 0.16 : 0.12)
        case .hunk: palette.accentSoft
        case .context: .clear
        }
        return Text(run.text)
            .font(palette.codeFont)
            .foregroundStyle(fg)
            .lineSpacing(2)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(bg))
    }
}

/// "展开全部 N 行" under a collapsed block's fade, "收起" under an expanded one (`compact`: the
/// "收起" in an expanded block's header bar).
public struct HCCodeFoldButton: View {
    @Environment(\.hcPalette) private var palette
    public let totalLines: Int
    public let isExpanded: Bool
    public var compact = false
    public let toggle: () -> Void

    public var body: some View {
        Button {
            HCHaptics.light()
            toggle()
        } label: {
            HStack(spacing: 4) {
                Text(isExpanded ? "收起" : "展开全部 \(totalLines) 行")
                    .font(compact ? .caption2.weight(.medium) : .caption.weight(.semibold))
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .hcScaledFont(size: 10, weight: .bold)
            }
            .padding(.horizontal, compact ? 8 : HCCodeBlockMetrics.padding)
            .frame(maxWidth: compact ? nil : .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .tint(compact ? palette.textSecondary : palette.accent)
        .accessibilityLabel(Self.accessibilityLabel(totalLines: totalLines, isExpanded: isExpanded))
    }

    public nonisolated static func accessibilityLabel(totalLines: Int, isExpanded: Bool) -> String {
        isExpanded ? "收起代码块" : "展开全部 \(totalLines) 行代码"
    }
}

/// VoiceOver label of one line chunk of a chunked code block.
public enum HCCodeChunkAccessibility {
    public nonisolated static func label(language: String, index: Int, count: Int) -> String {
        let name = language.trimmingCharacters(in: .whitespaces).isEmpty ? "代码块" : "\(language) 代码块"
        return "\(name)第 \(index + 1)/\(count) 段"
    }
}

private struct HCCodeTextSelection: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled { content.textSelection(.enabled) } else { content }
    }
}

/// The fade over the last lines of a collapsed block.
public struct HCCodeFade: View {
    @Environment(\.hcPalette) private var palette

    public var body: some View {
        LinearGradient(colors: [palette.codeBackground.opacity(0), palette.codeBackground], startPoint: .top, endPoint: .bottom)
            .frame(height: HCCodeBlockMetrics.fadeHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The block's background and hairline border, drawn per chunk: rounded and closed only at the
/// block's real top and bottom, open where a chunk meets the next one, so stacked chunks read as
/// one block.
public struct HCCodeBlockBackground: View {
    @Environment(\.hcPalette) private var palette
    public let isTop: Bool
    public let isBottom: Bool

    public init(isTop: Bool, isBottom: Bool) {
        self.isTop = isTop
        self.isBottom = isBottom
    }

    public var body: some View {
        let radius = HCCodeBlockMetrics.cornerRadius(palette)
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isTop ? radius : 0, bottomLeadingRadius: isBottom ? radius : 0,
            bottomTrailingRadius: isBottom ? radius : 0, topTrailingRadius: isTop ? radius : 0, style: .continuous
        )
        let border = palette.border.opacity(palette.borderOpacity)
        // A continuing chunk reaches one point up over the chunk above, fill and sides alike: its
        // opaque fill hides any rounding seam between the rows, and its own side lines run on
        // where it covers the side lines above (a fill reaching up alone cut a 1 pt gap in them).
        ZStack {
            shape.fill(palette.codeBackground)
            // The same shape stroked past the open edges and clipped there: sides and corners
            // match a whole block's exactly, and no line is drawn where chunks meet.
            shape.strokeBorder(border, lineWidth: HCCodeBlockMetrics.borderLineWidth)
                .padding(.top, isTop ? 0 : -2)
                .padding(.bottom, isBottom ? 0 : -2)
                .clipped()
        }
        .padding(.top, isTop ? 0 : -HCCodeBlockMetrics.seamOverlap)
    }
}
