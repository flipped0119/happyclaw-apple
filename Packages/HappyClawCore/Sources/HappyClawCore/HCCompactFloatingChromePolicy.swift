import CoreGraphics
import Foundation

/// Semantic tone for the compact top-left context usage ring indicator.
/// Shifts to `.warning` (amber) at ≥80% used and `.critical` (red) at ≥90% used.
public enum CompactContextRingTone: Equatable, Sendable {
    case normal
    case warning
    case critical

    public static let warningUsed: Int = 80
    public static let criticalUsed: Int = 90

    public static func resolve(usedPercent: Int) -> Self {
        if usedPercent >= criticalUsed { return .critical }
        if usedPercent >= warningUsed { return .warning }
        return .normal
    }

    /// Safely clamps an optional floating-point percentage to `0...100` before `Int` conversion,
    /// returning `nil` for `nil`, `NaN`, or infinite values so malformed server payloads never trap.
    public static func clampedPercentage(_ raw: Double?) -> Int? {
        guard let raw, raw.isFinite else { return nil }
        return Int(min(100.0, max(0.0, raw)).rounded())
    }

    /// Clamped 0…1 sweep for the circular progress arc; any positive usage draws a minimal visible arc.
    public static func progress(usedPercent: Int) -> Double {
        let clamped = min(100, max(0, usedPercent))
        guard clamped > 0 else { return 0 }
        return max(0.04, Double(clamped) / 100.0)
    }
}

/// Non-persisted DEBUG launch override for UI tests exercising the preference-off classic chrome
/// without writing to `UserDefaults` or contaminating subsequent launches on the same simulator.
public enum HCCompactFloatingChromeLaunchOverride {
    public static let classicChromeLaunchArgument = "--ui-classic-chat-chrome"

    public static func isPreferenceEnabled(
        storedPreference: Bool,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        #if DEBUG
        if arguments.contains(classicChromeLaunchArgument) {
            return false
        }
        #endif
        return storedPreference
    }
}

/// Pure input snapshot governing whether compact floating corner chrome is eligible on a chat screen
/// and whether the full composer must stay expanded.
///
/// Strictly gated to `horizontalSizeClass == .compact` (iPhone / folded Duo); regular-width screens
/// (iPad, unfolded Duo, macOS) and standalone sheets are never affected.
public struct CompactFloatingChromeInputs: Equatable, Sendable {
    public var preferenceEnabled: Bool
    public var isCompactWidth: Bool
    public var hasActiveSession: Bool
    public var isHostedSheet: Bool
    public var isSearchBarVisible: Bool
    public var hasVerticalSystemToolbar: Bool

    public var isFocused: Bool
    public var hasDraft: Bool
    public var hasAttachments: Bool
    public var hasAutocompleteMenu: Bool
    public var hasBlockingFooterContent: Bool
    public var hasQueuedItems: Bool
    public var hasReplyQuote: Bool
    public var isAttachMenuPresented: Bool
    public var isModalPresented: Bool
    public var isVoiceDictationActive: Bool

    public init(
        preferenceEnabled: Bool,
        isCompactWidth: Bool,
        hasActiveSession: Bool = true,
        isHostedSheet: Bool = false,
        isSearchBarVisible: Bool = false,
        hasVerticalSystemToolbar: Bool = false,
        isFocused: Bool = false,
        hasDraft: Bool = false,
        hasAttachments: Bool = false,
        hasAutocompleteMenu: Bool = false,
        hasBlockingFooterContent: Bool = false,
        hasQueuedItems: Bool = false,
        hasReplyQuote: Bool = false,
        isAttachMenuPresented: Bool = false,
        isModalPresented: Bool = false,
        isVoiceDictationActive: Bool = false
    ) {
        self.preferenceEnabled = preferenceEnabled
        self.isCompactWidth = isCompactWidth
        self.hasActiveSession = hasActiveSession
        self.isHostedSheet = isHostedSheet
        self.isSearchBarVisible = isSearchBarVisible
        self.hasVerticalSystemToolbar = hasVerticalSystemToolbar
        self.isFocused = isFocused
        self.hasDraft = hasDraft
        self.hasAttachments = hasAttachments
        self.hasAutocompleteMenu = hasAutocompleteMenu
        self.hasBlockingFooterContent = hasBlockingFooterContent
        self.hasQueuedItems = hasQueuedItems
        self.hasReplyQuote = hasReplyQuote
        self.isAttachMenuPresented = isAttachMenuPresented
        self.isModalPresented = isModalPresented
        self.isVoiceDictationActive = isVoiceDictationActive
    }

    /// Bottom-right minimalist floating glass cluster (`ChatCompactBottomCluster`) eligibility.
    /// Active on all compact single-screen chat sessions, including folded iPhone Duo outer
    /// displays with a vertical system toolbar (`hasVerticalSystemToolbar == true`), so the
    /// composer collapses cleanly into the 2–3 orb glass bubble at rest (FLP-553).
    public var isBottomFloatingEligible: Bool {
        preferenceEnabled
            && isCompactWidth
            && hasActiveSession
            && !isHostedSheet
            && !isSearchBarVisible
    }

