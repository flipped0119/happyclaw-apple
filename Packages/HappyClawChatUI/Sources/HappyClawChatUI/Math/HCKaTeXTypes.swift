import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Bundled Offline KaTeX Resources

/// Bundle accessors and strict filename allowlist for offline zero-network KaTeX rendering.
public enum HCKaTeXResources {
    public static var resourceBundle: Bundle { .module }

    public struct AllowlistedAsset: Sendable, Equatable {
        public let resourceName: String
        public let fileExtension: String
        public let mimeType: String
    }

    /// Exact allowlist of bundle files the custom `WKURLSchemeHandler` is permitted to serve.
    public static let allowlistedAssets: [String: AllowlistedAsset] = [
        "/katex-render.html": AllowlistedAsset(resourceName: "katex-render", fileExtension: "html", mimeType: "text/html"),
        "/katex-render.js": AllowlistedAsset(resourceName: "katex-render", fileExtension: "js", mimeType: "application/javascript"),
        "/katex.min.js": AllowlistedAsset(resourceName: "katex.min", fileExtension: "js", mimeType: "application/javascript"),
        "/katex.min.css": AllowlistedAsset(resourceName: "katex.min", fileExtension: "css", mimeType: "text/css"),
    ]

    public static func renderHTMLURL(in bundle: Bundle = HCKaTeXResources.resourceBundle) -> URL? {
        resourceURL(name: "katex-render", ext: "html", in: bundle)
    }

    public static func renderScriptURL(in bundle: Bundle = HCKaTeXResources.resourceBundle) -> URL? {
        resourceURL(name: "katex-render", ext: "js", in: bundle)
    }

    public static func katexScriptURL(in bundle: Bundle = HCKaTeXResources.resourceBundle) -> URL? {
        resourceURL(name: "katex.min", ext: "js", in: bundle)
    }

    public static func katexStylesheetURL(in bundle: Bundle = HCKaTeXResources.resourceBundle) -> URL? {
        resourceURL(name: "katex.min", ext: "css", in: bundle)
    }

    public static func licenseURL(in bundle: Bundle = HCKaTeXResources.resourceBundle) -> URL? {
        resourceURL(name: "KaTeX-LICENSE", ext: "txt", in: bundle)
    }

    public static func resourceURL(name: String, ext: String, in bundle: Bundle = HCKaTeXResources.resourceBundle) -> URL? {
        if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: "KaTeX") {
            return url
        }
        return bundle.url(forResource: name, withExtension: ext)
    }
}

// MARK: - Cache Key & Value Types

/// Normalized, deterministic cache key covering `(latex, isDisplay, fontSize, isDark, scale)`.
public struct HCKaTeXRenderKey: Sendable, Equatable, Hashable {
    public nonisolated static let renderVersion = "1"

    public let latex: String
    public let isDisplay: Bool
    public let fontSize: CGFloat
    public let isDark: Bool
    public let scale: CGFloat

    public init(latex: String, isDisplay: Bool, fontSize: CGFloat, isDark: Bool, scale: CGFloat) {
        self.latex = latex
        self.isDisplay = isDisplay
        self.fontSize = fontSize
        self.isDark = isDark
        self.scale = scale
    }

    /// Quantized SHA-256 hex key used for both memory `NSCache` and on-disk PNG cache files.
    public var cacheKey: String {
        let safeFont = fontSize.isFinite ? min(max(fontSize, 8), 96) : 17
        let safeScale = scale.isFinite ? min(max(scale, 1), 8) : 2
        let quantizedFont = Int((safeFont * 10).rounded())
        let quantizedScale = Int((safeScale * 10).rounded())
        let payload = [
            Self.renderVersion,
            isDisplay ? "display" : "inline",
            isDark ? "dark" : "light",
            String(quantizedFont),
            String(quantizedScale),
            latex,
        ].joined(separator: "\n")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Geometry returned by `katex-render.js`: bounding box in page coordinates plus inline line metrics.
public struct HCKaTeXDrawingMetrics: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public let baseline: CGFloat
        public let top: CGFloat
        public let bottom: CGFloat

        public init(baseline: CGFloat, top: CGFloat, bottom: CGFloat) {
            self.baseline = baseline
            self.top = top
            self.bottom = bottom
        }
    }

    public let rect: CGRect
    public let line: Line?

    public init(rect: CGRect, line: Line? = nil) {
        self.rect = rect
        self.line = line
    }
}

/// Platform-independent rendered KaTeX formula bitmap with logical size and baseline depth metadata.
public struct HCKaTeXRenderedFormula: @unchecked Sendable {
    public let cgImage: CGImage
    public let logicalSize: CGSize
    public let scale: CGFloat
    /// Distance in logical points from the image bottom up to the formula's typographic baseline.
    /// Zero for display formulas or superscript-only inline formulas with no descenders.
    public let baselineFromBottom: CGFloat
    /// True when the LaTeX source explicitly requests colors (`\color`, `\textcolor`, `\colorbox`).
    public let preservesOriginalColors: Bool

