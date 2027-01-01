import Foundation
import HappyClawCore
import SwiftUI

/// Which Markdown blocks of a settled message are drawn as native text (`HCNativeProseView`):
/// runs of paragraphs, headings and list items become one text view each, instead of one SwiftUI
/// `Text` (plus stacks and modifiers) per block. Self-sizing those rows in the chat list was the
/// main-thread cost of scrolling (2026-12-13: median 15 ms per first measurement of a rich row).
public enum HCNativeProse {
    public enum Segment: Equatable {
        /// Consecutive text blocks drawn by one native view.
        case text([MarkdownBlock])
        /// Two or more consecutive image blocks grouped into a compact 2-column gallery.
        case images([MarkdownBlock])
        /// Any other block, drawn by `MarkdownBlockView` as before.
        case block(MarkdownBlock)

        /// Stable within one parse: the first block's id.
        public var id: Int {
            switch self {
            case let .text(blocks), let .images(blocks): blocks.first?.id ?? -1
            case let .block(block): block.id
            }
        }
    }

    /// Whether `block` is plain styled text the native view draws.
    public static func isNativeText(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .heading, .bullet, .numbered: true
        case let .paragraph(_, text): !MarkdownReader.containsInlineMath(text)
        default: false
        }
    }

    /// `blocks` in order, consecutive text blocks merged into `.text` and consecutive images (≥ 2)
    /// grouped into `.images`.
    public static func segments(_ blocks: [MarkdownBlock]) -> [Segment] {
        var result: [Segment] = []
        var textRun: [MarkdownBlock] = []
        var imageRun: [MarkdownBlock] = []

        func flushText() {
            if !textRun.isEmpty { result.append(.text(textRun)); textRun = [] }
        }
        func flushImages() {
            if imageRun.count >= 2 {
                result.append(.images(imageRun))
            } else if let single = imageRun.first {
                result.append(.block(single))
            }
            imageRun = []
        }

        for block in blocks {
            if isNativeText(block) {
                flushImages()
                textRun.append(block)
            } else if case .image = block {
                flushText()
                imageRun.append(block)
            } else {
                flushText()
                flushImages()
                result.append(.block(block))
            }
        }
        flushText()
        flushImages()
        return result
    }

    /// Whether this prose is drawn natively: settled text in chat message rows only
    /// (`hcNativeProseRow`), where the long-press menu's "自由选择文本" replaces in-place
    /// selection. Streaming replies keep their incremental SwiftUI path, exports (share images)
    /// keep SwiftUI rendering, and every other screen keeps `textSelection`.
    public static func isEnabled(isStreaming: Bool, exportMode: Bool, chatRow: Bool) -> Bool {
        #if canImport(UIKit)
        return chatRow && !isStreaming && !exportMode && !HCNativeProseKillSwitch.isDisabled
        #else
        return false
        #endif
    }

    /// Whether streaming chat prose uses native sealed segments + CoreGraphics ink reveal for the
    /// open trailing block instead of rebuilding SwiftUI Markdown views on every tick.
    public static func isStreamingInkEnabled(isStreaming: Bool, exportMode: Bool, chatRow: Bool) -> Bool {
        #if canImport(UIKit)
        return chatRow && isStreaming && !exportMode && !HCNativeProseKillSwitch.isDisabled
        #else
        return false
        #endif
    }
}

/// `--native-prose=off` (A/B checks) or `defaults write <bundle id> HCNativeProse off` brings the
/// SwiftUI `Text` path back.
public enum HCNativeProseKillSwitch {
    public static let isDisabled: Bool = resolve(arguments: ProcessInfo.processInfo.arguments, stored: UserDefaults.standard.string(forKey: "HCNativeProse"))

    public static func resolve(arguments: [String], stored: String?) -> Bool {
        if let raw = arguments.last(where: { $0.hasPrefix("--native-prose=") }) {
            return raw.dropFirst("--native-prose=".count) == "off"
        }
        return stored == "off"
    }
}

extension EnvironmentValues {
    /// Set by chat message rows: their settled text may be drawn natively (`HCNativeProse`).
    @Entry public var hcNativeProseRow = false
}
