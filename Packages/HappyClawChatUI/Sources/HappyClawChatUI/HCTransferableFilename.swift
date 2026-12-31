import Foundation

/// Pure, thread-safe filename sanitizer for SwiftUI `Transferable` (`suggestedFileName`)
/// and `.fileExporter(defaultFilename:)` boundaries.
///
/// Guarantees a non-empty, single-component filename free of path separators and control
/// characters so Foundation's `NSFileWrapper.setPreferredFilename:` never throws
/// `NSInvalidArgumentException` on `nil`, empty, or malformed input.
public enum HCTransferableFilename: Sendable {
    /// Maximum UTF-8 byte length of a single POSIX / APFS filename component (`NAME_MAX`).
    public static let maxUTF8ByteLength = 255

    private static let ultimateFallback = "file"
    private static let maxExtensionUTF8Bytes = 64
    private static let maxPreservedExtensionUTF8Bytes = 32
    private static let separatorScalars: Set<Unicode.Scalar> = ["/", "\\", ":"]
    private static let edgeTrimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/\\:"))

    /// Sanitizes an arbitrary filename candidate.
    ///
    /// - Strips control characters (including `\0`, `\n`, `\r`) and surrounding whitespace.
    /// - Replaces path separators (`/`, `\`, `:`) at the Unicode scalar level with `-`.
    /// - Rejects all-dot (`.`, `..`, `...`), separator-only, or empty results, falling back
    ///   to a sanitized `fallback` (or `"file"` if `fallback` itself is invalid).
    /// - Bounds the result to `maxUTF8ByteLength` UTF-8 bytes on grapheme boundaries while
    ///   preserving a short trailing extension when present.
    public nonisolated static func sanitize(_ raw: String?, fallback: String = "file") -> String {
        if let cleaned = cleanComponent(raw), let bounded = boundComponentLength(cleaned) {
            return bounded
        }
        if let cleanedFallback = cleanComponent(fallback), let bounded = boundComponentLength(cleanedFallback) {
            return bounded
        }
        return ultimateFallback
    }

    /// Sanitizes a base filename and appends `.\(ext)` when the sanitized base does not
    /// already end with that extension (case-insensitive), bounding the combined filename
    /// to `maxUTF8ByteLength` UTF-8 bytes while preserving the extension.
    public nonisolated static func sanitizeBase(
        _ raw: String?,
        fallback: String,
        extension ext: String
    ) -> String {
        let safeFallback = cleanComponent(fallback) ?? ultimateFallback
        guard let cleanedExt = cleanExtension(ext) else {
            return sanitize(raw, fallback: safeFallback)
        }

        let candidate = cleanComponent(raw) ?? safeFallback
        return finalizeWithExtension(cleanedExt, candidate: candidate, fallback: safeFallback)
    }

    private nonisolated static func finalizeWithExtension(
        _ ext: String,
        candidate: String,
        fallback: String
    ) -> String {
        let stemSource: String
        let effectiveExt: String
        if let suffixRange = candidate.range(
            of: ".\(ext)",
            options: [.caseInsensitive, .anchored, .backwards, .literal]
        ) {
            stemSource = String(candidate[..<suffixRange.lowerBound])
            effectiveExt = String(candidate[suffixRange.lowerBound...].dropFirst())
        } else {
            stemSource = candidate
            effectiveExt = ext
        }

        let stemBudget = maxUTF8ByteLength - 1 - effectiveExt.utf8.count
        if stemBudget > 0 {
            let trimmedStem = trimTrailingDotsAndWhitespace(stemSource)
            let truncatedStem = trimTrailingDotsAndWhitespace(truncateUTF8(trimmedStem, maxBytes: stemBudget))
            if isValidComponent(truncatedStem) {
                return "\(truncatedStem).\(effectiveExt)"
            }
        }

        if fallback != candidate {
            return finalizeWithExtension(ext, candidate: fallback, fallback: ultimateFallback)
        }
        if candidate != ultimateFallback {
            return finalizeWithExtension(ext, candidate: ultimateFallback, fallback: ultimateFallback)
        }
        return "\(ultimateFallback).\(ext)"
    }

    private nonisolated static func cleanExtension(_ ext: String) -> String? {
        guard let cleaned = cleanComponent(ext) else { return nil }
        let trimmed = trimDotsAndWhitespace(cleaned)
        guard !trimmed.isEmpty else { return nil }
        let bounded = trimDotsAndWhitespace(truncateUTF8(trimmed, maxBytes: maxExtensionUTF8Bytes))
        guard !bounded.isEmpty, !isAllDots(bounded.unicodeScalars) else { return nil }
        return bounded
    }

