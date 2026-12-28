import CoreGraphics
import Foundation
import SwiftUI
import HappyClawCore
import HappyClawSession
import HappyClawFeatureSupport

/// Encodes band after band off the main actor while the next band is drawn on it.
public actor HCShareCardPNGWriter {
    private let encoder: HCStreamingPNGEncoder

    public init(width: Int, height: Int) throws {
        encoder = try HCStreamingPNGEncoder(width: width, height: height)
    }

    public func append(_ pixels: Data, bytesPerRow: Int, rows: Int) throws {
        try pixels.withUnsafeBytes { try encoder.append(pixels: $0, bytesPerRow: bytesPerRow, rows: rows) }
    }

    public func finish() throws -> Data { try encoder.finish() }
}

/// Draws a share card into a PNG a band of rows at a time: no step holds a bitmap of the whole
/// image, so a long reply exports whole instead of being cut at a fixed height.
@MainActor
public enum HCShareCardExporter {
    public enum Failure: Error, Equatable {
        case emptyCard
        case bitmap
    }

    public struct Result: Sendable {
        public let png: Data
        public let plan: HCShareCardLayout.Plan
        /// The card's size in points.
        public let size: CGSize
    }

    /// Exports `document`; cancellation is checked before each band is drawn.
    ///
    /// One band is encoded while the next is drawn, so at most two bands of pixels are alive.
    /// `onBandDrawn` is told each band's index once its pixels are drawn.
    public static func export(_ document: HCShareCardDocument,
                       maxPixels: CGFloat = HCShareCardLayout.maxImagePixels,
                       bandBudget: Int = HCShareCardLayout.bandPixelBudget,
                       onBandDrawn: ((Int) -> Void)? = nil) async throws -> Result {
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
        let bytesPerRow = plan.pixelWidth * 4
        // The band being encoded; awaited before the next one is handed over.
        var encoding: Task<Void, Error>?
        do {
            for (index, band) in plan.bands.enumerated() {
                try Task.checkCancellation()
                let pixels = try drawBand(band, of: renderer, plan: plan, backdrop: backdrop)
                onBandDrawn?(index)
                try await encoding?.value
                encoding = Task { try await writer.append(pixels, bytesPerRow: bytesPerRow, rows: band.rows) }
            }
            try await encoding?.value
        } catch {
            encoding?.cancel()
            throw error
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
    /// The returned data owns the bitmap the context drew into; nothing is copied.
    private static func drawBand(_ band: HCShareCardLayout.Band, of renderer: ImageRenderer<HCShareCardView>,
                                 plan: HCShareCardLayout.Plan, backdrop: CGColor) throws -> Data {
        let bytesPerRow = plan.pixelWidth * 4
        let byteCount = bytesPerRow * band.rows
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: buffer, width: plan.pixelWidth, height: band.rows, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            buffer.deallocate()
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
        context.flush()
        return Data(bytesNoCopy: buffer, count: byteCount, deallocator: .custom { pointer, _ in pointer.deallocate() })
    }
}

/// Loads a reply's images for the card the way the chat does, before it is drawn.
@MainActor
public enum HCShareCardImageLoader {
    /// Longest wait for all images; a slower one is drawn as a placeholder.
    public static let timeout: Duration = .seconds(8)
    public static let timedOutReason = "图片加载超时"
    public static let failedReason = "图片无法加载"

    /// Every image block of `blocks`, loaded or with the reason it is not.
    public static func load(
        blocks: [MarkdownBlock],
        sessionKey: String?,
        images: MarkdownImageStore?,
        fetch: @escaping @MainActor (MarkdownImageSource, String?) async -> Data?
    ) async -> [Int: HCShareCardImage] {
        let requests = blocks.compactMap { block -> (id: Int, source: MarkdownImageSource)? in
            if case .image(let id, _, let source) = block { return (id, source) }
            return nil
        }
        guard !requests.isEmpty else { return [:] }
        guard let images else {
            return Dictionary(requests.map { ($0.id, HCShareCardImage.unavailable(failedReason)) }, uniquingKeysWith: { _, latest in latest })
        }
        return await load(requests, timeout: timeout) { source in
            await load(source, sessionKey: sessionKey, images: images, fetch: fetch)
        }
    }

    public static func loadWithPolicy(
        blocks: [MarkdownBlock],
        sessionKey: String?,
        images: MarkdownImageStore?,
        fetch: @escaping @MainActor (MarkdownImageSource, String?) async -> MarkdownImageStore.CachedDownloadResult?
    ) async -> [Int: HCShareCardImage] {
        let requests = blocks.compactMap { block -> (id: Int, source: MarkdownImageSource)? in
            if case .image(let id, _, let source) = block { return (id, source) }
            return nil
        }
        guard !requests.isEmpty else { return [:] }
        guard let images else {
            return Dictionary(requests.map { ($0.id, HCShareCardImage.unavailable(failedReason)) }, uniquingKeysWith: { _, latest in latest })
        }
        return await load(requests, timeout: timeout) { source in
            await loadWithPolicy(source, sessionKey: sessionKey, images: images, fetch: fetch)
        }
    }

    /// Runs `loadOne` for every request at once and waits at most `timeout` for all of them. An
    /// image whose load was cancelled (by the deadline or because the caller went away) and did
    /// not produce a bitmap is reported as timed out.
    public static func load(_ requests: [(id: Int, source: MarkdownImageSource)], timeout: Duration,
                     loadOne: @escaping @MainActor (MarkdownImageSource) async -> HCShareCardImage) async -> [Int: HCShareCardImage] {
        // One task per image, all cancelled at the deadline or when the caller is cancelled.
        let tasks = requests.map { request in (request.id, Task { await loadOne(request.source) }) }
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            for (_, task) in tasks { task.cancel() }
        }
        var result: [Int: HCShareCardImage] = [:]
        await withTaskCancellationHandler {
            for (id, task) in tasks {
                let image = await task.value
                if task.isCancelled, case .unavailable = image {
                    result[id] = .unavailable(timedOutReason)
                } else {
                    result[id] = image
                }
            }
        } onCancel: {
            for (_, task) in tasks { task.cancel() }
        }
        watchdog.cancel()
        return result
    }

    /// `load()`'s images, or nil when the calling task was cancelled meanwhile: a cancelled load
    /// reports every image as timed out, and those placeholders must not be kept for the next
    /// layout.
    public static func loadUnlessCancelled(_ load: () async -> [Int: HCShareCardImage]) async -> [Int: HCShareCardImage]? {
        let images = await load()
        return Task.isCancelled ? nil : images
    }

    public static func load(
        _ source: MarkdownImageSource,
        sessionKey: String?,
        images: MarkdownImageStore,
        fetch: @escaping @MainActor (MarkdownImageSource, String?) async -> Data?
    ) async -> HCShareCardImage {
        await loadWithPolicy(source, sessionKey: sessionKey, images: images) { src, key in
            guard let data = await fetch(src, key) else { return nil }
            return MarkdownImageStore.CachedDownloadResult(data: data, cacheable: true)
        }
    }

    public static func loadWithPolicy(
        _ source: MarkdownImageSource,
        sessionKey: String?,
        images: MarkdownImageStore,
        fetch: @escaping @MainActor (MarkdownImageSource, String?) async -> MarkdownImageStore.CachedDownloadResult?
    ) async -> HCShareCardImage {
        let slot = slotKey(source, sessionKey: sessionKey)
        if let hit = images.decoded(forKey: slot) { return .bitmap(hit.bitmap.cgImage) }
        var cachedBytes = false
        if case .remote(let url) = source { cachedBytes = images.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) != nil }
        // A remote image is fetched only if the reader already loaded it in this account session.
        if let reason = blockedReason(MarkdownImageStore.loadGate(source, remoteApproved: false,
                                                                  hasDecoded: false, hasCachedBytes: cachedBytes)) {
            return .unavailable(reason)
        }
        let resetGen = images.resetGeneration
        guard let fetched = await fetch(source, sessionKey) else {
            return .unavailable(Task.isCancelled ? timedOutReason : failedReason)
        }
        guard images.resetGeneration == resetGen else { return .unavailable(failedReason) }
        if !fetched.cacheable {
            images.evictDecoded(forKey: slot)
        }
        let data = fetched.data
        let bitmap = await OffMainWork.run(priority: .userInitiated) {
            ChatImageCodec.bitmap(from: data, cacheKey: nil, maxDimension: 2048)
        }
        guard !Task.isCancelled, images.resetGeneration == resetGen else { return .unavailable(timedOutReason) }
        guard let bitmap else { return .unavailable("图片格式不受支持") }
        if fetched.cacheable {
            images.storeDecoded(.init(data: data, bitmap: bitmap), forKey: slot, expectedResetGeneration: resetGen)
        }
        return .bitmap(bitmap.cgImage)
    }

