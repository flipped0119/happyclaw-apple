import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport

// MARK: - Theme & Rendered Diagram Value Types

/// Palette-aligned Mermaid theme variables injected into `mermaid.initialize({ theme: "base", themeVariables })`.
public struct HCMermaidTheme: Sendable, Equatable, Hashable {
    public let isDark: Bool
    public let backgroundHex: String
    public let primaryColorHex: String
    public let primaryTextColorHex: String
    public let primaryBorderColorHex: String
    public let secondaryColorHex: String
    public let tertiaryColorHex: String
    public let lineColorHex: String
    public let borderColorHex: String
    public let mutedTextColorHex: String
    public let accentColorHex: String

    public init(
        isDark: Bool,
        backgroundHex: String,
        primaryColorHex: String,
        primaryTextColorHex: String,
        primaryBorderColorHex: String,
        secondaryColorHex: String,
        tertiaryColorHex: String,
        lineColorHex: String,
        borderColorHex: String,
        mutedTextColorHex: String,
        accentColorHex: String
    ) {
        self.isDark = isDark
        self.backgroundHex = backgroundHex
        self.primaryColorHex = primaryColorHex
        self.primaryTextColorHex = primaryTextColorHex
        self.primaryBorderColorHex = primaryBorderColorHex
        self.secondaryColorHex = secondaryColorHex
        self.tertiaryColorHex = tertiaryColorHex
        self.lineColorHex = lineColorHex
        self.borderColorHex = borderColorHex
        self.mutedTextColorHex = mutedTextColorHex
        self.accentColorHex = accentColorHex
    }

    public static func from(palette: HappyClawPalette) -> HCMermaidTheme {
        from(tokens: palette.tokens)
    }

    public static func from(tokens: HappyClawColorTokens) -> HCMermaidTheme {
        HCMermaidTheme(
            isDark: tokens.isDark,
            backgroundHex: tokens.codeBackground.hex,
            primaryColorHex: tokens.elevated.hex,
            primaryTextColorHex: tokens.textPrimary.hex,
            primaryBorderColorHex: tokens.accent.hex,
            secondaryColorHex: tokens.surface.hex,
            tertiaryColorHex: tokens.canvas.hex,
            lineColorHex: tokens.textSecondary.hex,
            borderColorHex: tokens.border.hex,
            mutedTextColorHex: tokens.textMuted.hex,
            accentColorHex: tokens.accent.hex
        )
    }

    public static func `default`(isDark: Bool) -> HCMermaidTheme {
        from(tokens: HappyClawColorTokens.resolve(palette: .orange, isDark: isDark))
    }

    /// Deterministic signature separating light/dark and distinct color schemes in cache keys.
    public var cacheSignature: String {
        [
            isDark ? "dark" : "light",
            backgroundHex,
            primaryColorHex,
            primaryTextColorHex,
            primaryBorderColorHex,
            secondaryColorHex,
            tertiaryColorHex,
            lineColorHex,
            borderColorHex,
            mutedTextColorHex,
            accentColorHex,
        ].joined(separator: "|")
    }