    public init(
        cgImage: CGImage,
        logicalSize: CGSize,
        scale: CGFloat,
        baselineFromBottom: CGFloat = 0,
        preservesOriginalColors: Bool = false
    ) {
        self.cgImage = cgImage
        self.logicalSize = logicalSize
        self.scale = scale
        self.baselineFromBottom = max(0, baselineFromBottom.isFinite ? baselineFromBottom : 0)
        self.preservesOriginalColors = preservesOriginalColors
    }

    public var memoryCost: Int { max(1, cgImage.bytesPerRow * cgImage.height) }

    public var swiftUIImage: Image {
        let base = Image(decorative: cgImage, scale: scale)
        return preservesOriginalColors ? base.renderingMode(.original) : base.renderingMode(.template)
    }

    /// True when the LaTeX source contains explicit color macros that should not be flattened to monochrome.
    public nonisolated static func usesExplicitColor(_ tex: String) -> Bool {
        tex.contains("\\color") || tex.contains("\\textcolor") || tex.contains("\\colorbox") || tex.contains("\\fcolorbox")
    }

    /// Returns a formula scaled down to `fitScale` (preserving pixel sharpness via adjusted `scale`
    /// and proportional baseline depth).
    public nonisolated func scaled(by factor: CGFloat) -> HCKaTeXRenderedFormula {
        guard factor.isFinite, factor > 0, factor < 1 else { return self }
        return HCKaTeXRenderedFormula(
            cgImage: cgImage,
            logicalSize: CGSize(width: logicalSize.width * factor, height: logicalSize.height * factor),
            scale: scale / factor,
            baselineFromBottom: baselineFromBottom * factor,
            preservesOriginalColors: preservesOriginalColors
        )
    }
}

/// Width-aware fitting policy for inline formulas inside constrained prose columns.
///
/// An inline formula image is an indivisible glyph run that cannot line-wrap. When it fits inside
/// `maxWidth`, it renders at 1:1. When it is slightly wider (requiring scale >= `minimumFitScale`),
/// it scales gently to fit without clipping. When it is much wider than the column, it returns
/// `nil` so the caller degrades to multi-line wrapping `HCLaTeXMathFormatter` text and never clips
/// right-hand mathematical terms.
public enum HCKaTeXInlineFitPolicy {
    public nonisolated static let minimumFitScale: CGFloat = 0.82

    public nonisolated static func fitted(
        _ formula: HCKaTeXRenderedFormula,
        maxWidth: CGFloat?
    ) -> HCKaTeXRenderedFormula? {
        guard let maxWidth, maxWidth.isFinite, maxWidth > 0 else {
            return formula
        }
        let width = formula.logicalSize.width
        guard width.isFinite, width > 0 else { return nil }
        if width <= maxWidth {
            return formula
        }
        let factor = maxWidth / width
        guard factor >= minimumFitScale else {
            return nil
        }
        return formula.scaled(by: factor)
    }
}

// MARK: - Inline Formula Cropping & Baseline Extraction

/// Crops inline formula snapshots to the tight union of KaTeX TeX-box struts, rendered ink, and
/// the typographic baseline so formulas sit flush on surrounding prose baselines without inflating line height.
public enum HCKaTeXInlineCropper {
    public struct Rows: Sendable, Equatable {
        public let top: Int
        public let bottom: Int
        /// Baseline position in pixels above `bottom`.
        public let baselinePixelsFromBottom: CGFloat

        public init(top: Int, bottom: Int, baselinePixelsFromBottom: CGFloat) {
            self.top = top
            self.bottom = bottom
            self.baselinePixelsFromBottom = baselinePixelsFromBottom
        }
    }

    /// Computes kept pixel rows `[top, bottom)` and baseline pixel offset from `bottom`.
    public nonisolated static func rows(
        pixelHeight: Int,
        rect: CGRect,
        line: HCKaTeXDrawingMetrics.Line,
        ink: ClosedRange<Int>?
    ) -> Rows? {
        guard pixelHeight > 0, rect.height > 0, rect.height.isFinite else { return nil }
        let pixelsPerUnit = CGFloat(pixelHeight) / rect.height
        func row(_ y: CGFloat) -> CGFloat { (y - rect.minY) * pixelsPerUnit }
        let baseline = row(line.baseline)
        var top = Int(row(min(line.top, line.baseline)).rounded(.down))
        var bottom = Int(row(max(line.bottom, line.baseline)).rounded(.up))
        if let ink {
            top = min(top, ink.lowerBound)
            bottom = max(bottom, ink.upperBound + 1)
        }
        top = max(0, top)
        bottom = min(pixelHeight, bottom)
        guard bottom > top else { return nil }
        let baselineFromBottom = max(0, CGFloat(bottom) - baseline)
        return Rows(top: top, bottom: bottom, baselinePixelsFromBottom: baselineFromBottom)
    }