    /// Why an image is not loaded for the card, or nil when it may be.
    public nonisolated static func blockedReason(_ gate: MarkdownImageStore.LoadGate) -> String? {
        switch gate {
        case .proceed: nil
        case .askConsent(let host): "外部图片未在对话中加载 · " + host
        case .unsupported(let reason): reason
        }
    }

    /// The chat row's cache slot for this image (session + source), so a shown image is reused.
    public nonisolated static func slotKey(_ source: MarkdownImageSource, sessionKey: String?) -> String {
        let identity = switch source {
        case .remote(let url): url.absoluteString
        case .workspace(let path): "workspace:" + path
        }
        return (sessionKey ?? "") + "|" + identity
    }
}

/// Pre-renders Mermaid code blocks for static share cards (`ImageRenderer` draws one frame synchronously).
/// Replies without Mermaid blocks return immediately with zero WebKit overhead; failures or timeouts
/// omit the block's entry so `HCShareCardBlock` falls back cleanly to `"mermaid · 源码"`.
@MainActor
public enum HCShareCardMermaidLoader {
    /// Overall budget for pre-rendering all Mermaid blocks in a share card.
    public static let timeout: Duration = .seconds(10)
    public static let fontSize: CGFloat = 13
    public static let renderScale: CGFloat = 2.0

