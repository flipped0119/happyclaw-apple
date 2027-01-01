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
public enum HCComposerReturnPolicy {
    public enum MacReturnAction: Equatable, Sendable {
        case ignore
        case insertNewline
        case send
    }

    public static func extractSendPayload(oldText: String, newText: String, hasAttachments: Bool) -> String? {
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
    public static func macReturnAction(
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
            return QueuedListSizing(usesScrollView: false, fixedHeight: nil, showFooterHint: false)
        }
        let height: CGFloat = hasExpandedOrEditingItem
            ? 220
            : min(216, max(124, CGFloat(itemCount) * 58))
        return QueuedListSizing(usesScrollView: true, fixedHeight: height, showFooterHint: false)
    }

    /// Target vertical height band (in points) for a resting empty `.card` composer (slim ChatGPT/Alma style).
    public static let emptyCardTargetHeightRange: ClosedRange<CGFloat> = 82 ... 88

    public static func composerLineLimit(
        isKeyboardActive: Bool,
        hasQueuedItems: Bool
    ) -> ClosedRange<Int> {
        if isKeyboardActive && hasQueuedItems {
            return 1 ... 5
        }
        if hasQueuedItems {
            return 1 ... 6
        }
        return 1 ... 8
    }

    /// Minimum height of the text area, insets included. Stays compact (~40pt resting / 44pt editing)
    /// so an empty `.card` composer sits in the ~82–88pt band while growing smoothly on multi-line input.
    public static func composerTextMinHeight(
        isKeyboardActive: Bool,
        hasQueuedItems: Bool
    ) -> CGFloat {
        isKeyboardActive ? 44 : 40
    }

    /// Insets inside the composer text view. They belong to the text view itself rather than to
    /// SwiftUI padding around it, so a tap anywhere in the field lands on the text and places the caret.
    public static let composerTextInsets = (top: CGFloat(11), leading: HCComposerMetrics.contentInset, bottom: CGFloat(9), trailing: HCComposerMetrics.contentInset)

    /// Return on the on-screen keyboard always inserts a newline: the Chinese keyboard shows 发送
    /// in that slot and people hit it mid-thought. Sending is the send button, or ⌘↩ on a hardware keyboard.
    public static let touchReturnKeySends = false

    public static func composerHorizontalPadding(
        isRegularWidth: Bool,
        hasVerticalSideToolbar: Bool
    ) -> CGFloat {
        if isRegularWidth { return 20 }
        return hasVerticalSideToolbar ? 6 : 8
    }

    public static let composerMaxWidth: CGFloat = 920
}

// MARK: - Large Paste (RFC-0003 F4.3)

/// A large paste kept out of the live text view and shown as a removable chip; it is folded
/// back into the message text when the draft is sent. Held in memory only, per session.
public struct HCPastedTextBlock: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String

    public init(id: UUID = UUID(), text: String) {
        self.id = id
        self.text = text
    }

    public var lineCount: Int { text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count }
    public var characterCount: Int { text.count }
    public var statsSummary: String { "\(lineCount) 行 · \(text.count) 字" }
    public var preview: String { HCComposerPastePolicy.preview(text) }
}

public enum HCComposerPastePolicy {
    public static let maxInlineUTF16 = 3000
    public static let maxInlineBytes = 16 * 1024

    /// Pastes above either bound become a chip instead of being inserted into the text view.
    public static func shouldCollapse(_ text: String) -> Bool {
        text.utf16.count > maxInlineUTF16 || text.utf8.count > maxInlineBytes
    }

    /// Message text sent for a draft: typed text first, then each pasted block, blank-line separated.
    public static func merge(text: String, blocks: [String]) -> String {
        ([text] + blocks)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// Keep leading indentation and trailing whitespace intact when returning a paste to the editor.
    public static func expandBlock(_ blockText: String, into currentText: String) -> String {
        if blockText.isEmpty { return currentText }
        if currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return blockText }
        if currentText.hasSuffix("\n\n") { return currentText + blockText }
        if currentText.hasSuffix("\n") { return currentText + "\n" + blockText }
        return currentText + "\n\n" + blockText
    }

    public static func preview(_ text: String, limit: Int = 60) -> String {
        let line = text.split(whereSeparator: \.isNewline)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }
}

// MARK: - Keyboard Frame (RFC-0003 F4.2)

public enum HCKeyboardFramePolicy {
    /// Height below which a docked keyboard frame is only the hardware-keyboard shortcut bar.
    public static let shortcutBarMaxHeight: CGFloat = 120

    /// True only for a software keyboard docked to the bottom edge across the full window width.
    /// The iPad floating keyboard and the hardware shortcut bar do not cover the composer and
    /// must not switch it into its "keyboard up" layout.
    public static func coversComposer(endFrame: CGRect, windowBounds: CGRect) -> Bool {
        let overlap = windowBounds.intersection(endFrame)
        guard !overlap.isNull, overlap.height >= shortcutBarMaxHeight else { return false }
        guard endFrame.width >= windowBounds.width - 1 else { return false }
        // Docked keyboards end at the screen bottom, which is at or below the window's bottom edge
        // (Stage Manager / Slide Over windows can be shorter than the screen).
        return endFrame.maxY >= windowBounds.maxY - 1
    }
}

/// How the composer text view reacts when its binding and its field disagree.
public enum HCComposerIMEPolicy {
    public enum Update: Equatable {
        case keep
        case apply(discardComposition: Bool)
    }

    /// - The field may run ahead of the binding while the IME composes; that is not a change.
    /// - A binding that moved away from the last agreed text was changed outside (send, clear,
    ///   session switch) and wins, even mid-composition: the composition is discarded.
    public static func externalUpdate(
        boundText: String,
        fieldText: String,
        lastSyncedText: String,
        hasMarkedText: Bool
    ) -> Update {
        if boundText == fieldText {
            // An empty binding after a send/clear may still leave a zero-length marked text
            // range on some CJK IMEs; clear composition so subsequent input starts clean.
            if boundText.isEmpty && hasMarkedText && !lastSyncedText.isEmpty {
                return .apply(discardComposition: true)
            }
            return .keep
        }
        guard hasMarkedText else { return .apply(discardComposition: false) }
        return boundText == lastSyncedText ? .keep : .apply(discardComposition: true)
    }
}