    /// Returns the first and last pixel rows containing any non-transparent ink.
    public nonisolated static func inkRows(in image: CGImage) -> ClosedRange<Int>? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let rawData = ctx.data else { return nil }
        let pixels = rawData.assumingMemoryBound(to: UInt8.self)
        let stride = ctx.bytesPerRow
        func hasInk(_ y: Int) -> Bool {
            let rowStart = y * stride
            for x in 0 ..< width where pixels[rowStart + x * 4 + 3] > 0 {
                return true
            }
            return false
        }
        guard let first = (0 ..< height).first(where: hasInk),
              let last = (0 ..< height).last(where: hasInk) else {
            return nil
        }
        return first ... last
    }

    /// Crops `cgImage` to its inline TeX box + ink + baseline and returns the cropped bitmap + baseline depth in points.
    public nonisolated static func crop(
        _ cgImage: CGImage,
        scale: CGFloat,
        rect: CGRect,
        line: HCKaTeXDrawingMetrics.Line,
        preservesOriginalColors: Bool
    ) -> HCKaTeXRenderedFormula? {
        let effectiveScale = scale.isFinite && scale > 0 ? scale : 2.0
        guard let keptRows = rows(pixelHeight: cgImage.height, rect: rect, line: line, ink: inkRows(in: cgImage)),
              let cropped = cgImage.cropping(to: CGRect(
                  x: 0,
                  y: keptRows.top,
                  width: cgImage.width,
                  height: keptRows.bottom - keptRows.top
              )) else {
            return nil
        }
        let logicalSize = CGSize(
            width: CGFloat(cropped.width) / effectiveScale,
            height: CGFloat(cropped.height) / effectiveScale
        )
        return HCKaTeXRenderedFormula(
            cgImage: cropped,
            logicalSize: logicalSize,
            scale: effectiveScale,
            baselineFromBottom: keptRows.baselinePixelsFromBottom / effectiveScale,
            preservesOriginalColors: preservesOriginalColors
        )
    }
}

// MARK: - Disk PNG Codec (Preserving Baseline Metadata)

/// Encodes and decodes KaTeX formula PNGs with baseline pixel offset persisted in PNG description metadata.
public enum HCKaTeXPNGCodec {
    private static let metadataPrefix = "happyclaw-katex-v1:"

    public nonisolated static func encodePNG(_ formula: HCKaTeXRenderedFormula) -> Data? {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            buffer,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let baselinePixels = Double(formula.baselineFromBottom * formula.scale)
        let colorFlag = formula.preservesOriginalColors ? "1" : "0"
        let note = "\(metadataPrefix)\(baselinePixels)|\(colorFlag)"
        let properties: [CFString: Any] = [
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyPNGDescription: note,
            ],
        ]
        CGImageDestinationAddImage(destination, formula.cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return buffer as Data
    }

    public nonisolated static func decodePNG(at url: URL, scale: CGFloat) -> HCKaTeXRenderedFormula? {
        guard FileManager.default.fileExists(atPath: url.path),
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cgImage = CGImageSourceCreateImageAtIndex(
                  source,
                  0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ) else {
            return nil
        }
        let effectiveScale = scale.isFinite && scale > 0 ? scale : 2.0
        let meta = parseMetadata(from: source)
        let baselinePoints = (meta?.baselinePixels ?? 0) / effectiveScale
        let logicalSize = CGSize(
            width: CGFloat(cgImage.width) / effectiveScale,
            height: CGFloat(cgImage.height) / effectiveScale
        )
        return HCKaTeXRenderedFormula(
            cgImage: cgImage,
            logicalSize: logicalSize,
            scale: effectiveScale,
            baselineFromBottom: baselinePoints,
            preservesOriginalColors: meta?.preservesOriginalColors ?? false
        )
    }

    public nonisolated static func writePNG(_ formula: HCKaTeXRenderedFormula, to fileURL: URL, directory: URL) {
        guard let data = encodePNG(formula) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    private nonisolated static func parseMetadata(
        from source: CGImageSource
    ) -> (baselinePixels: CGFloat, preservesOriginalColors: Bool)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any],
              let note = png[kCGImagePropertyPNGDescription] as? String,
              note.hasPrefix(metadataPrefix) else {
            return nil
        }
        let body = String(note.dropFirst(metadataPrefix.count))
        let parts = body.split(separator: "|", omittingEmptySubsequences: false)
        guard let first = parts.first,
              let baseline = Double(first),
              baseline.isFinite,
              baseline >= 0 else {
            return nil
        }
        let preservesColors = parts.count > 1 && parts[1] == "1"
        return (CGFloat(baseline), preservesColors)
    }
}