    public struct Request: Sendable, Equatable {
        public let id: Int
        public let source: String

        public init(id: Int, source: String) {
            self.id = id
            self.source = source
        }
    }

    public static func mermaidRequests(in blocks: [MarkdownBlock]) -> [Request] {
        blocks.compactMap { block in
            if case let .codeBlock(id, language, code) = block,
               HCMermaidParser.isMermaidLanguage(language) {
                return Request(id: id, source: code)
            }
            return nil
        }
    }

    public static func load(
        blocks: [MarkdownBlock],
        theme: HCShareCardTheme,
        style: HCShareCardLayout.Style,
        renderer: HCMermaidRenderer = .shared,
        timeout: Duration = timeout,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> [Int: HCMermaidRenderedDiagram] {
        let requests = mermaidRequests(in: blocks)
        guard !requests.isEmpty else { return [:] }
        let mermaidTheme = HCMermaidTheme.from(tokens: theme.tokens)
        let targetWidth = max(600, min(HCMermaidRenderer.defaultMaxWidth, HCShareCardLayout.widestCard(style) * 1.25))
        return await load(requests, timeout: timeout, sleep: sleep) { source in
            try? await renderer.render(
                source: source,
                theme: mermaidTheme,
                maxWidth: targetWidth,
                fontSize: fontSize,
                scale: renderScale,
                cancellable: true
            )
        }
    }

    public static func load(
        _ requests: [Request],
        timeout: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        renderOne: @escaping @MainActor (String) async -> HCMermaidRenderedDiagram?
    ) async -> [Int: HCMermaidRenderedDiagram] {
        guard !requests.isEmpty else { return [:] }
        let tasks = requests.map { req in (req.id, Task { await renderOne(req.source) }) }
        let watchdog = Task {
            do {
                try await sleep(timeout)
            } catch {
                return
            }
            for (_, task) in tasks { task.cancel() }
        }
        var result: [Int: HCMermaidRenderedDiagram] = [:]
        await withTaskCancellationHandler {
            for (id, task) in tasks {
                if let diagram = await task.value {
                    result[id] = diagram
                }
            }
        } onCancel: {
            for (_, task) in tasks { task.cancel() }
        }
        watchdog.cancel()
        return result
    }

    public static func loadUnlessCancelled(_ load: () async -> [Int: HCMermaidRenderedDiagram]) async -> [Int: HCMermaidRenderedDiagram]? {
        let rendered = await load()
        return Task.isCancelled ? nil : rendered
    }
}