    private nonisolated static func cleanComponent(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                continue
            }
            scalars.append(scalar)
        }

        var start = 0
        var end = scalars.count
        while start < end, edgeTrimSet.contains(scalars[start]) {
            start += 1
        }
        while end > start, edgeTrimSet.contains(scalars[end - 1]) {
            end -= 1
        }
        guard start < end else { return nil }

        // Replace path separators at the Unicode scalar level so combining marks
        // (e.g. "a/\u{0301}b.txt") cannot bypass separator removal.
        let dashScalar: Unicode.Scalar = "-"
        var replaced: [Unicode.Scalar] = []
        replaced.reserveCapacity(end - start)
        for index in start..<end {
            let scalar = scalars[index]
            replaced.append(separatorScalars.contains(scalar) ? dashScalar : scalar)
        }

        var rStart = 0
        var rEnd = replaced.count
        while rStart < rEnd, CharacterSet.whitespacesAndNewlines.contains(replaced[rStart]) {
            rStart += 1
        }
        while rEnd > rStart, CharacterSet.whitespacesAndNewlines.contains(replaced[rEnd - 1]) {
            rEnd -= 1
        }
        guard rStart < rEnd else { return nil }

        let slice = replaced[rStart..<rEnd]
        guard !isAllDots(slice) else { return nil }

        var view = String.UnicodeScalarView()
        view.reserveCapacity(slice.count)
        view.append(contentsOf: slice)
        return String(view)
    }

    private nonisolated static func boundComponentLength(_ component: String) -> String? {
        if component.utf8.count <= maxUTF8ByteLength {
            return isValidComponent(component) ? component : nil
        }

        // Preserve a short trailing extension when truncating an oversized filename.
        if let dotIndex = component.lastIndex(of: "."), dotIndex > component.startIndex {
            let extPart = component[component.index(after: dotIndex)...]
            let stemPart = component[..<dotIndex]
            if !extPart.isEmpty,
               extPart.utf8.count <= maxPreservedExtensionUTF8Bytes,
               !isAllDots(extPart.unicodeScalars)
            {
                let suffix = ".\(extPart)"
                let stemBudget = maxUTF8ByteLength - suffix.utf8.count
                if stemBudget > 0 {
                    let truncatedStem = trimTrailingDotsAndWhitespace(
                        truncateUTF8(String(stemPart), maxBytes: stemBudget)
                    )
                    if isValidComponent(truncatedStem) {
                        return "\(truncatedStem)\(suffix)"
                    }
                }
            }
        }

        let truncated = trimTrailingWhitespace(truncateUTF8(component, maxBytes: maxUTF8ByteLength))
        return isValidComponent(truncated) ? truncated : nil
    }

    private nonisolated static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if value.utf8.count <= maxBytes { return value }

        var result = ""
        result.reserveCapacity(maxBytes)
        var usedBytes = 0
        for character in value {
            let charBytes = character.utf8.count
            if usedBytes + charBytes > maxBytes {
                break
            }
            result.append(character)
            usedBytes += charBytes
        }
        return result
    }

    private nonisolated static func isValidComponent(_ value: String) -> Bool {
        !value.isEmpty && !isAllDots(value.unicodeScalars)
    }

    private nonisolated static func isAllDots<S: Sequence>(_ scalars: S) -> Bool where S.Element == Unicode.Scalar {
        var sawAny = false
        for scalar in scalars {
            sawAny = true
            if scalar != "." {
                return false
            }
        }
        return sawAny
    }

    private nonisolated static func trimDotsAndWhitespace(_ value: String) -> String {
        let scalars = Array(value.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end, scalars[start] == "." || CharacterSet.whitespacesAndNewlines.contains(scalars[start]) {
            start += 1
        }
        while end > start, scalars[end - 1] == "." || CharacterSet.whitespacesAndNewlines.contains(scalars[end - 1]) {
            end -= 1
        }
        guard start < end else { return "" }
        var view = String.UnicodeScalarView()
        view.reserveCapacity(end - start)
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    private nonisolated static func trimTrailingDotsAndWhitespace(_ value: String) -> String {
        let scalars = Array(value.unicodeScalars)
        var end = scalars.count
        while end > 0, scalars[end - 1] == "." || CharacterSet.whitespacesAndNewlines.contains(scalars[end - 1]) {
            end -= 1
        }
        guard end > 0 else { return "" }
        var view = String.UnicodeScalarView()
        view.reserveCapacity(end)
        view.append(contentsOf: scalars[0..<end])
        return String(view)
    }

    private nonisolated static func trimTrailingWhitespace(_ value: String) -> String {
        let scalars = Array(value.unicodeScalars)
        var end = scalars.count
        while end > 0, CharacterSet.whitespacesAndNewlines.contains(scalars[end - 1]) {
            end -= 1
        }
        guard end > 0 else { return "" }
        var view = String.UnicodeScalarView()
        view.reserveCapacity(end)
        view.append(contentsOf: scalars[0..<end])
        return String(view)
    }
}
