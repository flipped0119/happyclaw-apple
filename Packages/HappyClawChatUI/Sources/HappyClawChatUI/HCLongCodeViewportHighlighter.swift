import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawSession
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// One bounded slice of a >64 KiB unchunked code block, sized to stay well below
/// `HCSyntaxHighlighter.maxHighlightBytes` so every slice gets full syntax highlighting
/// on demand without giant `CALayer` backing stores or full-file main-thread regex scans.
public struct HCLongCodeSlice: Identifiable, Equatable, Sendable {
    public let id: Int
    public let startLine: Int
    public let lineCount: Int
    public let text: String
    public let utf8ByteCount: Int
    /// Exact line separator (`"\n"`, `"\r\n"`, or `""`) that separated this slice from the next slice
    /// in the original source so `HCLongCodeSlicePlan.reconstruct` is byte-for-byte lossless.
    public let trailingSeparator: String

    public var endedWithNewline: Bool { !trailingSeparator.isEmpty }

    public init(
        id: Int,
        startLine: Int,
        lineCount: Int,
        text: String,
        utf8ByteCount: Int,
        trailingSeparator: String
    ) {
        self.id = id
        self.startLine = startLine
        self.lineCount = lineCount
        self.text = text
        self.utf8ByteCount = utf8ByteCount
        self.trailingSeparator = trailingSeparator
    }
}

/// Pure slicing and per-slice syntax highlighting planner for unchunked code blocks larger than
/// 64 KiB (modeled after Alma `LongCode`).
public enum HCLongCodeSlicePlan {
    /// Byte threshold above which unchunked code switches to bounded viewport-sliced highlighting.
    public nonisolated static let thresholdBytes = HCSyntaxHighlighter.maxHighlightBytes
    /// Maximum lines per viewport slice (keeps per-slice `CALayer` height small and predictable).
    public nonisolated static let defaultLinesPerSlice = 80
    /// Hard byte cap per slice (well below 64 KiB so every slice tokenizes quickly off-main).
    public nonisolated static let maxSliceBytes = 16_384

    /// Bounded cache so SwiftUI body re-evaluations never re-slice unchanged >64 KiB blocks.
    private final class SliceCacheBox: NSObject {
        let code: String
        let slices: [HCLongCodeSlice]
        init(code: String, slices: [HCLongCodeSlice]) {
            self.code = code
            self.slices = slices
        }
    }