    /// JSON-compatible dictionary passed to `window.renderMermaid(source, themeConfig, maxWidth)`.
    public func jsConfig(fontSize: CGFloat) -> [String: Any] {
        let vars: [String: Any] = [
            "darkMode": isDark,
            "background": backgroundHex,
            "mainBkg": primaryColorHex,
            "primaryColor": primaryColorHex,
            "primaryTextColor": primaryTextColorHex,
            "primaryBorderColor": primaryBorderColorHex,
            "secondaryColor": secondaryColorHex,
            "secondaryTextColor": primaryTextColorHex,
            "secondaryBorderColor": borderColorHex,
            "tertiaryColor": tertiaryColorHex,
            "tertiaryTextColor": primaryTextColorHex,
            "tertiaryBorderColor": borderColorHex,
            "lineColor": lineColorHex,
            "textColor": primaryTextColorHex,
            "titleColor": primaryTextColorHex,
            "edgeLabelBackground": secondaryColorHex,
            "clusterBkg": secondaryColorHex,
            "clusterBorder": borderColorHex,
            "nodeBkg": primaryColorHex,
            "nodeBorder": primaryBorderColorHex,
            "nodeTextColor": primaryTextColorHex,
            "actorBkg": primaryColorHex,
            "actorBorder": primaryBorderColorHex,
            "actorTextColor": primaryTextColorHex,
            "actorLineColor": lineColorHex,
            "signalColor": lineColorHex,
            "signalTextColor": primaryTextColorHex,
            "labelBoxBkgColor": secondaryColorHex,
            "labelBoxBorderColor": borderColorHex,
            "labelTextColor": primaryTextColorHex,
            "loopTextColor": primaryTextColorHex,
            "noteBkgColor": tertiaryColorHex,
            "noteBorderColor": accentColorHex,
            "noteTextColor": primaryTextColorHex,
            "activationBkgColor": secondaryColorHex,
            "activationBorderColor": primaryBorderColorHex,
            "sectionBkgColor": secondaryColorHex,
            "altSectionBkgColor": tertiaryColorHex,
            "gridColor": borderColorHex,
            "todayLineColor": accentColorHex,
            "taskBkgColor": primaryColorHex,
            "taskBorderColor": primaryBorderColorHex,
            "taskTextColor": primaryTextColorHex,
            "taskTextOutsideColor": primaryTextColorHex,
            "pie1": accentColorHex,
            "pieStrokeColor": borderColorHex,
            "pieSectionTextColor": primaryTextColorHex,
            "pieLegendTextColor": primaryTextColorHex,
            "pieTitleTextColor": primaryTextColorHex,
            "git0": accentColorHex,
            "gitBranchLabel0": primaryTextColorHex,
            "commitLabelColor": mutedTextColorHex,
            "commitLabelBackground": secondaryColorHex,
        ]
        return [
            "isDark": isDark,
            "fontSize": Double(fontSize),
            "background": backgroundHex,
            "themeVariables": vars,
        ]
    }
}

/// Platform-independent rendered Mermaid diagram bitmap with logical point dimensions.
public struct HCMermaidRenderedDiagram: @unchecked Sendable {
    public let cgImage: CGImage
    public let logicalSize: CGSize
    public let scale: CGFloat

    public init(cgImage: CGImage, logicalSize: CGSize, scale: CGFloat) {
        self.cgImage = cgImage
        self.logicalSize = logicalSize
        self.scale = scale
    }

    public var bitmap: ChatBitmap { ChatBitmap(cgImage: cgImage) }
    public var swiftUIImage: Image { Image(decorative: cgImage, scale: scale) }
    public var memoryCost: Int { max(1, cgImage.bytesPerRow * cgImage.height) }
}

// MARK: - PNG Codec & Lazy Transferable Export

public enum HCMermaidPNGCodec {
    public static func encodePNG(_ cgImage: CGImage) -> Data? {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            buffer,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return buffer as Data
    }

    public static func decodePNG(at url: URL, scale: CGFloat) -> HCMermaidRenderedDiagram? {
        guard FileManager.default.fileExists(atPath: url.path),
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            return nil
        }
        let effectiveScale = scale.isFinite && scale > 0 ? scale : 2.0
        let logicalSize = CGSize(
            width: CGFloat(cgImage.width) / effectiveScale,
            height: CGFloat(cgImage.height) / effectiveScale
        )
        return HCMermaidRenderedDiagram(cgImage: cgImage, logicalSize: logicalSize, scale: effectiveScale)
    }

    public static func writePNG(_ cgImage: CGImage, to fileURL: URL, directory: URL) {
        guard let data = encodePNG(cgImage) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// Lazy `Transferable` wrapper that encodes a rendered Mermaid `CGImage` to PNG strictly on share.
public struct HCMermaidPNGTransfer: Transferable, Sendable {
    public let bitmap: ChatBitmap
    public let suggestedName: String

    public init(bitmap: ChatBitmap, suggestedName: String) {
        self.bitmap = bitmap
        self.suggestedName = HCTransferableFilename.sanitize(suggestedName, fallback: "HappyClaw-Mermaid")
    }

    /// Always non-empty, sanitized PNG filename for `Transferable` export.
    public var exportFilename: String {
        HCTransferableFilename.sanitizeBase(suggestedName, fallback: "HappyClaw-Mermaid", extension: "png")
    }

    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { item in
            guard let data = HCMermaidPNGCodec.encodePNG(item.bitmap.cgImage) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return data
        }
        .suggestedFileName { $0.exportFilename }
    }
}
