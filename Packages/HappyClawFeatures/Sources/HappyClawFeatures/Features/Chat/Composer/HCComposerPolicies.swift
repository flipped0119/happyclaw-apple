import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit


/// SwiftUI vertical TextFields insert `"\n"` instead of firing `.onSubmit` even with `.submitLabel(.send)`.
/// Detects a single trailing newline keystroke on non-empty text (while preserving multi-line pastes and
/// mid-text newline edits) so tapping the keyboard's blue Send key actually sends the message.
enum HCComposerReturnPolicy {
    enum MacReturnAction: Equatable, Sendable {
        case ignore
        case insertNewline
        case send
    }

    static func extractSendPayload(oldText: String, newText: String, hasAttachments: Bool) -> String? {
        guard newText.count == oldText.count + 1,
              newText.hasSuffix("\n"),
              newText.dropLast() == oldText[...] else {
            return nil
        }
        let trimmed = oldText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || hasAttachments else { return nil }
        return oldText
    }

    /// Deterministic macOS Return-key decision table:
    /// - Active IME composition (`hasMarkedText`) always yields to AppKit (`.ignore`).
    /// - Shift+Return, Option+Return, or `returnKeySendsMessage == false` explicitly inserts a newline at the caret.
    /// - Plain Return with `returnKeySendsMessage == true` submits when sendable.
    static func macReturnAction(
        returnKeySendsMessage: Bool,
        shiftPressed: Bool,
        optionPressed: Bool,
        hasMarkedText: Bool,
        canSend: Bool,
        isSending: Bool
    ) -> MacReturnAction {
        if hasMarkedText { return .ignore }
        if shiftPressed || optionPressed || !returnKeySendsMessage {
            return .insertNewline
        }
        guard canSend && !isSending else { return .ignore }
        return .send
    }
}

// MARK: - Adaptive Composer & Queued Follow-Ups Layout Policy (Issue #33)

public enum HCComposerLayoutPolicy {
    public struct QueuedListSizing: Equatable, Sendable {
        public let usesScrollView: Bool
        public let fixedHeight: CGFloat?
        public let showFooterHint: Bool

        public init(usesScrollView: Bool, fixedHeight: CGFloat?, showFooterHint: Bool) {
            self.usesScrollView = usesScrollView
            self.fixedHeight = fixedHeight
            self.showFooterHint = showFooterHint
        }
    }

    public static func queuedListSizing(
        itemCount: Int,
        isKeyboardActive: Bool,
        hasExpandedOrEditingItem: Bool
    ) -> QueuedListSizing {
        guard itemCount > 0 else {
            return QueuedListSizing(usesScrollView: false, fixedHeight: nil, showFooterHint: false)
        }
        if isKeyboardActive {
            if itemCount == 1 && !hasExpandedOrEditingItem {
                return QueuedListSizing(usesScrollView: false, fixedHeight: nil, showFooterHint: false)
            }
            let height: CGFloat = hasExpandedOrEditingItem
                ? 136
                : min(128, max(72, CGFloat(itemCount) * 60))
            return QueuedListSizing(usesScrollView: true, fixedHeight: height, showFooterHint: false)
        }
        if itemCount <= 3 && !hasExpandedOrEditingItem {
            return QueuedListSizing(usesScrollView: false, fixedHeight: nil, showFooterHint: true)
        }
        let height: CGFloat = hasExpandedOrEditingItem
            ? 220
            : min(216, max(124, CGFloat(itemCount) * 58))
        return QueuedListSizing(usesScrollView: true, fixedHeight: height, showFooterHint: true)
    }

    public static func composerLineLimit(
        isKeyboardActive: Bool,
        hasQueuedItems: Bool
    ) -> ClosedRange<Int> {
        if isKeyboardActive && hasQueuedItems {
            return 1 ... 4
        }
        if hasQueuedItems {
            return 2 ... 5
        }
        return 2 ... 6
    }

    public static func composerTextMinHeight(
        isKeyboardActive: Bool,
        hasQueuedItems: Bool
    ) -> CGFloat {
        (isKeyboardActive && hasQueuedItems) ? 34 : 44
    }

    public static func composerHorizontalPadding(
        isRegularWidth: Bool,
        hasVerticalSideToolbar: Bool
    ) -> CGFloat {
        if isRegularWidth { return 20 }
        return hasVerticalSideToolbar ? 6 : 8
    }

    public static let composerMaxWidth: CGFloat = 920
}
