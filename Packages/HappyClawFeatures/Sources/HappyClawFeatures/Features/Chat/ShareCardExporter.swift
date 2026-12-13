import CoreGraphics
import Foundation
import SwiftUI
import HappyClawCore
import HappyClawSession

/// Encodes band after band off the main actor while the next band is drawn on it.
actor HCShareCardPNGWriter {
    private let encoder: HCStreamingPNGEncoder

    init(width: Int, height: Int) throws {
        encoder = try HCStreamingPNGEncoder(width: width, height: height)
    }

    func append(_ pixels: Data, bytesPerRow: Int, rows: Int) throws {
        try pixels.withUnsafeBytes { try encoder.append(pixels: $0, bytesPerRow: bytesPerRow, rows: rows) }
    }

    func finish() throws -> Data { try encoder.finish() }
}

/// Draws a share card into a PNG a band of rows at a time: no step holds a bitmap of the whole
/// image, so a long reply exports whole instead of being cut at a fixed height.
@MainActor
enum HCShareCardExporter {
    enum Failure: Error, Equatable {
        case emptyCard
        case bitmap
    }

    struct Result {
        let png: Data
        let plan: HCShareCardLayout.Plan
        /// The card's size in points.
        let size: CGSize
    }

    /// Exports `document`; bands are checked for cancellation between them.
    static func export(_ document: HCShareCardDocument,
                       maxPixels: CGFloat = HCShareCardLayout.maxImagePixels,
                       bandBudget: Int = HCShareCardLayout.bandPixelBudget) async throws -> Result {
        let renderer = ImageRenderer(content: HCShareCardView(document: document))
        renderer.proposedSize = ProposedViewSize(width: document.cardWidth, height: nil)
        // Text lines snap to the pixel grid, so the height depends on the scale: measure at the
        // scale the card is drawn at, or the bands would be offset from what is drawn.
        let preferred = HCShareCardLayout.preferredScale(document.style)
        var size = measure(renderer, scale: preferred)
        guard size.width >= 1, size.height >= 1 else { throw Failure.emptyCard }
        var plan = HCShareCardLayout.plan(size: size, style: document.style, maxPixels: maxPixels, bandBudget: bandBudget)
        if plan.scale != preferred {
            size = measure(renderer, scale: plan.scale)
            plan = HCShareCardLayout.plan(size: size, scale: plan.scale, bandBudget: bandBudget)
        }
        let writer = try HCShareCardPNGWriter(width: plan.pixelWidth, height: plan.pixelHeight)
        let token = document.theme.tokens.groupedBackground
        let backdrop = CGColor(srgbRed: token.red, green: token.green, blue: token.blue, alpha: 1)
        for band in plan.bands {
            try Task.checkCancellation()
            let pixels = try drawBand(band, of: renderer, plan: plan, backdrop: backdrop)
            try await writer.append(pixels, bytesPerRow: plan.pixelWidth * 4, rows: band.rows)
        }
        return Result(png: try await writer.finish(), plan: plan, size: size)
    }

    private static func measure(_ renderer: ImageRenderer<HCShareCardView>, scale: CGFloat) -> CGSize {
        renderer.scale = scale
        var size = CGSize.zero
        renderer.render(rasterizationScale: scale) { measured, _ in size = measured }
        return size
    }

    /// Draws rows `band.top ..< band.top + band.rows` of the card into RGBX bytes, top row first.
    private static func drawBand(_ band: HCShareCardLayout.Band, of renderer: ImageRenderer<HCShareCardView>,
                                 plan: HCShareCardLayout.Plan, backdrop: CGColor) throws -> Data {
        let bytesPerRow = plan.pixelWidth * 4
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: plan.pixelWidth, height: band.rows, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw Failure.bitmap
        }
        context.setFillColor(backdrop)
        context.fill(CGRect(x: 0, y: 0, width: plan.pixelWidth, height: band.rows))
        // Clipped to the band, so drawing skips everything above and below it.
        context.clip(to: CGRect(x: 0, y: 0, width: plan.pixelWidth, height: band.rows))
        renderer.render(rasterizationScale: plan.scale) { size, draw in
            // The view draws y-up over 0...height points; shift so this band's rows land in the
            // context, measured from the top of the height it is drawn at.
            context.translateBy(x: 0, y: -(size.height * plan.scale - CGFloat(band.top + band.rows)))
            context.scaleBy(x: plan.scale, y: plan.scale)
            draw(context)
        }
        guard let data = context.data else { throw Failure.bitmap }
        return Data(bytes: data, count: bytesPerRow * band.rows)
    }
}