    private nonisolated(unsafe) static let sliceCache: NSCache<NSString, SliceCacheBox> = {
        let cache = NSCache<NSString, SliceCacheBox>()
        cache.countLimit = 16
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    public nonisolated static func cachedSlices(for code: String) -> [HCLongCodeSlice] {
        let key = HighlightedCodeCache.key(code: code, language: "slice", isDark: false) as NSString
        if let hit = sliceCache.object(forKey: key), hit.code == code {
            return hit.slices
        }
        let built = slices(for: code)
        sliceCache.setObject(SliceCacheBox(code: code, slices: built), forKey: key, cost: code.utf8.count)
        return built
    }

    public nonisolated static func clearSliceCache() {
        sliceCache.removeAllObjects()
    }

    public nonisolated static func shouldSlice(
        _ code: String,
        thresholdBytes: Int = Self.thresholdBytes
    ) -> Bool {
        code.utf8.count > thresholdBytes
    }

    private struct LineEntry {
        let content: Substring
        let separatorAfter: String
    }

    /// Splits `code` into bounded slices of at most `linesPerSlice` lines and `maxSliceBytes` UTF-8
    /// bytes each. Preserves exact UTF-8 bytes including mixed LF/CRLF line endings, blank lines,
    /// single-line minified blobs, and pathological oversized Unicode grapheme clusters.
    public nonisolated static func slices(
        for code: String,
        linesPerSlice: Int = Self.defaultLinesPerSlice,
        maxSliceBytes: Int = Self.maxSliceBytes
    ) -> [HCLongCodeSlice] {
        guard !code.isEmpty else { return [] }
        let lineCap = max(1, linesPerSlice)
        let byteCap = max(64, min(maxSliceBytes, HCSyntaxHighlighter.maxHighlightBytes))

        var out: [HCLongCodeSlice] = []
        var currentLines: [LineEntry] = []
        var currentBytes = 0
        var currentStartLine = 1
        var lineNumber = 1

        var lineStart = code.startIndex
        var cursor = code.startIndex
        while cursor < code.endIndex {
            let ch = code[cursor]
            if ch == "\n" || ch == "\r\n" {
                let separator = ch == "\r\n" ? "\r\n" : "\n"
                let line = code[lineStart..<cursor]
                appendLine(
                    line,
                    separatorAfter: separator,
                    lineNumber: lineNumber,
                    lineCap: lineCap,
                    byteCap: byteCap,
                    currentLines: &currentLines,
                    currentBytes: &currentBytes,
                    currentStartLine: &currentStartLine,
                    out: &out
                )
                lineNumber += 1
                cursor = code.index(after: cursor)
                lineStart = cursor
            } else {
                cursor = code.index(after: cursor)
            }
        }
        // Final line (also preserves a trailing empty line after a final `\n` or `\r\n`).
        let trailingLine = code[lineStart..<code.endIndex]
        if lineStart < code.endIndex || !out.isEmpty || !currentLines.isEmpty {
            appendLine(
                trailingLine,
                separatorAfter: "",
                lineNumber: lineNumber,
                lineCap: lineCap,
                byteCap: byteCap,
                currentLines: &currentLines,
                currentBytes: &currentBytes,
                currentStartLine: &currentStartLine,
                out: &out
            )
        }
        flushSlice(
            currentLines: &currentLines,
            currentBytes: &currentBytes,
            currentStartLine: currentStartLine,
            out: &out
        )
        return out
    }

    private nonisolated static func flushSlice(
        currentLines: inout [LineEntry],
        currentBytes: inout Int,
        currentStartLine: Int,
        out: inout [HCLongCodeSlice]
    ) {
        guard !currentLines.isEmpty else { return }
        var joined = ""
        joined.reserveCapacity(currentBytes)
        for (idx, entry) in currentLines.enumerated() {
            joined.append(contentsOf: entry.content)
            if idx + 1 < currentLines.count {
                joined.append(entry.separatorAfter)
            }
        }
        let trailingSeparator = currentLines.last?.separatorAfter ?? ""
        out.append(HCLongCodeSlice(
            id: out.count,
            startLine: currentStartLine,
            lineCount: currentLines.count,
            text: joined,
            utf8ByteCount: joined.utf8.count,
            trailingSeparator: trailingSeparator
        ))
        currentLines.removeAll(keepingCapacity: true)
        currentBytes = 0
    }

    /// Reconstructs the exact original string (byte-for-byte including LF/CRLF) from slices.
    public nonisolated static func reconstruct(_ slices: [HCLongCodeSlice]) -> String {
        var result = ""
        result.reserveCapacity(slices.reduce(0) { $0 + $1.utf8ByteCount + $1.trailingSeparator.utf8.count })
        for (idx, slice) in slices.enumerated() {
            result.append(slice.text)
            if idx + 1 < slices.count {
                result.append(slice.trailingSeparator)
            }
        }
        return result
    }

    /// Highlights a single bounded slice using the shared `HighlightedCodeCache` and offline
    /// `HCSyntaxHighlighter`. Safe to execute off the main actor.
    public nonisolated static func highlightSlice(
        _ slice: HCLongCodeSlice,
        language: String,
        isDark: Bool
    ) -> HighlightedCode {
        let key = HighlightedCodeCache.key(code: slice.text, language: language, isDark: isDark)
        return HighlightedCodeCache.highlight(code: slice.text, key: key) {
            HCSyntaxHighlighter.highlight(slice.text, language: language, isDark: isDark)
        }
    }

    private nonisolated static func appendLine(
        _ line: Substring,
        separatorAfter: String,
        lineNumber: Int,
        lineCap: Int,
        byteCap: Int,
        currentLines: inout [LineEntry],
        currentBytes: inout Int,
        currentStartLine: inout Int,
        out: inout [HCLongCodeSlice]
    ) {
        let lineBytes = line.utf8.count
        if lineBytes > byteCap {
            // Single oversized line (e.g. minified bundle): flush pending lines, then split safely
            // along Swift Character boundaries (falling back to Unicode scalar boundaries for
            // pathological oversized single grapheme clusters) so no slice exceeds `byteCap`.
            if !currentLines.isEmpty {
                flushSlice(
                    currentLines: &currentLines,
                    currentBytes: &currentBytes,
                    currentStartLine: currentStartLine,
                    out: &out
                )
            }
            var segStart = line.startIndex
            var segBytes = 0
            var idx = line.startIndex
            while idx < line.endIndex {
                let nextIdx = line.index(after: idx)
                let charSlice = line[idx..<nextIdx]
                let charBytes = charSlice.utf8.count
                if charBytes > byteCap {
                    if segStart < idx {
                        let piece = String(line[segStart..<idx])
                        out.append(HCLongCodeSlice(
                            id: out.count,
                            startLine: lineNumber,
                            lineCount: 1,
                            text: piece,
                            utf8ByteCount: piece.utf8.count,
                            trailingSeparator: ""
                        ))
                    }
                    let scalars = charSlice.unicodeScalars
                    var scalarSegStart = scalars.startIndex
                    var scalarSegBytes = 0
                    var sIdx = scalars.startIndex
                    while sIdx < scalars.endIndex {
                        let nextSIdx = scalars.index(after: sIdx)
                        let sBytes = String(scalars[sIdx..<nextSIdx]).utf8.count
                        if scalarSegBytes > 0 && scalarSegBytes + sBytes > byteCap {
                            let piece = String(scalars[scalarSegStart..<sIdx])
                            out.append(HCLongCodeSlice(
                                id: out.count,
                                startLine: lineNumber,
                                lineCount: 1,
                                text: piece,
                                utf8ByteCount: piece.utf8.count,
                                trailingSeparator: ""
                            ))
                            scalarSegStart = sIdx
                            scalarSegBytes = 0
                        }
                        scalarSegBytes += sBytes
                        sIdx = nextSIdx
                    }
                    if scalarSegStart < scalars.endIndex {
                        let piece = String(scalars[scalarSegStart..<scalars.endIndex])
                        let isEndOfLine = (nextIdx == line.endIndex)
                        out.append(HCLongCodeSlice(
                            id: out.count,
                            startLine: lineNumber,
                            lineCount: 1,
                            text: piece,
                            utf8ByteCount: piece.utf8.count,
                            trailingSeparator: isEndOfLine ? separatorAfter : ""
                        ))
                    }
                    segStart = nextIdx
                    segBytes = 0
                    idx = nextIdx
                    continue
                }
                if segBytes > 0 && segBytes + charBytes > byteCap {
                    let piece = String(line[segStart..<idx])
                    out.append(HCLongCodeSlice(
                        id: out.count,
                        startLine: lineNumber,
                        lineCount: 1,
                        text: piece,
                        utf8ByteCount: piece.utf8.count,
                        trailingSeparator: ""
                    ))
                    segStart = idx
                    segBytes = 0
                }
                segBytes += charBytes
                idx = nextIdx
            }
            if segStart < line.endIndex {
                let piece = String(line[segStart..<line.endIndex])
                out.append(HCLongCodeSlice(
                    id: out.count,
                    startLine: lineNumber,
                    lineCount: 1,
                    text: piece,
                    utf8ByteCount: piece.utf8.count,
                    trailingSeparator: separatorAfter
                ))
            }
            currentStartLine = lineNumber + 1
            return
        }

        let prevSepBytes = currentLines.last?.separatorAfter.utf8.count ?? 0
        let addedBytes = currentLines.isEmpty ? lineBytes : (prevSepBytes + lineBytes)
        if !currentLines.isEmpty && (currentLines.count >= lineCap || currentBytes + addedBytes > byteCap) {
            flushSlice(
                currentLines: &currentLines,
                currentBytes: &currentBytes,
                currentStartLine: currentStartLine,
                out: &out
            )
        }
        if currentLines.isEmpty {
            currentStartLine = lineNumber
            currentBytes = lineBytes
        } else {
            currentBytes += prevSepBytes + lineBytes
        }
        currentLines.append(LineEntry(content: line, separatorAfter: separatorAfter))
        if currentLines.count >= lineCap && !separatorAfter.isEmpty {
            flushSlice(
                currentLines: &currentLines,
                currentBytes: &currentBytes,
                currentStartLine: currentStartLine,
                out: &out
            )
            currentStartLine = lineNumber + 1
        }
    }
}

/// Viewport-sliced view for >64 KiB unchunked code blocks.
///
/// Uses a `LazyVStack` of bounded `<= 80`-line / `<= 16 KiB` slices so UIKit/SwiftUI never
/// allocates a giant monolithic `CALayer` or runs a full-file syntax scan on the main thread.
/// Each slice highlights lazily off the main actor only while visible and releases its local
/// highlighted state on disappear.
struct HCLongCodeSlicedView: View, Equatable {
    let code: String
    let language: String
    let selectable: Bool
    let wrapsLines: Bool?

