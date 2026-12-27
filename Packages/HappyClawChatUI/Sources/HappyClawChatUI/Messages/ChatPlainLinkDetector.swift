import Foundation
import HappyClawCore

/// Detects plain (unbracketed) web/contact URLs inside prose text without mistaking source-code
/// filenames (`main.swift`, `AppIcon.icon`) or inline code spans for clickable links, and trims
/// trailing CJK punctuation/text swallowed by Foundation's GFM autolink parser while preserving
/// valid Unicode URL paths and query values (e.g. `https://zh.wikipedia.org/wiki/苹果`).
public enum ChatPlainLinkDetector {
    public struct Match: Equatable, Sendable {
        public let range: NSRange
        public let url: URL
    }

    private final class CachedAttributedString: NSObject, Sendable {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private final class LinkedCacheBox: @unchecked Sendable {
        private let cache: NSCache<NSString, CachedAttributedString> = {
            let cache = NSCache<NSString, CachedAttributedString>()
            cache.countLimit = 1_024
            cache.totalCostLimit = 2_000_000
            return cache
        }()
        func get(_ key: String) -> AttributedString? { cache.object(forKey: key as NSString)?.value }
        func set(_ value: AttributedString, forKey key: String, cost: Int) {
            cache.setObject(CachedAttributedString(value), forKey: key as NSString, cost: max(1, cost))
        }
        func removeAll() { cache.removeAllObjects() }
    }

    private static let lock = NSLock()
    private static let detector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )
    private static let linkedCache = LinkedCacheBox()

    public static func clearCache() {
        linkedCache.removeAll()
        ChatMessageMenuMetadataCache.shared.removeAll()
    }

    /// Full-width / CJK sentence punctuation that never belongs inside a bare autolink.
    private static let trailingDelimiters: Set<Character> = [
        "，", "。", "；", "：", "！", "？", "、",
        "（", "）", "【", "】", "「", "」", "『", "』",
        "《", "》", "〈", "〉", "“", "”", "‘", "’", "…",
    ]

    /// Returns safe, explicit links (`http://`, `https://`, `www.`, `mailto:`, `tel:`, `sms:`)
    /// found in `text`, in reading order.
    public static func matches(in text: String) -> [Match] {
        guard !text.isEmpty, mayContainPlainLink(text) else { return [] }
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        lock.lock()
        let rawMatches = detector?.matches(in: text, options: [], range: fullRange) ?? []
        lock.unlock()

        var out: [Match] = []
        out.reserveCapacity(rawMatches.count)
        for result in rawMatches {
            guard let url = result.url,
                  result.range.location != NSNotFound,
                  result.range.length > 0,
                  HCLinkPolicy.action(for: url) != .refuse else { continue }
            let matchedText = ns.substring(with: result.range)
            guard hasExplicitLinkPrefix(matchedText) else { continue }
            out.append(Match(range: result.range, url: url))
        }
        return out
    }

