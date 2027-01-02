import Foundation
import HappyClawCore
import HappyClawSession
import ImageIO

/// Account-scoped disk LRU persistence and 3-step exponential-backoff transient retry helpers for
/// `MarkdownImageStore` remote images.
public extension MarkdownImageStore {
    /// Lightweight off-main validation confirming raw remote bytes represent a real, decodable
    /// raster image (positive pixel dimensions + decodable tiny thumbnail) before persisting to
    /// account disk LRU so HTML error pages or corrupt payloads never poison the disk cache.
    nonisolated static func isDecodableImageData(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= byteLimit else { return false }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0,
              height > 0 else {
            return false
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: 16,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) != nil
    }
    /// Default 3-step exponential backoff delays for transient remote image download failures.
    nonisolated static let defaultRemoteRetryDelays: [Duration] = [
        .milliseconds(250),
        .milliseconds(750),
        .milliseconds(2_000),
    ]

    /// Binds (or replaces) the account-isolated disk LRU cache for approved remote images.
    func bindRemoteDiskCache(_ diskCache: HCRemoteImageDiskCache?) {
        remoteDiskCache = diskCache
    }

    /// Currently bound account-scoped remote image disk cache (if any).
    var boundRemoteDiskCache: HCRemoteImageDiskCache? {
        remoteDiskCache
    }

    /// Non-blocking O(1) memory-index check against the bound account disk LRU so SwiftUI's
    /// main-thread `firstFrame` never scans the filesystem or blocks on disk I/O.
    func hasDiskCachedRemoteImage(for url: URL) -> Bool {
        remoteDiskCache?.containsInMemoryIndex(url: url) == true
    }

    /// Unified non-blocking gate check across memory byte cache and warmed account disk LRU index.
    func hasCachedBytes(forRemote url: URL) -> Bool {
        cachedData(forKey: Self.remoteCacheKey(url)) != nil || hasDiskCachedRemoteImage(for: url)
    }

    /// Whether a bound disk cache exists whose index has not finished warming yet.
    var hasUnwarmedRemoteDiskCache: Bool {
        guard let diskCache = remoteDiskCache else { return false }
        return !diskCache.isIndexWarmed
    }

    /// Cache-only remote image loader (memory + account disk LRU off-main) that NEVER touches the
    /// network. Used when `remoteApproved == false` so relaunch/memory-warning restoration never
    /// falls back to unconsented network requests if a disk entry vanished.
    func loadCachedRemoteImageOnly(_ url: URL) async -> Data? {
        let key = Self.remoteCacheKey(url)
        if let hit = cachedData(forKey: key) {
            return hit
        }
        guard Self.allowsRemoteURL(url), let diskCache = remoteDiskCache else { return nil }
        let startGen = resetGeneration
        let diskData = await OffMainWork.run(priority: .userInitiated) { () -> Data? in
            guard let raw = diskCache.load(for: url) else { return nil }
            guard MarkdownImageStore.isDecodableImageData(raw) else {
                diskCache.remove(for: url)
                return nil
            }
            return raw
        }
        guard let diskData, !diskData.isEmpty, diskData.count <= Self.byteLimit,
              !Task.isCancelled, resetGeneration == startGen else {
            return nil
        }
        cache.setObject(diskData as NSData, forKey: key as NSString, cost: diskData.count)
        return diskData
    }

