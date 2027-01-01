import CoreGraphics
import Foundation

/// Pure-value geometry, progressive blur, threshold, and release-outcome model for interactive
/// sidebar swipe-to-collapse and leading-edge swipe-to-expand gestures (zero SwiftUI/UIKit imports).
public struct HCSidebarInteractiveDragPolicy: Equatable, Hashable, Sendable {
    public static let defaultMinWidth: CGFloat = 220
    public static let defaultMaxWidth: CGFloat = 340
    public static let defaultCollapseThreshold: CGFloat = 180
    public static let defaultSidebarWidth: CGFloat = 280
    public static let defaultRailWidth: CGFloat = 56
    public static let defaultFlingVelocityThreshold: CGFloat = 450
    public static let defaultMaxBlurRadius: CGFloat = 5
    public static let defaultArmedScrimAlpha: CGFloat = 0.28
    public static let horizontalDominanceRatio: CGFloat = 1.5
    public static let dividerGrabHalfWidth: CGFloat = 8
    public static let edgeOpenExtraHitWidth: CGFloat = 12
    public static let bareEdgeOpenHitWidth: CGFloat = 28

    public let minWidth: CGFloat
    public let maxWidth: CGFloat
    public let collapseThreshold: CGFloat
    public let defaultWidth: CGFloat
    public let railWidth: CGFloat
    public let flingVelocityThreshold: CGFloat
    public let maxBlurRadius: CGFloat
    public let armedScrimAlpha: CGFloat

    public enum Outcome: Equatable, Hashable, Sendable {
        case collapse(landingLine: CGFloat)
        case resize(width: CGFloat)
    }

    public struct DragSample: Equatable, Hashable, Sendable {
        public let line: CGFloat
        public let blurRadius: CGFloat
        public let collapseArmed: Bool
        public let scrimAlpha: CGFloat

        public init(
            line: CGFloat,
            blurRadius: CGFloat,
            collapseArmed: Bool,
            scrimAlpha: CGFloat
        ) {
            self.line = line
            self.blurRadius = blurRadius
            self.collapseArmed = collapseArmed
            self.scrimAlpha = scrimAlpha
        }
    }

    public init(
        minWidth: CGFloat = defaultMinWidth,
        maxWidth: CGFloat = defaultMaxWidth,
        collapseThreshold: CGFloat = defaultCollapseThreshold,
        defaultWidth: CGFloat = defaultSidebarWidth,
        railWidth: CGFloat = defaultRailWidth,
        flingVelocityThreshold: CGFloat = defaultFlingVelocityThreshold,
        maxBlurRadius: CGFloat = defaultMaxBlurRadius,
        armedScrimAlpha: CGFloat = defaultArmedScrimAlpha
    ) {
        let safeRail = railWidth.isFinite ? max(0, railWidth) : Self.defaultRailWidth
        let safeMin = minWidth.isFinite ? max(safeRail, minWidth) : max(safeRail, Self.defaultMinWidth)
        let safeMax = maxWidth.isFinite ? max(safeMin, maxWidth) : max(safeMin, Self.defaultMaxWidth)
        let safeDefaultRaw = defaultWidth.isFinite ? defaultWidth : Self.defaultSidebarWidth
        let safeDefault = min(safeMax, max(safeMin, safeDefaultRaw))
        let safeThresholdRaw = collapseThreshold.isFinite ? collapseThreshold : Self.defaultCollapseThreshold
        let safeThreshold = min(safeMin, max(safeRail, safeThresholdRaw))
        let safeFling = flingVelocityThreshold.isFinite ? max(1, abs(flingVelocityThreshold)) : Self.defaultFlingVelocityThreshold
        let safeBlur = maxBlurRadius.isFinite ? max(0, maxBlurRadius) : Self.defaultMaxBlurRadius
        let safeScrim = armedScrimAlpha.isFinite ? min(max(0, armedScrimAlpha), 1) : Self.defaultArmedScrimAlpha

        self.railWidth = safeRail
        self.minWidth = safeMin
        self.maxWidth = safeMax
        self.defaultWidth = safeDefault
        self.collapseThreshold = safeThreshold
        self.flingVelocityThreshold = safeFling
        self.maxBlurRadius = safeBlur
        self.armedScrimAlpha = safeScrim
    }