    /// When Foundation's Markdown autolinker swallows trailing CJK punctuation/prose into a bare
    /// URL (producing either a percent-encoded tail or an IDNA `xn--` punycode host), returns the
    /// clean link match(es) to replace it with.
    ///
    /// Preserves:
    /// - Every explicit Markdown link `[label](url)` (including labels sharing the same URL prefix).
    /// - Legitimate Unicode paths/queries such as `https://zh.wikipedia.org/wiki/苹果`.
    public static func repairedAutolinkMatches(segment: String, existingLink: URL) -> [Match]? {
        guard !segment.contains(where: \.isWhitespace),
              hasExplicitLinkPrefix(segment) else { return nil }

        let existingLower = existingLink.absoluteString.lowercased()
        let candidates: [String] = segment.lowercased().hasPrefix("www.")
            ? ["http://" + segment, "https://" + segment]
            : [segment]
        let hasSynthesizedPunycode: Bool = {
            guard let existingHost = existingLink.host?.lowercased(),
                  existingHost.contains("xn--"),
                  !segment.lowercased().contains("xn--"),
                  segment.unicodeScalars.contains(where: { $0.value >= 0x80 }) else { return false }
            // Verify the synthesized punycode host actually comes from `segment`'s leading ASCII domain
            // (so explicit Markdown links like `[https://example.com，详情](https://xn--bcher-kva.example)` are untouched).
            let rawHost = Self.leadingASCIIHostPrefix(in: segment)
            guard let rawHost, !rawHost.isEmpty else { return false }
            let firstLabel = rawHost.split(separator: ".").first.map(String.init) ?? rawHost
            return existingHost.hasPrefix(firstLabel + ".") || existingHost == rawHost
        }()
        let isSynthesizedAutolink = hasSynthesizedPunycode || candidates.contains { raw in
            URL(string: raw)?.absoluteString.lowercased() == existingLower
        }
        guard isSynthesizedAutolink else { return nil }

        // 1. Cut before the first CJK/full-width sentence delimiter if present (handles
        //    `https://zh.wikipedia.org/wiki/苹果，说明`, `https://example.com中文，谢谢`,
        //    and multi-URL CJK runs like `https://a.com，https://b.com`).
        if let delimIdx = segment.firstIndex(where: { trailingDelimiters.contains($0) }) {
            let prefix = String(segment[..<delimIdx])
            let prefixNSLen = (prefix as NSString).length
            let tail = String(segment[delimIdx...])
            var combined: [Match] = []

            if let cleaned = cleanBareDomainPrefix(prefix) {
                combined.append(cleaned)
            } else {
                let prefixCandidate = prefix.lowercased().hasPrefix("www.") ? "http://" + prefix : prefix
                if !prefix.isEmpty, let prefixURL = URL(string: prefixCandidate), HCLinkPolicy.action(for: prefixURL) != .refuse, prefixNSLen > 0 {
                    combined.append(Match(range: NSRange(location: 0, length: prefixNSLen), url: prefixURL))
                } else {
                    combined.append(contentsOf: matches(in: prefix))
                }
            }

            // Continue scanning after the delimiter so later bare URLs in the same CJK run are never dropped.
            if !tail.isEmpty {
                for tailMatch in matches(in: tail) {
                    combined.append(Match(
                        range: NSRange(location: prefixNSLen + tailMatch.range.location, length: tailMatch.range.length),
                        url: tailMatch.url
                    ))
                }
            }
            if !combined.isEmpty {
                return combined
            }
        }

        // 2. Bare domain immediately followed by CJK text without punctuation (e.g. `https://example.com中文`).
        if let cleaned = cleanBareDomainPrefix(segment) {
            return [cleaned]
        }

        return nil
    }

    /// Trims CJK/non-ASCII prose attached directly to an ASCII host with no path/query separator
    /// (e.g. `https://example.com中文` -> `https://example.com`), while leaving valid Unicode paths
    /// and queries (`https://zh.wikipedia.org/wiki/苹果`) untouched.
    public static func cleanBareDomainPrefix(_ raw: String) -> Match? {
        let lower = raw.lowercased()
        let schemeEnd: String.Index
        if lower.hasPrefix("https://") {
            schemeEnd = raw.index(raw.startIndex, offsetBy: 8)
        } else if lower.hasPrefix("http://") {
            schemeEnd = raw.index(raw.startIndex, offsetBy: 7)
        } else if lower.hasPrefix("www.") {
            schemeEnd = raw.startIndex
        } else {
            return nil
        }
        var i = schemeEnd
        while i < raw.endIndex {
            let scalar = raw.unicodeScalars[i]
            if scalar.value < 0x80 {
                let ch = raw[i]
                if ch == "/" || ch == "?" || ch == "#" { return nil }
                i = raw.index(after: i)
            } else {
                break
            }
        }
        guard i > schemeEnd, i < raw.endIndex else { return nil }
        let asciiPrefix = String(raw[..<i])
        let candidate = lower.hasPrefix("www.") ? "http://" + asciiPrefix : asciiPrefix
        guard let url = URL(string: candidate),
              let host = url.host,
              Self.isValidASCIIHost(host),
              HCLinkPolicy.action(for: url) != .refuse else { return nil }
        let nsLen = (asciiPrefix as NSString).length
        guard nsLen > 0, nsLen < (raw as NSString).length else { return nil }
        return Match(range: NSRange(location: 0, length: nsLen), url: url)
    }