    /// Explicit allowlist of transient `URLError` codes eligible for exponential-backoff retry.
    /// TLS/certificate failures, ATS rejections, bad URLs, and cancellations fail permanently.
    nonisolated static func isRetryableTransportError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .resourceUnavailable,
             .cannotLoadFromNetwork:
            return true
        default:
            return false
        }
    }

    /// Clears this account's on-disk remote image cache safely (used on sign-out / account switch).
    func clearRemoteDiskCache() {
        let diskCache = remoteDiskCache
        guard let diskCache else { return }
        diskCache.removeAll()
    }

    /// Clears in-memory caches and optionally wipes the bound account's remote image disk cache.
    func resetAll(clearDisk: Bool) {
        resetAll()
        if clearDisk {
            clearRemoteDiskCache()
        }
    }

    /// Result of a single anonymous remote image fetch distinguishing transient failures from
    /// deterministic rejections (4xx, invalid MIME/scheme, oversized payload, disallowed redirect).
    enum RemoteFetchOutcome: Sendable {
        case data(Data)
        case transientFailure
        case permanentFailure
    }

    /// Default anonymous https fetch returning retry classification.
    nonisolated static func fetchRemoteWithClassification(_ url: URL) async -> RemoteFetchOutcome {
        guard allowsRemoteURL(url) else { return .permanentFailure }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.setValue("HappyClaw-Image", forHTTPHeaderField: "User-Agent")
        let fetch = RemoteFetch()
        if let data = await fetch.run(request) {
            return .data(data)
        }
        return fetch.isRetryableFailure ? .transientFailure : .permanentFailure
    }

    /// Classifies an HTTP status code when `acceptsRemoteResponse` rejects a response:
    /// 408 / 429 / 5xx are transient and eligible for retry; other 4xx/3xx are permanent.
    nonisolated static func isRetryableRejectedResponse(_ response: URLResponse) -> Bool {
        guard response.url?.scheme?.lowercased() == "https",
              let http = response as? HTTPURLResponse else {
            return false
        }
        if http.statusCode == 408 || http.statusCode == 429 { return true }
        return (500..<600).contains(http.statusCode)
    }

    /// Executes an approved remote image load: memory cache -> account disk LRU -> up to
    /// `remoteRetryDelays.count` exponential-backoff retries on transient failures -> persist to disk.
    internal func fetchRemoteImageWithDiskAndRetry(
        _ url: URL,
        key: String,
        startGen: UInt64,
        scope: AccountTaskScope
    ) async -> CachedDownloadResult? {
        if let hit = cachedData(forKey: key) {
            return CachedDownloadResult(data: hit, cacheable: true)
        }
        guard Self.allowsRemoteURL(url) else { return nil }

        if let diskCache = remoteDiskCache {
            let diskData = await OffMainWork.run(priority: .userInitiated) { () -> Data? in
                guard let raw = diskCache.load(for: url) else { return nil }
                guard MarkdownImageStore.isDecodableImageData(raw) else {
                    diskCache.remove(for: url)
                    return nil
                }
                return raw
            }
            if let diskData, !diskData.isEmpty, diskData.count <= Self.byteLimit {
                guard !Task.isCancelled, resetGeneration == startGen, scope.isActive else { return nil }
                cache.setObject(diskData as NSData, forKey: key as NSString, cost: diskData.count)
                return CachedDownloadResult(data: diskData, cacheable: true)
            }
        }

        guard let fetched = await performRemoteFetchWithBackoff(url: url, startGen: startGen, scope: scope),
              !fetched.isEmpty, fetched.count <= Self.byteLimit,
              !Task.isCancelled, resetGeneration == startGen, scope.isActive else {
            return nil
        }

        if let diskCache = remoteDiskCache {
            let expectedGen = resetGeneration
            let persisted = await OffMainWork.run(priority: .utility) { () -> Bool in
                guard MarkdownImageStore.isDecodableImageData(fetched) else { return false }
                return diskCache.store(fetched, for: url)
            }
            guard !Task.isCancelled, resetGeneration == expectedGen, scope.isActive else {
                if persisted {
                    await OffMainWork.run(priority: .utility) {
                        diskCache.remove(for: url)
                    }
                }
                return nil
            }
            if persisted {
                cache.setObject(fetched as NSData, forKey: key as NSString, cost: fetched.count)
            }
            return CachedDownloadResult(data: fetched, cacheable: persisted)
        }

        cache.setObject(fetched as NSData, forKey: key as NSString, cost: fetched.count)
        return CachedDownloadResult(data: fetched, cacheable: true)
    }

    private func performRemoteFetchWithBackoff(
        url: URL,
        startGen: UInt64,
        scope: AccountTaskScope
    ) async -> Data? {
        let totalAttempts = 1 + remoteRetryDelays.count
        for attempt in 0..<totalAttempts {
            guard !Task.isCancelled, resetGeneration == startGen, scope.isActive else { return nil }
            let outcome = await remoteOutcomeFetcher(url)
            switch outcome {
            case let .data(data):
                return data
            case .permanentFailure:
                return nil
            case .transientFailure:
                guard attempt < remoteRetryDelays.count else { return nil }
                let delay = remoteRetryDelays[attempt]
                do {
                    try await retryClock.sleep(for: delay)
                } catch {
                    return nil
                }
            }
        }
        return nil
    }
}
