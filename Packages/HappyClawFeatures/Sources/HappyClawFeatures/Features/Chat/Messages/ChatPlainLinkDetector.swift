import Foundation

/// Detects plain (unbracketed) web/contact URLs inside prose text without mistaking source-code
/// filenames (`main.swift`, `AppIcon.icon`) or inline code spans for clickable links, and trims
/// trailing CJK text/punctuation swallowed by Foundation's GFM autolink parser.
enum ChatPlainLinkDetector {
    struct Match: Equatable, Sendable {
        let range: NSRange
        let url: URL
    }

    private static let lock = NSLock()
    private static let detector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    /// Returns safe, explicit links (`http://`, `https://`, `www.`, `mailto:`, `tel:`, `sms:`)
    /// found in `text`, in reading order.
    static func matches(in text: String) -> [Match] {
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

    /// When Foundation's Markdown autolinker turns `"https://a.com/x，中文"` into a single broken
    /// link whose URL percent-encodes the trailing Chinese text, returns the clean link matches
    /// to replace it with; returns `nil` for intentional Markdown links `[label](url)` or already
    /// clean autolinks.
    static func repairedAutolinkMatches(segment: String, existingLink: URL) -> [Match]? {
        guard hasExplicitLinkPrefix(segment) else { return nil }
        let found = matches(in: segment)
        guard let first = found.first,
              first.range.location == 0,
              first.range.length < (segment as NSString).length else { return nil }
        let existingLower = existingLink.absoluteString.lowercased()
        let cleanLower = first.url.absoluteString.lowercased()
        guard existingLower.hasPrefix(cleanLower) else { return nil }
        return found
    }

    /// Attaches `.link` to plain URLs inside non-code runs of a parsed `AttributedString`, and
    /// trims trailing CJK text/punctuation swallowed into GFM autolinks.
    static func applyingPlainLinks(to source: AttributedString) -> AttributedString {
        let plain = String(source.characters)
        guard mayContainPlainLink(plain) else { return source }

        var result = source
        var clearRanges: [Range<AttributedString.Index>] = []
        var applyLinks: [(Range<AttributedString.Index>, URL)] = []

        for run in result.runs {
            let intent = run.inlinePresentationIntent ?? []
            guard !intent.contains(.code) else { continue }

            let segment = String(result[run.range].characters)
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

            let runStart = run.range.lowerBound
            for match in found {
                guard let swiftRange = Range(match.range, in: segment) else { continue }
                let lowerOffset = segment.distance(from: segment.startIndex, to: swiftRange.lowerBound)
                let upperOffset = segment.distance(from: segment.startIndex, to: swiftRange.upperBound)
                let attrLower = result.characters.index(runStart, offsetBy: lowerOffset)
                let attrUpper = result.characters.index(runStart, offsetBy: upperOffset)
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

    private static func mayContainPlainLink(_ text: String) -> Bool {
        text.range(of: "http://", options: .caseInsensitive) != nil
            || text.range(of: "https://", options: .caseInsensitive) != nil
            || text.range(of: "www.", options: .caseInsensitive) != nil
            || text.range(of: "mailto:", options: .caseInsensitive) != nil
            || text.range(of: "tel:", options: .caseInsensitive) != nil
            || text.range(of: "sms:", options: .caseInsensitive) != nil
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