    /// Top-left compact floating chrome (`ChatTopFloatingChromeBar`) eligibility.
    /// Disabled when a vertical system toolbar is present (folded iPhone Duo outer display) so
    /// the top-left capsule never duplicates Duo's system Back / More vertical rail.
    public var isTopChromeEligible: Bool {
        isBottomFloatingEligible && !hasVerticalSystemToolbar
    }

    /// Backward-compatible alias for full (top + bottom) compact floating chrome eligibility.
    public var isEligible: Bool {
        isTopChromeEligible
    }

    /// Any active composition, draft, attachment, reply quote, autocomplete menu, attach sheet,
    /// presented composer modal (model/file/photo/camera/page editor), active voice dictation,
    /// queued follow-up, or blocking approval banner keeps the full composer expanded.
    public var mustStayExpanded: Bool {
        isFocused
            || hasDraft
            || hasAttachments
            || hasAutocompleteMenu
            || hasBlockingFooterContent
            || hasQueuedItems
            || hasReplyQuote
            || isAttachMenuPresented
            || isModalPresented
            || isVoiceDictationActive
    }
}

/// Pure, unit-testable state machine governing compact floating chrome collapse/expand transitions
/// and anti-flicker scroll debouncing.
public struct CompactFloatingChromeState: Equatable, Sendable {
    public enum ComposerMode: Equatable, Sendable {
        case floatingPill
        case expanded
    }

    /// Cumulative user vertical drag distance (pt) required to auto-collapse an empty expanded composer.
    public static let collapseDragThreshold: CGFloat = 24
    /// Grace window (seconds) after an explicit expand tap so keyboard-animation scroll shifts never snap back.
    public static let expandGraceInterval: TimeInterval = 0.35
    public static let initial = CompactFloatingChromeState()

    public var manuallyExpanded: Bool
    public var dragAccumulated: CGFloat
    public var lastExpandedAt: Date

    public init(
        manuallyExpanded: Bool = false,
        dragAccumulated: CGFloat = 0,
        lastExpandedAt: Date = .distantPast
    ) {
        self.manuallyExpanded = manuallyExpanded
        self.dragAccumulated = dragAccumulated
        self.lastExpandedAt = lastExpandedAt
    }

    public func mode(for inputs: CompactFloatingChromeInputs) -> ComposerMode {
        guard inputs.isBottomFloatingEligible else { return .expanded }
        if inputs.mustStayExpanded || manuallyExpanded { return .expanded }
        return .floatingPill
    }

    public func isCollapsed(for inputs: CompactFloatingChromeInputs) -> Bool {
        mode(for: inputs) == .floatingPill
    }

    public mutating func expandManually(now: Date = .now) {
        manuallyExpanded = true
        dragAccumulated = 0
        lastExpandedAt = now
    }

    public mutating func collapseImmediately() {
        manuallyExpanded = false
        dragAccumulated = 0
    }

    public mutating func beginDrag() {
        dragAccumulated = 0
    }

    public mutating func endDrag() {
        dragAccumulated = 0
    }

    /// Records vertical scroll delta during an interactive drag.
    /// Returns `true` when the threshold is crossed and the composer collapses to the floating pill.
    /// Programmatic scroll, bounce (`userDragging == false`), non-empty drafts, or drags inside the
    /// `0.35s` post-expand grace window never collapse the composer.
    @discardableResult
    public mutating func recordDrag(
        delta: CGFloat,
        userDragging: Bool,
        inputs: CompactFloatingChromeInputs,
        now: Date = .now
    ) -> Bool {
        guard userDragging, inputs.isBottomFloatingEligible, manuallyExpanded else { return false }
        guard !inputs.hasDraft,
              !inputs.hasAttachments,
              !inputs.hasAutocompleteMenu,
              !inputs.hasBlockingFooterContent,
              !inputs.hasQueuedItems,
              !inputs.hasReplyQuote,
              !inputs.isAttachMenuPresented,
              !inputs.isModalPresented,
              !inputs.isVoiceDictationActive else {
            return false
        }
        guard now.timeIntervalSince(lastExpandedAt) >= Self.expandGraceInterval else { return false }
        dragAccumulated += abs(delta)
        if dragAccumulated >= Self.collapseDragThreshold {
            manuallyExpanded = false
            dragAccumulated = 0
            return true
        }
        return false
    }

    /// Called when keyboard focus ends or an empty draft settles.
    /// Returns `true` when the composer collapses back to the floating pill.
    @discardableResult
    public mutating func handleFocusOrDraftSettled(
        inputs: CompactFloatingChromeInputs,
        now: Date = .now
    ) -> Bool {
        guard inputs.isBottomFloatingEligible, manuallyExpanded else { return false }
        guard !inputs.mustStayExpanded else { return false }
        guard now.timeIntervalSince(lastExpandedAt) >= Self.expandGraceInterval else { return false }
        manuallyExpanded = false
        dragAccumulated = 0
        return true
    }
}