    nonisolated static func == (lhs: HCLongCodeSlicedView, rhs: HCLongCodeSlicedView) -> Bool {
        lhs.code == rhs.code
            && lhs.language == rhs.language
            && lhs.selectable == rhs.selectable
            && lhs.wrapsLines == rhs.wrapsLines
    }

    var body: some View {
        let slices = HCLongCodeSlicePlan.cachedSlices(for: code)
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(slices) { slice in
                HCLongCodeSliceRow(
                    slice: slice,
                    language: language,
                    selectable: selectable,
                    wrapsLines: wrapsLines
                )
                .equatable()
            }
        }
    }
}

private struct HCLongCodeSliceRow: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcNativeProseRow) private var nativeProseRow
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let slice: HCLongCodeSlice
    let language: String
    let selectable: Bool
    let wrapsLines: Bool?

    @State private var localHighlight: HighlightedCode?

    nonisolated static func == (lhs: HCLongCodeSliceRow, rhs: HCLongCodeSliceRow) -> Bool {
        lhs.slice == rhs.slice
            && lhs.language == rhs.language
            && lhs.selectable == rhs.selectable
            && lhs.wrapsLines == rhs.wrapsLines
    }

    var body: some View {
        let display = HighlightedCodeCache.prepareDisplay(
            code: slice.text,
            language: language,
            isDark: palette.isDark,
            deferHighlighting: false,
            local: localHighlight
        )
        let shown = display.shown
        sliceText(shown)
            .task(id: shown == nil ? display.key : nil) {
                guard let cacheKey = display.key, shown == nil else { return }
                let rawSlice = slice
                let rawLang = language
                let dark = palette.isDark
                let result = await OffMainWork.run(priority: .utility) {
                    HighlightedCodeCache.highlight(code: rawSlice.text, key: cacheKey) {
                        HCSyntaxHighlighter.highlight(rawSlice.text, language: rawLang, isDark: dark)
                    }
                }
                guard !Task.isCancelled else { return }
                localHighlight = result
            }
            .onDisappear {
                // Drop per-view fallback copy once scrolled off-screen; shared bounded cache keeps hot slices.
                localHighlight = nil
            }
    }

    @ViewBuilder
    private func sliceText(_ shown: AttributedString?) -> some View {
        #if canImport(UIKit)
        if nativeProseRow, !HCNativeProseKillSwitch.isDisabled {
            let font = palette.codeUIFont(dynamicTypeSize: dynamicTypeSize)
            HCNativeAttributedText(
                text: HCNativeCode.text(shown, code: slice.text, font: font, color: UIColor(palette.textPrimary)),
                key: HCNativeCode.key(code: slice.text, highlighted: shown != nil, font: font),
                wraps: wrapsLines ?? palette.wrapsCodeLines
            )
        } else {
            swiftUISliceText(shown)
        }
        #else
        swiftUISliceText(shown)
        #endif
    }

    @ViewBuilder
    private func swiftUISliceText(_ shown: AttributedString?) -> some View {
        if selectable {
            Text(shown ?? AttributedString(slice.text))
                .font(palette.codeFont)
                .foregroundStyle(palette.textPrimary)
                .textSelection(.enabled)
        } else {
            Text(shown ?? AttributedString(slice.text))
                .font(palette.codeFont)
                .foregroundStyle(palette.textPrimary)
        }
    }
}
