import Foundation
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI

/// Offline KaTeX display-math block view (`$$...$$` / `\[...\]`).
///
/// Renders `HCLaTeXMathFormatter` synchronously on frame 1 so there is zero blank flash or vertical
/// jump, then upgrades seamlessly to a high-DPI offline KaTeX bitmap once rendered. Supports
/// light/dark and custom palette ink, Dynamic Type + in-app text size scaling, horizontal scrolling
/// for wide equations, 0.5 pt hairline chrome without shadows, and graceful fallback on syntax errors.
public struct HCLaTeXBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope

    public let latex: String
    public var isStreaming: Bool = false
    public var renderer: HCKaTeXRenderer = .shared

    @State private var localShowRaw = false
    @State private var renderState: (key: RenderTaskKey, outcome: RenderOutcome)?

    public init(latex: String, isStreaming: Bool = false, renderer: HCKaTeXRenderer = .shared) {
        self.latex = latex
        self.isStreaming = isStreaming
        self.renderer = renderer
    }

    private struct RenderTaskKey: Equatable {
        let latex: String
        let fontSize: CGFloat
        let isDark: Bool
        let scale: CGFloat
        let isStreaming: Bool
        let showRaw: Bool
    }

    private enum RenderOutcome {
        case loaded(HCKaTeXRenderedFormula)
        case failed
    }

    private var showRawBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(
            rowUI,
            scope: rowScope,
            part: HCMermaidParser.stableKey(for: latex, prefix: "latex"),
            fallback: $localShowRaw
        )
    }

    private var effectiveRenderScale: CGFloat {
        #if canImport(UIKit)
        max(1.0, displayScale)
        #else
        WebKitKaTeXRenderPage.density
        #endif
    }

    public var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        let stripped = HCLaTeXMathFormatter.stripDelimiters(latex)
        let canFormat = HCLaTeXMathFormatter.canFormat(stripped) && !stripped.isEmpty
        let showRaw = showRawBinding.wrappedValue
        let metrics = HCFormulaMetrics.resolve(
            basePointSize: HCMarkdownProseStyle.Level.body.basePointSize,
            dynamicTypeSize: dynamicTypeSize,
            textSize: palette.textSize,
            isBlock: true
        )
        let scale = effectiveRenderScale
        let taskKey = RenderTaskKey(
            latex: stripped,
            fontSize: metrics.pointSize,
            isDark: palette.isDark,
            scale: scale,
            isStreaming: isStreaming,
            showRaw: showRaw
        )
        let currentOutcome: RenderOutcome? = renderState?.key == taskKey ? renderState?.outcome : nil
        let cachedFormula: HCKaTeXRenderedFormula? = (!canFormat || showRaw || isStreaming)
            ? nil
            : renderer.cachedFormula(
                latex: stripped,
                isDisplay: true,
                fontSize: metrics.pointSize,
                isDark: palette.isDark,
                scale: scale
            )
        let resolvedFormula: HCKaTeXRenderedFormula? = {
            if case let .loaded(formula) = currentOutcome { return formula }
            return cachedFormula
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "function")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text(canFormat ? "公式" : "LaTeX 源码")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                Spacer()
                if canFormat {
                    Button {
                        HCHaptics.selection()
                        showRawBinding.wrappedValue.toggle()
                    } label: {
                        Text(showRaw ? "渲染视图" : "LaTeX 源码")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if showRaw || !canFormat {
                Text(latex)
                    .font(palette.codeFont)
                    .tracking(0)
                    .foregroundStyle(palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let formula = resolvedFormula {
                renderedFormulaContent(formula, metrics: metrics)
            } else {
                fallbackFormattedContent(stripped, metrics: metrics)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.5)
                )
        )
        .task(id: taskKey) {
            guard canFormat, !taskKey.showRaw, !taskKey.isStreaming else { return }
            if let hit = renderer.cachedFormula(
                latex: taskKey.latex,
                isDisplay: true,
                fontSize: taskKey.fontSize,
                isDark: taskKey.isDark,
                scale: taskKey.scale
            ) {
                renderState = (taskKey, .loaded(hit))
                return
            }
            if renderer.cachedFailure(
                latex: taskKey.latex,
                isDisplay: true,
                fontSize: taskKey.fontSize,
                isDark: taskKey.isDark,
                scale: taskKey.scale
            ) != nil {
                renderState = (taskKey, .failed)
                return
            }
            do {
                let formula = try await renderer.render(
                    latex: taskKey.latex,
                    isDisplay: true,
                    fontSize: taskKey.fontSize,
                    isDark: taskKey.isDark,
                    scale: taskKey.scale,
                    cancellable: true
                )
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .loaded(formula))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .failed)
            }
        }
    }

    @ViewBuilder
    private func renderedFormulaContent(_ formula: HCKaTeXRenderedFormula, metrics: HCFormulaMetrics) -> some View {
        let picture = formula.swiftUIImage
            .foregroundStyle(palette.textPrimary)
            .frame(width: formula.logicalSize.width, height: formula.logicalSize.height)
            .padding(.vertical, 4)

        ViewThatFits(in: .horizontal) {
            picture
                .frame(maxWidth: .infinity, minHeight: metrics.minLineHeight, alignment: .center)
            ScrollView(.horizontal) {
                picture
                    .frame(minHeight: metrics.minLineHeight, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .hcExcludedFromSwipeToQuote()
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("公式：\(HCLaTeXMathFormatter.format(latex))")
        .accessibilityAddTraits(.isImage)
        .accessibilityIdentifier("rendered-katex-block")
    }

    @ViewBuilder
    private func fallbackFormattedContent(_ source: String, metrics: HCFormulaMetrics) -> some View {
        ScrollView(.horizontal) {
            Text(HCLaTeXMathFormatter.format(source))
                .font(.system(size: metrics.pointSize, weight: .medium, design: .serif)) // hc-allow-fixed-font: dynamically scaled by DynamicTypeSize and palette.textSize
                .baselineOffset(metrics.baselineOffset)
                .tracking(0)
                .foregroundStyle(palette.textPrimary)
                .frame(minHeight: metrics.minLineHeight, alignment: .leading)
                .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .hcExcludedFromSwipeToQuote()
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }
}

/// Export-mode display-math view: uses the cached KaTeX bitmap when already rendered, else `HCLaTeXMathFormatter`.
struct HCLaTeXExportBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    let latex: String

    var body: some View {
        let metrics = HCFormulaMetrics.resolve(
            basePointSize: HCMarkdownProseStyle.Level.body.basePointSize,
            dynamicTypeSize: dynamicTypeSize,
            textSize: palette.textSize,
            isBlock: true
        )
        let scale: CGFloat = {
            #if canImport(UIKit)
            return max(1.0, displayScale)
            #else
            return WebKitKaTeXRenderPage.density
            #endif
        }()
        if let cached = HCKaTeXRenderer.shared.cachedFormula(
            latex: latex,
            isDisplay: true,
            fontSize: metrics.pointSize,
            isDark: palette.isDark,
            scale: scale
        ) {
            cached.swiftUIImage
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(palette.textPrimary)
                .frame(maxWidth: cached.logicalSize.width, maxHeight: cached.logicalSize.height)
        } else {
            Text(HCLaTeXMathFormatter.format(latex)).hcFont(.body, weight: .regular, design: .serif)
        }
    }
}