    /// Resolves a container-bounded policy that preserves at least `minDetailWidth` for the detail column.
    public static func forContainer(
        width containerWidth: CGFloat,
        minDetailWidth: CGFloat = 400,
        minWidth: CGFloat = defaultMinWidth,
        maxWidth: CGFloat = defaultMaxWidth,
        defaultWidth: CGFloat = defaultSidebarWidth,
        railWidth: CGFloat = defaultRailWidth
    ) -> Self {
        let safeMinDetail = minDetailWidth.isFinite ? max(0, minDetailWidth) : 400
        let boundedMax: CGFloat
        if containerWidth.isFinite, containerWidth > 0 {
            boundedMax = max(minWidth, min(maxWidth, containerWidth - safeMinDetail))
        } else {
            boundedMax = maxWidth
        }
        return Self(
            minWidth: minWidth,
            maxWidth: boundedMax,
            collapseThreshold: defaultCollapseThreshold,
            defaultWidth: defaultWidth,
            railWidth: railWidth
        )
    }

    /// Clamps and rounds a settled open sidebar width into `minWidth...maxWidth`.
    public func clampedWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return defaultWidth }
        return min(maxWidth, max(minWidth, width.rounded()))
    }

    /// Evaluates one interactive drag frame for `startWidth + dx` (or `railWidth + dx` when opening).
    ///
    /// - `line` is clamped to `railWidth...maxWidth`.
    /// - `collapseArmed` is true when closing and `line < collapseThreshold` (`180pt`), arming
    ///   the dimmed scrim (`scrimAlpha`) and centered `×` affordance; dragging back `>= 180pt` disarms it.
    /// - `blurRadius` smoothly ramps in `0...5pt` proportional to sidebar squeeze (and drops to `0`
    ///   when `reduceTransparency` is enabled).
    public func sample(
        startWidth: CGFloat,
        dx: CGFloat,
        opening: Bool,
        reduceTransparency: Bool = false
    ) -> DragSample {
        let safeStart = startWidth.isFinite ? startWidth : defaultWidth
        let safeDx = dx.isFinite ? dx : 0
        let origin = opening ? railWidth : max(railWidth, safeStart)
        let upperBound = opening ? maxWidth : max(maxWidth, origin)
        let line = min(upperBound, max(railWidth, origin + safeDx))
        let armed = !opening && line < collapseThreshold
        let scrimAlpha: CGFloat = armed ? armedScrimAlpha : 0

        let blurRadius: CGFloat
        if reduceTransparency || maxBlurRadius <= 0 {
            blurRadius = 0
        } else if opening {
            let openSpan = max(defaultWidth - railWidth, 1)
            if line <= railWidth || line >= defaultWidth {
                blurRadius = 0
            } else {
                let remaining = (defaultWidth - line) / openSpan
                blurRadius = min(max(remaining, 0), 1) * maxBlurRadius
            }
        } else {
            let referenceWidth = max(origin, minWidth)
            if line >= referenceWidth {
                blurRadius = 0
            } else {
                let squeezeSpan = max(referenceWidth - railWidth, 1)
                let compression = (referenceWidth - line) / squeezeSpan
                blurRadius = min(max(compression, 0), 1) * maxBlurRadius
            }
        }

        return DragSample(
            line: line,
            blurRadius: blurRadius,
            collapseArmed: armed,
            scrimAlpha: scrimAlpha
        )
    }

    /// Resolves the settled outcome when the drag ends at `line` with horizontal `velocity` (pt/s).
    ///
    /// - Closing (`opening == false`): a fast leftward fling (`velocity < -450`) or releasing below
    ///   `collapseThreshold` (`< 180pt`) collapses to `.collapse(landingLine: 56)`.
    /// - Opening (`opening == true`): a fast rightward fling (`velocity > 450`) or pulling past the
    ///   midpoint between `railWidth` and `defaultWidth` expands to `.resize(width:)`; otherwise
    ///   snaps back to `.collapse(landingLine: 56)`.
    public func outcome(
        line: CGFloat,
        velocity: CGFloat,
        opening: Bool,
        beside: Bool = true
    ) -> Outcome {
        let safeLine = line.isFinite ? min(maxWidth, max(railWidth, line)) : (opening ? railWidth : defaultWidth)
        let safeVelocity = velocity.isFinite ? velocity : 0

        if opening {
            let opens: Bool
            if abs(safeVelocity) > flingVelocityThreshold {
                opens = safeVelocity > 0
            } else {
                opens = safeLine > (railWidth + defaultWidth) / 2
            }
            if opens {
                return .resize(width: clampedWidth(max(safeLine, defaultWidth)))
            }
            return .collapse(landingLine: railWidth)
        }

        if !beside {
            let shows = abs(safeVelocity) > flingVelocityThreshold
                ? safeVelocity > 0
                : safeLine >= collapseThreshold
            return shows ? .resize(width: clampedWidth(safeLine)) : .collapse(landingLine: railWidth)
        }

        if safeVelocity < -flingVelocityThreshold || safeLine < collapseThreshold {
            return .collapse(landingLine: railWidth)
        }
        return .resize(width: clampedWidth(safeLine))
    }

    /// Requires strictly horizontal dominance (`|dx| > |dy| * 1.5`) so vertical list scrolling never
    /// competes with sidebar swipe gestures.
    public static func isHorizontalDominant(
        dx: CGFloat,
        dy: CGFloat,
        ratio: CGFloat = horizontalDominanceRatio
    ) -> Bool {
        guard dx.isFinite, dy.isFinite, ratio.isFinite, ratio > 0, abs(dx) > 0 else {
            return false
        }
        return abs(dx) > abs(dy) * ratio
    }

    /// Early touch gate (`gestureRecognizer(_:shouldReceive:)`) for closing/resizing an expanded sidebar.
    /// Rejects detail-column touches, swipeable list rows, and nested horizontal scroll containers up front
    /// so vertical scrolling and row `.swipeActions` never incur gesture-failure lag.
    public func shouldReceiveCloseTouch(
        startX: CGFloat,
        currentSidebarWidth: CGFloat,
        isOverSwipeableRow: Bool,
        isInsideHorizontalScrollContainer: Bool = false
    ) -> Bool {
        guard startX.isFinite,
              currentSidebarWidth.isFinite,
              currentSidebarWidth > 0,
              !isOverSwipeableRow,
              !isInsideHorizontalScrollContainer else {
            return false
        }
        return startX >= 0 && startX <= currentSidebarWidth + Self.dividerGrabHalfWidth
    }

    /// Early touch gate (`gestureRecognizer(_:shouldReceive:)`) for expanding a collapsed sidebar.
    /// Rejects touches outside the tightened leading edge/rail zone, when the detail stack can pop back,
    /// or inside nested horizontal scroll containers (code blocks, tables, carousels).
    public func shouldReceiveOpenTouch(
        startX: CGFloat,
        hasLeadingRail: Bool,
        canGoBack: Bool,
        isInsideHorizontalScrollContainer: Bool = false
    ) -> Bool {
        guard !canGoBack,
              !isInsideHorizontalScrollContainer,
              startX.isFinite,
              startX >= 0 else {
            return false
        }
        let edgeHitLimit = hasLeadingRail
            ? (railWidth + Self.edgeOpenExtraHitWidth)
            : Self.bareEdgeOpenHitWidth
        return startX <= edgeHitLimit
    }

    /// Arbitrates whether a pan gesture may begin collapsing/resizing an expanded sidebar.
    ///
    /// - Swipeable list rows (`isOverSwipeableRow`) and nested horizontal scroll containers always win
    ///   first so `.swipeActions` and horizontal scrolling are never hijacked.
    /// - Along the narrowed divider seam (`±dividerGrabHalfWidth` around `currentSidebarWidth`),
    ///   horizontal drags begin for leftward collapse/shrink (and rightward widen in `beside` mode).
    /// - Inside non-row sidebar chrome, only leftward drags begin collapse.
    public func shouldBeginCloseDrag(
        startX: CGFloat,
        currentSidebarWidth: CGFloat,
        vx: CGFloat,
        vy: CGFloat,
        beside: Bool,
        isOverSwipeableRow: Bool = false,
        isInsideHorizontalScrollContainer: Bool = false
    ) -> Bool {
        guard shouldReceiveCloseTouch(
            startX: startX,
            currentSidebarWidth: currentSidebarWidth,
            isOverSwipeableRow: isOverSwipeableRow,
            isInsideHorizontalScrollContainer: isInsideHorizontalScrollContainer
        ),
              Self.isHorizontalDominant(dx: vx, dy: vy) else {
            return false
        }
        if !beside, vx >= 0 {
            return false
        }
        if abs(startX - currentSidebarWidth) <= Self.dividerGrabHalfWidth {
            return true
        }
        guard startX >= 0,
              startX < currentSidebarWidth else {
            return false
        }
        return vx < 0
    }

    /// Arbitrates whether a pan gesture from the leading edge may begin expanding a collapsed sidebar.
    /// Yields completely whenever the detail navigation stack `canGoBack` or the touch starts inside
    /// a nested horizontal scroll container.
    public func shouldBeginOpenDrag(
        startX: CGFloat,
        vx: CGFloat,
        vy: CGFloat,
        hasLeadingRail: Bool,
        canGoBack: Bool,
        isInsideHorizontalScrollContainer: Bool = false
    ) -> Bool {
        guard vx > 0,
              Self.isHorizontalDominant(dx: vx, dy: vy) else {
            return false
        }
        return shouldReceiveOpenTouch(
            startX: startX,
            hasLeadingRail: hasLeadingRail,
            canGoBack: canGoBack,
            isInsideHorizontalScrollContainer: isInsideHorizontalScrollContainer
        )
    }
}
