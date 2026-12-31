import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Lazy Transferable Image Export (Zero Body I/O, Zero Cross-Message Temp File Collisions)

/// Lazy, in-memory `Transferable` wrapper for sharing chat images or rendered message cards.
/// Performs ZERO base64 decoding and ZERO disk writes while SwiftUI evaluates `body` or builds
/// `.contextMenu`; bytes are decoded strictly on demand when the user taps Share, eliminating both
/// scrolling jank and cross-message shared temp-file overwrites.
public struct HCShareableImageTransfer: Transferable, Sendable {
    public enum Source: Sendable {
        case rawData(Data)
        case base64(String)
    }

    /// Image container formats shared with their own content type, so a GIF stays animated
    /// and WebP / HEIC are not mislabelled as JPEG.
    public enum Format: String, Sendable, CaseIterable {
        case png, jpeg, gif, webp, heic, heif, avif

        public var fileExtension: String { self == .jpeg ? "jpg" : rawValue }

        public var contentType: UTType {
            switch self {
            case .png: .png
            case .jpeg: .jpeg
            case .gif: .gif
            case .webp: .webP
            case .heic: .heic
            case .heif: .heif
            case .avif: Self.avifType
            }
        }

        public static let avifType = UTType("public.avif") ?? .image

        /// Format from the leading magic bytes; anything unrecognised is shared as JPEG.
        public static func sniff(_ data: Data) -> Format {
            let b = [UInt8](data.prefix(12))
            if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .png }
            if b.starts(with: Array("GIF8".utf8)) { return .gif }
            if b.count >= 12, b[0..<4].elementsEqual("RIFF".utf8), b[8..<12].elementsEqual("WEBP".utf8) { return .webp }
            if b.count >= 12, b[4..<8].elementsEqual("ftyp".utf8) {
                switch String(decoding: b[8..<12], as: UTF8.self) {
                case "heic", "heix", "hevc", "hevx": return .heic
                case "avif", "avis": return .avif
                case "mif1", "msf1", "heim", "heis":
                    // Many AVIF files use a generic major brand and list `avif` among the compatible brands.
                    let head = [UInt8](data.prefix(64))
                    let boxSize = head.count >= 4 ? Int(head[0]) << 24 | Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3]) : 0
                    let end = min(boxSize, head.count)
                    var i = 16
                    while i + 4 <= end {
                        let brand = String(decoding: head[i..<i + 4], as: UTF8.self)
                        if brand == "avif" || brand == "avis" { return .avif }
                        i += 4
                    }
                    return .heif
                default: break
                }
            }
            return .jpeg
        }

        public static func fromMimeType(_ mimeType: String?) -> Format {
            let mime = mimeType?.lowercased() ?? ""
            return allCases.first { mime.contains($0.rawValue) } ?? .jpeg
        }
    }

    private let loadOriginal: (@MainActor @Sendable () async -> Data?)?
    private let isIdentityValid: (@MainActor @Sendable () -> Bool)?
    public let source: Source
    public let format: Format
    public let suggestedName: String
    public var isPNG: Bool { format == .png }

    public init(
        data: Data,
        format: Format,
        suggestedName: String = "HappyClaw-Image",
        isIdentityValid: (@MainActor @Sendable () -> Bool)? = nil
    ) {
        self.loadOriginal = nil
        self.isIdentityValid = isIdentityValid
        self.source = .rawData(data)
        self.format = format
        self.suggestedName = HCTransferableFilename.sanitize(suggestedName, fallback: "HappyClaw-Image")
    }

    public init(data: Data, isPNG: Bool = true, suggestedName: String = "HappyClaw-Image") {
        self.init(data: data, format: isPNG ? .png : .jpeg, suggestedName: suggestedName)
    }

    public init(
        base64: String,
        mimeType: String?,
        suggestedName: String = "HappyClaw-Image",
        isIdentityValid: (@MainActor @Sendable () -> Bool)? = nil,
        loadOriginal: (@MainActor @Sendable () async -> Data?)? = nil
    ) {
        self.loadOriginal = loadOriginal
        self.isIdentityValid = isIdentityValid
        self.source = .base64(base64)
        self.format = Format.fromMimeType(mimeType)
        self.suggestedName = HCTransferableFilename.sanitize(suggestedName, fallback: "HappyClaw-Image")
    }

    /// Always non-empty, sanitized filename including the image format's extension.
    public var exportFilename: String {
        HCTransferableFilename.sanitizeBase(
            suggestedName,
            fallback: "HappyClaw-Image",
            extension: format.fileExtension
        )
    }

    public enum ExportError: Error, Sendable {
        case unavailable
    }

    public func exportData() async -> Data {
        if let isIdentityValid, await isIdentityValid() == false { return Data() }
        let loaded = await loadOriginal?()
        if let isIdentityValid, await isIdentityValid() == false { return Data() }
        return loaded ?? resolveData()
    }

    public func exportDataOrThrow() async throws -> Data {
        if let isIdentityValid, await isIdentityValid() == false {
            throw ExportError.unavailable
        }
        if let loaded = await loadOriginal?(), !loaded.isEmpty {
            if let isIdentityValid, await isIdentityValid() == false {
                throw ExportError.unavailable
            }
            return loaded
        }
        if let isIdentityValid, await isIdentityValid() == false {
            throw ExportError.unavailable
        }
        let fallback = resolveData()
        guard !fallback.isEmpty else {
            throw ExportError.unavailable
        }
        return fallback
    }

    public func resolveData() -> Data {
        switch source {
        case let .rawData(data):
            return data
        case let .base64(encoded):
            return Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) ?? Data()
        }
    }

    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { try await $0.exportDataOrThrow() }
            .exportingCondition { $0.format == .png }
            .suggestedFileName { HCTransferableFilename.sanitizeBase($0.suggestedName, fallback: "HappyClaw-Image", extension: "png") }
        DataRepresentation(exportedContentType: .gif) { try await $0.exportDataOrThrow() }
            .exportingCondition { $0.format == .gif }
            .suggestedFileName { HCTransferableFilename.sanitizeBase($0.suggestedName, fallback: "HappyClaw-Image", extension: "gif") }
        DataRepresentation(exportedContentType: .webP) { try await $0.exportDataOrThrow() }
            .exportingCondition { $0.format == .webp }
            .suggestedFileName { HCTransferableFilename.sanitizeBase($0.suggestedName, fallback: "HappyClaw-Image", extension: "webp") }
        DataRepresentation(exportedContentType: .heic) { try await $0.exportDataOrThrow() }
            .exportingCondition { $0.format == .heic }
            .suggestedFileName { HCTransferableFilename.sanitizeBase($0.suggestedName, fallback: "HappyClaw-Image", extension: "heic") }
        DataRepresentation(exportedContentType: .heif) { try await $0.exportDataOrThrow() }
            .exportingCondition { $0.format == .heif }
            .suggestedFileName { HCTransferableFilename.sanitizeBase($0.suggestedName, fallback: "HappyClaw-Image", extension: "heif") }
        DataRepresentation(exportedContentType: Format.avifType) { try await $0.exportDataOrThrow() }
            .exportingCondition { $0.format == .avif }
            .suggestedFileName { HCTransferableFilename.sanitizeBase($0.suggestedName, fallback: "HappyClaw-Image", extension: "avif") }
        DataRepresentation(exportedContentType: .jpeg) { try await $0.exportDataOrThrow() }
            .exportingCondition { $0.format == .jpeg }
            .suggestedFileName { HCTransferableFilename.sanitizeBase($0.suggestedName, fallback: "HappyClaw-Image", extension: "jpg") }
    }
}

// MARK: - Shared Image Export & Clipboard Helper (Reusable Fixed Temp Path)

@MainActor
public enum HCChatImageShareHelper {
    /// Copies raw image bytes onto the system clipboard (UIKit `UIPasteboard` / AppKit `NSPasteboard`).
    @discardableResult
    public static func copyImageDataToPasteboard(_ data: Data) -> Bool {
        #if canImport(UIKit)
        guard let image = UIImage(data: data) else { return false }
        UIPasteboard.general.image = image
        return true
        #elseif canImport(AppKit)
        guard let image = NSImage(data: data) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([image])
        #else
        return false
        #endif
    }

    /// Produces a deterministic, collision-resistant filename scoped to the exact message + attachment identity
    /// (SHA-256 prefix) so two different messages' attachment #0 can never overwrite each other.
    public nonisolated static func contentScopedFileName(identity: String, ext: String) -> String {
        let digest = SHA256.hash(data: Data(identity.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let base = "HappyClaw-\(hex)"
        return HCTransferableFilename.sanitizeBase(base, fallback: base, extension: ext)
    }
}
