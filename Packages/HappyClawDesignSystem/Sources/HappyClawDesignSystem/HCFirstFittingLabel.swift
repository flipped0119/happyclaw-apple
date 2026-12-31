import SwiftUI

/// Single-pass horizontal fitting layout that caches each candidate's ideal one-line width once
/// in `Layout.Cache` and renders the first candidate that fits within the proposed width.
///
/// Falls back to the last (shortest) candidate when none fits, letting `.truncationMode(.tail)`
/// truncate only the shortest label instead of clipping a long full name mid-word.
public struct HCFirstFittingLayout: Layout {
    public struct Cache {
        var idealSizes: [CGSize] = []
    }

    public init() {}

    public func makeCache(subviews: Subviews) -> Cache {
        Cache(idealSizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        // SwiftUI invokes `updateCache` when subview content or environment (e.g. model name or
        // Dynamic Type) changes, even when the candidate count stays 2; always refresh ideal sizes.
        cache.idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        if cache.idealSizes.count != subviews.count {
            cache.idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        }
        let chosenIndex = selectedIndex(for: proposal.width, idealSizes: cache.idealSizes)
        let ideal = cache.idealSizes[chosenIndex]
        if let maxWidth = proposal.width, maxWidth.isFinite, ideal.width > maxWidth {
            let constrained = subviews[chosenIndex].sizeThatFits(
                ProposedViewSize(width: max(0, maxWidth), height: proposal.height)
            )
            return CGSize(width: min(maxWidth, constrained.width), height: constrained.height)
        }
        return ideal
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        guard !subviews.isEmpty else { return }
        if cache.idealSizes.count != subviews.count {
            cache.idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        }
        let chosenIndex = selectedIndex(for: bounds.width, idealSizes: cache.idealSizes)
        for index in subviews.indices {
            if index == chosenIndex {
                let targetWidth = min(bounds.width, cache.idealSizes[index].width)
                let height = cache.idealSizes[index].height
                let y = bounds.midY - height / 2
                subviews[index].place(
                    at: CGPoint(x: bounds.minX, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: max(0, targetWidth), height: height)
                )
            } else {
                // Collapse unselected candidates out of visual bounds with zero size.
                subviews[index].place(
                    at: CGPoint(x: bounds.minX, y: bounds.minY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: 0, height: 0)
                )
            }
        }
    }

    /// Pure selection rule exposed for deterministic unit testing.
    public static func selectIndex(availableWidth: CGFloat?, idealWidths: [CGFloat]) -> Int {
        guard !idealWidths.isEmpty else { return 0 }
        guard let availableWidth, availableWidth.isFinite else { return 0 }
        for (index, width) in idealWidths.enumerated() where width <= availableWidth + 0.5 {
            return index
        }
        return idealWidths.count - 1
    }

    private func selectedIndex(for width: CGFloat?, idealSizes: [CGSize]) -> Int {
        Self.selectIndex(availableWidth: width, idealWidths: idealSizes.map(\.width))
    }
}

/// Adaptive single-line label that displays `fullText` whenever horizontal space permits,
/// automatically switches to `compactText` on narrow screens without mid-word truncation,
/// and always announces `fullText` to VoiceOver.
public struct HCFirstFittingLabel: View {
    public let fullText: String
    public let compactText: String?
    public let font: Font
    public let color: Color

    public init(
        fullText: String,
        compactText: String?,
        font: Font,
        color: Color
    ) {
        self.fullText = fullText
        self.compactText = compactText
        self.font = font
        self.color = color
    }

    private var hasDistinctCompactCandidate: Bool {
        guard let compactText, !compactText.isEmpty else { return false }
        return compactText != fullText && compactText.count < fullText.count
    }

    public var body: some View {
        Group {
            if hasDistinctCompactCandidate, let compactText {
                HCFirstFittingLayout {
                    Text(fullText)
                        .font(font)
                        .foregroundStyle(color)
                        .lineLimit(1)
                    Text(compactText)
                        .font(font)
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            } else {
                Text(fullText)
                    .font(font)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(fullText)
    }
}
