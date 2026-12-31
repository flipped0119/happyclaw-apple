import Foundation

/// Pure, thread-safe filename sanitizer for SwiftUI `Transferable` (`suggestedFileName`)
/// and `.fileExporter(defaultFilename:)` boundaries.
///
/// Guarantees a non-empty, single-component filename free of path separators and control
/// characters so Foundation's `NSFileWrapper.setPreferredFilename:` never throws
/// `NSInvalidArgumentException` on `nil`, empty, or malformed input.
public enum HCTransferableFilename: Sendable {
    private static let ultimateFallback = "file"
    private static let separatorSet = CharacterSet(charactersIn: "/\\:")
    private static let edgeTrimSet = CharacterSet.whitespacesAndNewlines.union(separatorSet)

    /// Sanitizes an arbitrary filename candidate.
    ///
    /// - Strips control characters (including `\0`, `\n`, `\r`) and surrounding whitespace.
    /// - Replaces path separators (`/`, `\`, `:`) with `-`.
    /// - Rejects `.`, `..`, separator-only, or empty results, falling back to a sanitized
    ///   `fallback` (or `"file"` if `fallback` itself is invalid).
    public nonisolated static func sanitize(_ raw: String?, fallback: String = "file") -> String {
        if let cleaned = cleanComponent(raw) {
            return cleaned
        }
        if let cleanedFallback = cleanComponent(fallback) {
            return cleanedFallback
        }
        return ultimateFallback
    }

    /// Sanitizes a base filename and appends `.\(ext)` when the sanitized base does not
    /// already end with that extension (case-insensitive).
    public nonisolated static func sanitizeBase(
        _ raw: String?,
        fallback: String,
        extension ext: String
    ) -> String {
        let safeFallback = sanitize(fallback, fallback: ultimateFallback)
        let cleanedExt = cleanComponent(ext)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let cleanedExt, !cleanedExt.isEmpty else {
            return sanitize(raw, fallback: safeFallback)
        }

        let suffix = ".\(cleanedExt.lowercased())"
        let base = sanitize(raw, fallback: safeFallback)
        if base.lowercased().hasSuffix(suffix) {
            let stem = String(base.dropLast(suffix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stem.isEmpty {
                return base
            }
            return appendExtension(cleanedExt, to: safeFallback, fallback: ultimateFallback)
        }

        return appendExtension(cleanedExt, to: base, fallback: safeFallback)
    }

    private nonisolated static func appendExtension(_ ext: String, to base: String, fallback: String) -> String {
        let suffix = ".\(ext.lowercased())"
        if base.lowercased().hasSuffix(suffix) {
            let stem = String(base.dropLast(suffix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stem.isEmpty {
                return base
            }
        }

        var normalizedBase = base
        while normalizedBase.last == "." {
            normalizedBase.removeLast()
        }
        normalizedBase = normalizedBase.trimmingCharacters(in: .whitespacesAndNewlines)

        if normalizedBase.isEmpty || normalizedBase == "." || normalizedBase == ".." {
            if fallback != base {
                return appendExtension(ext, to: fallback, fallback: ultimateFallback)
            }
            return "\(ultimateFallback).\(ext)"
        }
        return "\(normalizedBase).\(ext)"
    }

    private nonisolated static func cleanComponent(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let filteredScalars = raw.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && !CharacterSet.newlines.contains(scalar)
        }
        let withoutControls = String(filteredScalars)
        let trimmedEdges = withoutControls.trimmingCharacters(in: edgeTrimSet)
        guard !trimmedEdges.isEmpty else { return nil }

        let replaced = trimmedEdges
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !replaced.isEmpty, replaced != ".", replaced != ".." else {
            return nil
        }
        return replaced
    }
}