/// Loads a reply's images for the card the way the chat does, before it is drawn.
@MainActor
enum HCShareCardImageLoader {
    /// Longest wait for all images; a slower one is drawn as a placeholder.
    static let timeout: Duration = .seconds(8)

    /// Every image block of `blocks`, loaded or with the reason it is not.
    static func load(blocks: [MarkdownBlock], sessionKey: String?, store: AppStore) async -> [Int: HCShareCardImage] {
        let requests = blocks.compactMap { block -> (Int, MarkdownImageSource)? in
            if case .image(let id, _, let source) = block { return (id, source) }
            return nil
        }
        guard !requests.isEmpty else { return [:] }
        guard let images = store.accountSession?.markdownImageStore else {
            return Dictionary(requests.map { ($0.0, HCShareCardImage.unavailable("图片无法加载")) }, uniquingKeysWith: { _, latest in latest })
        }
        // One task per image, all cancelled at the deadline or when the sheet goes away.
        let tasks = requests.map { id, source in
            (id, Task { await load(source, sessionKey: sessionKey, images: images, store: store) })
        }
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            for (_, task) in tasks { task.cancel() }
        }
        var result: [Int: HCShareCardImage] = [:]
        await withTaskCancellationHandler {
            for (id, task) in tasks { result[id] = await task.value }
        } onCancel: {
            for (_, task) in tasks { task.cancel() }
        }
        watchdog.cancel()
        return result
    }

    private static func load(_ source: MarkdownImageSource, sessionKey: String?,
                             images: MarkdownImageStore, store: AppStore) async -> HCShareCardImage {
        let slot = slotKey(source, sessionKey: sessionKey)
        if let hit = images.decoded(forKey: slot) { return .bitmap(hit.bitmap.cgImage) }
        var cachedBytes = false
        if case .remote(let url) = source { cachedBytes = images.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) != nil }
        // A remote image is fetched only if the reader already loaded it in this account session.
        if let reason = blockedReason(MarkdownImageStore.loadGate(source, remoteApproved: false,
                                                                  hasDecoded: false, hasCachedBytes: cachedBytes)) {
            return .unavailable(reason)
        }
        guard let data = await images.load(source, sessionKey: sessionKey, for: store) else {
            return .unavailable(Task.isCancelled ? "图片加载超时" : "图片无法加载")
        }
        let bitmap = await OffMainWork.run(priority: .userInitiated) {
            ChatImageCodec.bitmap(from: data, cacheKey: nil, maxDimension: 2048)
        }
        guard !Task.isCancelled else { return .unavailable("图片加载超时") }
        guard let bitmap else { return .unavailable("图片格式不受支持") }
        images.storeDecoded(.init(data: data, bitmap: bitmap), forKey: slot)
        return .bitmap(bitmap.cgImage)
    }

    /// Why an image is not loaded for the card, or nil when it may be.
    nonisolated static func blockedReason(_ gate: MarkdownImageStore.LoadGate) -> String? {
        switch gate {
        case .proceed: nil
        case .askConsent(let host): "外部图片未在对话中加载 · " + host
        case .unsupported(let reason): reason
        }
    }

    /// The chat row's cache slot for this image (session + source), so a shown image is reused.
    nonisolated static func slotKey(_ source: MarkdownImageSource, sessionKey: String?) -> String {
        let identity = switch source {
        case .remote(let url): url.absoluteString
        case .workspace(let path): "workspace:" + path
        }
        return (sessionKey ?? "") + "|" + identity
    }
}