    private static func isValidASCIIHost(_ host: String) -> Bool {
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty }), let tld = labels.last else { return false }
        if labels.count == 4, labels.allSatisfy({ UInt8($0) != nil }) {
            return true
        }
        let lowerTLD = tld.lowercased()
        if lowerTLD.hasPrefix("xn--"), lowerTLD.count > 4 {
            return lowerTLD.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
        return tld.count >= 2 && tld.allSatisfy { $0.isASCII && $0.isLetter }
    }

    private static func leadingASCIIHostPrefix(in raw: String) -> String? {
        let lower = raw.lowercased()
        let start: String.Index
        if lower.hasPrefix("https://") {
            start = raw.index(raw.startIndex, offsetBy: 8)
        } else if lower.hasPrefix("http://") {
            start = raw.index(raw.startIndex, offsetBy: 7)
        } else if lower.hasPrefix("www.") {
            start = raw.startIndex
        } else {
            return nil
        }
        var end = start
        while end < raw.endIndex {
            let scalar = raw.unicodeScalars[end]
            guard scalar.value < 0x80 else { break }
            let ch = raw[end]
            if ch == "/" || ch == "?" || ch == "#" || ch == ":" { break }
            end = raw.index(after: end)
        }
        guard end > start else { return nil }
        return String(raw[start..<end]).lowercased()
    }

    /// Cached entry point for Markdown inline text: parses `raw` via `InlineMarkdown` and attaches
    /// safe plain URLs + CJK autolink repairs. Sealed blocks reuse a bounded NSCache.
    public static func linkedInlineMarkdown(_ raw: String, cacheResult: Bool) -> AttributedString {
        guard cacheResult, raw.utf8.count <= 32_000 else {
            let base = InlineMarkdown.attributed(raw, cacheResult: cacheResult) ?? AttributedString(raw)
            return applyingPlainLinks(to: base)
        }
        if let hit = linkedCache.get(raw) {
            return hit
        }
        let base = InlineMarkdown.attributed(raw, cacheResult: true) ?? AttributedString(raw)
        let linked = applyingPlainLinks(to: base)
        linkedCache.set(linked, forKey: raw, cost: raw.utf8.count)
        return linked
    }

    /// Attaches `.link` to plain URLs inside non-code runs of a parsed `AttributedString`, and
    /// trims trailing CJK punctuation/text swallowed into GFM autolinks.
    public static func applyingPlainLinks(to source: AttributedString) -> AttributedString {
        let plain = String(String.UnicodeScalarView(source.unicodeScalars))
        guard mayContainPlainLink(plain) else { return source }

        var result = source
        var clearRanges: [Range<AttributedString.Index>] = []
        var applyLinks: [(Range<AttributedString.Index>, URL)] = []

        for run in result.runs {
            let intent = run.inlinePresentationIntent ?? []
            guard !intent.contains(.code) else { continue }

            let segment = String(String.UnicodeScalarView(result[run.range].unicodeScalars))
            let found: [Match]
            if let existing = run.link {
                guard let repaired = repairedAutolinkMatches(segment: segment, existingLink: existing) else {
                    continue
                }
                clearRanges.append(run.range)
                found = repaired
            } else {
                found = matches(in: segment)
                guard !found.isEmpty else { continue }
            }

            // Use UnicodeScalar offsets so combining marks or emoji never drift against UTF-16 ranges.
            let runScalarStart = run.range.lowerBound
            let scalars = segment.unicodeScalars
            for match in found {
                guard let swiftRange = Range(match.range, in: segment) else { continue }
                let lowerOffset = scalars.distance(from: scalars.startIndex, to: swiftRange.lowerBound)
                let upperOffset = scalars.distance(from: scalars.startIndex, to: swiftRange.upperBound)
                let attrLower = result.unicodeScalars.index(runScalarStart, offsetBy: lowerOffset)
                let attrUpper = result.unicodeScalars.index(runScalarStart, offsetBy: upperOffset)
                guard attrLower < attrUpper, attrUpper <= run.range.upperBound else { continue }
                applyLinks.append((attrLower..<attrUpper, match.url))
            }
        }

        for range in clearRanges {
            result[range].link = nil
        }
        for (range, url) in applyLinks {
            result[range].link = url
        }
        return result
    }

    private static let httpPrefix: [UInt8] = [0x68, 0x74, 0x74, 0x70, 0x3A, 0x2F, 0x2F]
    private static let httpsPrefix: [UInt8] = [0x68, 0x74, 0x74, 0x70, 0x73, 0x3A, 0x2F, 0x2F]
    private static let wwwPrefix: [UInt8] = [0x77, 0x77, 0x77, 0x2E]
    private static let mailtoPrefix: [UInt8] = [0x6D, 0x61, 0x69, 0x6C, 0x74, 0x6F, 0x3A]
    private static let telPrefix: [UInt8] = [0x74, 0x65, 0x6C, 0x3A]
    private static let smsPrefix: [UInt8] = [0x73, 0x6D, 0x73, 0x3A]

    /// Single-pass UTF-8 pre-filter: rejects prose with no explicit link prefix (`http://`,
    /// `https://`, `www.`, `mailto:`, `tel:`, `sms:`) without 6 separate case-insensitive Unicode scans
    /// or per-byte heap allocations.
    private static func mayContainPlainLink(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard utf8.count >= 4 else { return false }
        var hasColon = false
        var hasDot = false
        for byte in utf8 {
            if byte == 0x3A { hasColon = true; break } // ':'
            if byte == 0x2E { hasDot = true }          // '.'
        }
        guard hasColon || hasDot else { return false }

        @inline(__always)
        func asciiLower(_ b: UInt8) -> UInt8 {
            (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
        }
        @inline(__always)
        func matches(_ bytes: UnsafeBufferPointer<UInt8>, at i: Int, _ pattern: [UInt8]) -> Bool {
            guard i + pattern.count <= bytes.count else { return false }
            for k in 0..<pattern.count {
                if asciiLower(bytes[i + k]) != pattern[k] { return false }
            }
            return true
        }

        let scan: (UnsafeBufferPointer<UInt8>) -> Bool = { bytes in
            let n = bytes.count
            var i = 0
            while i < n {
                switch asciiLower(bytes[i]) {
                case 0x68: // 'h' -> http:// or https://
                    if matches(bytes, at: i, Self.httpPrefix)
                        || matches(bytes, at: i, Self.httpsPrefix) {
                        return true
                    }
                case 0x77: // 'w' -> www.
                    if matches(bytes, at: i, Self.wwwPrefix) { return true }
                case 0x6D: // 'm' -> mailto:
                    if matches(bytes, at: i, Self.mailtoPrefix) { return true }
                case 0x74: // 't' -> tel:
                    if matches(bytes, at: i, Self.telPrefix) { return true }
                case 0x73: // 's' -> sms:
                    if matches(bytes, at: i, Self.smsPrefix) { return true }
                default:
                    break
                }
                i += 1
            }
            return false
        }

        if let hit = utf8.withContiguousStorageIfAvailable(scan) {
            return hit
        }
        let copy = Array(utf8)
        return copy.withUnsafeBufferPointer(scan)
    }

    private static func hasExplicitLinkPrefix(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
            || lower.hasPrefix("www.")
            || lower.hasPrefix("mailto:")
            || lower.hasPrefix("tel:")
            || lower.hasPrefix("sms:")
    }
}
