import Foundation
import HappyClawCore
import SwiftUI

/// Which Markdown blocks of a settled message are drawn as native text (`HCNativeProseView`):
/// runs of paragraphs, headings and list items become one text view each, instead of one SwiftUI
/// `Text` (plus stacks and modifiers) per block. Self-sizing those rows in the chat list was the
/// main-thread cost of scrolling (2026-12-13: median 15 ms per first measurement of a rich row).
enum HCNativeProse {
    enum Segment: Equatable {
        /// Consecutive text blocks drawn by one native view.
        case text([MarkdownBlock])
        /// Any other block, drawn by `MarkdownBlockView` as before.
        case block(MarkdownBlock)

        /// Stable within one parse: the first block's id.
        var id: Int {
            switch self {
            case let .text(blocks): blocks.first?.id ?? -1
            case let .block(block): block.id
            }
        }
    }

    /// Whether `block` is plain styled text the native view draws.
    static func isNativeText(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .heading, .bullet, .numbered: true
        case let .paragraph(_, text): !MarkdownReader.containsInlineMath(text)
        default: false
        }
    }

    /// `blocks` in order, consecutive text blocks merged into one segment.
    static func segments(_ blocks: [MarkdownBlock]) -> [Segment] {
        var result: [Segment] = []
        var run: [MarkdownBlock] = []
        for block in blocks {
            if isNativeText(block) {
                run.append(block)
            } else {
                if !run.isEmpty { result.append(.text(run)); run = [] }
                result.append(.block(block))
            }
        }
        if !run.isEmpty { result.append(.text(run)) }
        return result
    }

    /// Whether this prose is drawn natively: settled text in chat message rows only
    /// (`hcNativeProseRow`), where the long-press menu's "自由选择文本" replaces in-place
    /// selection. Streaming replies keep their incremental SwiftUI path, exports (share images)
    /// keep SwiftUI rendering, and every other screen keeps `textSelection`.
    static func isEnabled(isStreaming: Bool, exportMode: Bool, chatRow: Bool = true) -> Bool {
        #if canImport(UIKit)
        return chatRow && !isStreaming && !exportMode && !HCNativeProseKillSwitch.isDisabled
        #else
        return false
        #endif
    }
}

/// `--native-prose=off` (A/B checks) or `defaults write <bundle id> HCNativeProse off` brings the
/// SwiftUI `Text` path back.
enum HCNativeProseKillSwitch {
    static let isDisabled: Bool = resolve(arguments: ProcessInfo.processInfo.arguments, stored: UserDefaults.standard.string(forKey: "HCNativeProse"))

    static func resolve(arguments: [String], stored: String?) -> Bool {
        if let raw = arguments.last(where: { $0.hasPrefix("--native-prose=") }) {
            return raw.dropFirst("--native-prose=".count) == "off"
        }
        return stored == "off"
    }
}

extension EnvironmentValues {
    /// Set by chat message rows: their settled text may be drawn natively (`HCNativeProse`).
    @Entry var hcNativeProseRow = false
}
