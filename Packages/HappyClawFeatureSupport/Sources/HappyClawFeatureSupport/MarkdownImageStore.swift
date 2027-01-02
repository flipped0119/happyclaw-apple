import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

/// Account-scoped loader and bounded byte cache for images referenced from Markdown
/// (owned by `AccountSession`, so cached bytes never outlive or cross accounts).
@MainActor
public final class MarkdownImageStore {
    public nonisolated static let byteLimit = 25 * 1024 * 1024

    public typealias RemoteFetcher = @Sendable (URL) async -> Data?
    public typealias RemoteOutcomeFetcher = @Sendable (URL) async -> RemoteFetchOutcome
    public typealias WorkspaceFetcher = @Sendable (WorkspaceContext, String) async -> Data?
    internal let remoteOutcomeFetcher: RemoteOutcomeFetcher
    private let workspaceFetcher: WorkspaceFetcher
    private let now: @MainActor () -> Date
    internal var remoteDiskCache: HCRemoteImageDiskCache?
    internal let remoteRetryDelays: [Duration]
    internal let retryClock: any Clock<Duration>
    #if canImport(UIKit)
    private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?
    #endif

    /// Fetchers are injectable so sharing, cancellation and caching are testable without a network.
    public init(
        remoteFetcher: RemoteFetcher? = nil,
        workspaceFetcher: @escaping WorkspaceFetcher = { workspace, path in
            await MarkdownImageStore.boundedWorkspaceFetch(
                size: {
                    try? await workspace.client.workspaceFileSize(
                        workspaceJid: workspace.workspaceJid, sessionId: workspace.sessionId, path: path)
                },
                download: {
                    if let cachedDownload = workspace.cachedDownload {
                        return try? await cachedDownload(workspace.workspaceJid, workspace.sessionId, path).data
                    }
                    return try? await workspace.client.downloadWorkspaceFile(
                        workspaceJid: workspace.workspaceJid, sessionId: workspace.sessionId, path: path)
                })
        },
        now: @escaping @MainActor () -> Date = { Date() },
        remoteDiskCache: HCRemoteImageDiskCache? = nil,
        remoteRetryDelays: [Duration] = MarkdownImageStore.defaultRemoteRetryDelays,
        retryClock: any Clock<Duration> = ContinuousClock(),
        remoteOutcomeFetcher: RemoteOutcomeFetcher? = nil
    ) {
        if let remoteOutcomeFetcher {
            self.remoteOutcomeFetcher = remoteOutcomeFetcher
        } else if let remoteFetcher {
            self.remoteOutcomeFetcher = { url in
                if let data = await remoteFetcher(url) {
                    return .data(data)
                }
                return .transientFailure
            }
        } else {
            self.remoteOutcomeFetcher = { await MarkdownImageStore.fetchRemoteWithClassification($0) }
        }
        self.workspaceFetcher = workspaceFetcher
        self.now = now
        self.remoteDiskCache = remoteDiskCache
        self.remoteRetryDelays = remoteRetryDelays
        self.retryClock = retryClock
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clearMemoryCaches()
            }
        }
        #endif
    }

    deinit {
        #if canImport(UIKit)
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        #endif
    }

    public struct CachedDownloadResult: Sendable, Equatable {
        public let data: Data
        public let cacheable: Bool

        public init(data: Data, cacheable: Bool = true) {
            self.data = data
            self.cacheable = cacheable
        }
    }

    /// Where a workspace-relative image path is resolved: the session the message belongs to.
    public struct WorkspaceContext: Sendable {
        public typealias CachedDownload = @Sendable (_ workspaceJid: String, _ sessionId: String?, _ path: String) async throws -> CachedDownloadResult

        public let client: HappyClawAPIClient
        public let workspaceJid: String
        public let sessionId: String?
        public let cachedDownload: CachedDownload?

        public init(
            client: HappyClawAPIClient,
            workspaceJid: String,
            sessionId: String?,
            cachedDownload: CachedDownload? = nil
        ) {
            self.client = client
            self.workspaceJid = workspaceJid
            self.sessionId = sessionId
            self.cachedDownload = cachedDownload
        }
    }

    internal let cache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 60
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    /// Workspace bytes are cached briefly so scrolling a row back into view does not refetch,
    /// yet a file the agent overwrites shows up again within `workspaceTTL`.
    public static let workspaceTTL: TimeInterval = 60
    private var workspaceFetchedAt: [String: Date] = [:]

    private func pruneWorkspaceStamps(now: Date) {
        workspaceFetchedAt = workspaceFetchedAt.filter { now.timeIntervalSince($0.value) < Self.workspaceTTL }
    }

    /// Last decoded image per rendered slot (session + source), so a recycled row restores its
    /// bitmap synchronously instead of flashing the placeholder and changing height.
    /// Carries precomputed SHA-256 `fingerprint` and `isAnimated` flag calculated off the main actor.
    public final class Decoded: @unchecked Sendable {
        public let data: Data
        public let bitmap: ChatBitmap
        public let fingerprint: String
        public let isAnimated: Bool

        public init(data: Data, bitmap: ChatBitmap, fingerprint: String? = nil, isAnimated: Bool = false) {
            self.data = data
            self.bitmap = bitmap
            self.fingerprint = fingerprint ?? FileETagDiskCache.digest(data)
            self.isAnimated = isAnimated
        }

        /// Computes SHA-256 fingerprint and animated-image header detection off the main actor
        /// alongside bitmap decoding so `@MainActor` `storeDecoded` and SwiftUI `body` stay O(1).
        public nonisolated static func makeOffMain(data: Data, bitmap: ChatBitmap) -> Decoded {
            let fingerprint = FileETagDiskCache.digest(data)
            let animated = MarkdownImageStore.detectAnimatedImage(data)
            return Decoded(data: data, bitmap: bitmap, fingerprint: fingerprint, isAnimated: animated)
        }
    }

    /// Maximum pixels per animation frame (4M = ~16 MB RGBA) decoded on demand to prevent OOM.
    public nonisolated static let maximumAnimatedFramePixels = 4_194_304

    /// Uniform type identifiers that can carry timed animation frames.
    public nonisolated static let supportedAnimatedTypeIdentifiers: Set<String> = [
        "com.compuserve.gif",
        "org.webmproject.webp",
        "public.png",
    ]

    /// Pure header-only detection for animated GIF / WebP / APNG within the 4M-pixel budget.
    /// Safe to run off the main actor alongside image decoding.
    public nonisolated static func detectAnimatedImage(_ data: Data) -> Bool {
        guard hasAnimatedCandidateHeader(data),
              let source = CGImageSourceCreateWithData(
                  data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              let type = CGImageSourceGetType(source) as String?,
              supportedAnimatedTypeIdentifiers.contains(type),
              CGImageSourceGetCount(source) > 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0,
              height > 0 else {
            return false
        }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= maximumAnimatedFramePixels
    }

    private nonisolated static func hasAnimatedCandidateHeader(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = [UInt8](data.prefix(12))
        if bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 { return true }
        if bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return true }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return true
        }
        return false
    }

    private let decodedCache: NSCache<NSString, Decoded> = {
        let cache = NSCache<NSString, Decoded>()
        cache.countLimit = 60
        // Each entry holds source bytes plus a bitmap of up to 2048px (~16MB): bound by memory, not count.
        cache.totalCostLimit = 64 * 1024 * 1024  // NSCache also evicts under memory pressure
        return cache
    }()
    /// One shared download and the rows waiting on it. Each waiter holds its own continuation,
    /// so a row that goes away is answered at once instead of waiting for the shared task.
    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<CachedDownloadResult?, Never>]
    }
    private var inFlight: [String: Flight] = [:]
    #if DEBUG
    /// Rows currently waiting on a shared download (test hook).
    public func waiterCount(forRemote url: URL) -> Int { inFlight[Self.remoteCacheKey(url)]?.waiters.count ?? 0 }
    #endif
    public private(set) var resetGeneration: UInt64 = 0
    public func decoded(forKey key: String) -> Decoded? {
        guard let hit = decodedCache.object(forKey: key as NSString) else { return nil }
        if var slot = fingerprintByDecodedKey[key] {
            decodedFingerprintClock &+= 1
            let tick = decodedFingerprintClock
            slot.used = tick
            fingerprintByDecodedKey[key] = slot
            if var bucket = decodedKeysByFingerprint[slot.fingerprint] {
                bucket.used = tick
                decodedKeysByFingerprint[slot.fingerprint] = bucket
            }
        }
        return hit
    }
    public func evictDecoded(forKey key: String) {
        decodedCache.removeObject(forKey: key as NSString)
        if let entry = fingerprintByDecodedKey.removeValue(forKey: key), var bucket = decodedKeysByFingerprint[entry.fingerprint] {
            bucket.keys.remove(key)
            if bucket.keys.isEmpty {
                decodedKeysByFingerprint.removeValue(forKey: entry.fingerprint)
            } else {
                decodedKeysByFingerprint[entry.fingerprint] = bucket
            }
        }
    }
    public func storeDecoded(_ decoded: Decoded, forKey key: String, expectedResetGeneration: UInt64? = nil) {
        if let expectedResetGeneration, expectedResetGeneration != resetGeneration { return }
        let cost = decoded.data.count + decoded.bitmap.cgImage.bytesPerRow * decoded.bitmap.cgImage.height
        decodedCache.setObject(decoded, forKey: key as NSString, cost: cost)
        recordDecodedFingerprint(decoded.fingerprint, forKey: key)
        recordPixelSize(CGSize(width: decoded.bitmap.cgImage.width, height: decoded.bitmap.cgImage.height), forKey: key)
    }

    /// Hard LRU caps on both distinct fingerprints and total slot mappings so long sessions
    /// (including identical bytes loaded across many workspace paths) never grow unbounded.
    public nonisolated static let decodedFingerprintLimit = 256
    public nonisolated static let decodedSlotLimit = 256
    private var decodedKeysByFingerprint: [String: (keys: Set<String>, used: Int)] = [:]
    private var fingerprintByDecodedKey: [String: (fingerprint: String, used: Int)] = [:]
    private var decodedFingerprintClock = 0

    public var decodedFingerprintCount: Int { decodedKeysByFingerprint.count }
    public var decodedSlotMappingCount: Int { fingerprintByDecodedKey.count }

    private func recordDecodedFingerprint(_ fingerprint: String, forKey key: String) {
        if let previous = fingerprintByDecodedKey[key], previous.fingerprint != fingerprint,
           var prevEntry = decodedKeysByFingerprint[previous.fingerprint] {
            prevEntry.keys.remove(key)
            if prevEntry.keys.isEmpty {
                decodedKeysByFingerprint.removeValue(forKey: previous.fingerprint)
            } else {
                decodedKeysByFingerprint[previous.fingerprint] = prevEntry
            }
        }
        decodedFingerprintClock &+= 1
        let tick = decodedFingerprintClock

        if fingerprintByDecodedKey[key] == nil, fingerprintByDecodedKey.count >= Self.decodedSlotLimit {
            let dropSlots = max(1, Self.decodedSlotLimit / 4)
            let staleSlots = fingerprintByDecodedKey.sorted { $0.value.used < $1.value.used }.prefix(dropSlots)
            for (oldKey, oldSlot) in staleSlots {
                fingerprintByDecodedKey.removeValue(forKey: oldKey)
                decodedCache.removeObject(forKey: oldKey as NSString)
                if var bucket = decodedKeysByFingerprint[oldSlot.fingerprint] {
                    bucket.keys.remove(oldKey)
                    if bucket.keys.isEmpty {
                        decodedKeysByFingerprint.removeValue(forKey: oldSlot.fingerprint)
                    } else {
                        decodedKeysByFingerprint[oldSlot.fingerprint] = bucket
                    }
                }
            }
        }

        if var existing = decodedKeysByFingerprint[fingerprint] {
            existing.keys.insert(key)
            existing.used = tick
            decodedKeysByFingerprint[fingerprint] = existing
        } else {
            if decodedKeysByFingerprint.count >= Self.decodedFingerprintLimit {
                let dropCount = max(1, Self.decodedFingerprintLimit / 4)
                let stale = decodedKeysByFingerprint.sorted { $0.value.used < $1.value.used }.prefix(dropCount)
                for (oldFP, oldEntry) in stale {
                    decodedKeysByFingerprint.removeValue(forKey: oldFP)
                    for oldKey in oldEntry.keys where fingerprintByDecodedKey[oldKey]?.fingerprint == oldFP {
                        fingerprintByDecodedKey.removeValue(forKey: oldKey)
                        decodedCache.removeObject(forKey: oldKey as NSString)
                    }
                }
            }
            decodedKeysByFingerprint[fingerprint] = ([key], tick)
        }
        fingerprintByDecodedKey[key] = (fingerprint, tick)
    }

    /// Pixel size of every image decoded for a slot. Outlives the decoded bitmap (a few bytes
    /// each), so a row whose bitmap was evicted still reserves the final height while it reloads.
    private var pixelSizes: [String: CGSize] = [:]
    public nonisolated static let pixelSizeLimit = 1_000
    public func pixelSize(forKey key: String) -> CGSize? { pixelSizes[key] }
    public func recordPixelSize(_ size: CGSize, forKey key: String) {
        guard size.width > 0, size.height > 0 else { return }
        if pixelSizes[key] == nil, pixelSizes.count >= Self.pixelSizeLimit { pixelSizes.removeAll(keepingCapacity: true) }
        pixelSizes[key] = size
    }

    /// What a Markdown image row shows on its first frame, decided without awaiting anything, so
    /// a row LazyVStack rebuilds has its final height at once instead of growing after `.task`.
    public enum FirstFrame {
        case restored(Decoded)
        case askConsent(host: String)
        case unsupported(String)
        /// Loading; `pixelSize` is the last known size of this slot's image, if any.
        case loading(pixelSize: CGSize?)
    }

    public func firstFrame(_ source: MarkdownImageSource, slot: String, remoteApproved: Bool) -> FirstFrame {
        if let hit = decoded(forKey: slot) { return .restored(hit) }
        let cachedBytes: Bool
        if case .remote(let url) = source {
            cachedBytes = hasCachedBytes(forRemote: url)
        } else { cachedBytes = false }
        switch Self.loadGate(source, remoteApproved: remoteApproved, hasDecoded: false, hasCachedBytes: cachedBytes) {
        case .askConsent(let host): return .askConsent(host: host)
        case .unsupported(let reason): return .unsupported(reason)
        case .proceed: return .loading(pixelSize: pixelSize(forKey: slot))
        }
    }

    public func cachedData(forKey key: String) -> Data? { cache.object(forKey: key as NSString) as Data? }

    /// Evicts in-memory raw bytes and decoded bitmaps under OS memory pressure while keeping
    /// lightweight `pixelSizes` hints and active in-flight downloads intact.
    public func clearMemoryCaches() {
        cache.removeAllObjects()
        decodedCache.removeAllObjects()
        workspaceFetchedAt.removeAll()
        decodedKeysByFingerprint.removeAll()
        fingerprintByDecodedKey.removeAll()
    }

    /// Clears all in-memory bytes, decoded bitmaps, size hints, and in-flight downloads
    /// (called on server-side user-ID recreation so a replacement user never sees prior bytes).
    public func resetAll() {
        resetGeneration &+= 1
        let active = inFlight
        inFlight.removeAll()
        for flight in active.values {
            flight.task.cancel()
            for continuation in flight.waiters.values {
                continuation.resume(returning: nil)
            }
        }
        clearMemoryCaches()
        pixelSizes.removeAll()
    }

    /// Delegate for one anonymous remote fetch: appends body chunks as they arrive, cancels the
    /// task once the declared or received size passes `byteLimit`, and refuses any redirect that
    /// leaves https so an https link cannot be bounced to cleartext.
    public final class RemoteFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var continuation: CheckedContinuation<Data?, Never>?
        private var finished = false
        private var result: Data?
        private var redirects = 0
        private var retryableFailure = true

        public var isRetryableFailure: Bool { lock.withLock { retryableFailure } }

        public override init() {
            super.init()
        }

        public func run(_ request: URLRequest) async -> Data? {
            // Remote images never share the account transport: an ephemeral, cookie-less session
            // with no auth middleware, so an attacker-chosen host cannot receive credentials.
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.urlCache = nil
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let task = session.dataTask(with: request)
            // `timeoutInterval` is per-idle-gap; this bounds the whole transfer against a slow drip.
            let deadline = Task { try? await Task.sleep(for: .seconds(60)); task.cancel() }
            defer { deadline.cancel() }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    // A cancel or deadline can finish the fetch before the continuation is stored;
                    // in that case resume at once with the recorded result instead of hanging.
                    let early: Data?? = lock.withLock {
                        if finished { return .some(result) }
                        self.continuation = continuation
                        return nil
                    }
                    if let early { continuation.resume(returning: early) } else { task.resume() }
                }
            } onCancel: { task.cancel() }
        }

        #if DEBUG
        /// Outcome once the fetch has finished: `nil` while running, `.some(nil)` when refused (test hook).
        public var outcome: Data?? { lock.withLock { finished ? .some(result) : nil } }
        #endif

        private func finish(_ result: Data?, retryable: Bool? = nil) {
            let continuation: CheckedContinuation<Data?, Never>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                if let retryable {
                    retryableFailure = retryable
                }
                self.result = result
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: result)
        }

        public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                               completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard MarkdownImageStore.acceptsRemoteResponse(response) else {
                let retryable = MarkdownImageStore.isRetryableRejectedResponse(response)
                finish(nil, retryable: retryable)
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            let tooLarge = lock.withLock {
                guard !finished else { return false }  // chunks racing a cancel are dropped
                data.append(chunk)
                return data.count > MarkdownImageStore.byteLimit
            }
            if tooLarge {
                finish(nil, retryable: false)
                dataTask.cancel()
                lock.withLock { data = Data() }
            }
        }

        public func urlSession(_ session: URLSession, task: URLSessionTask,
                               willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                               completionHandler: @escaping (URLRequest?) -> Void) {
            let count = lock.withLock { redirects += 1; return redirects }
            let allowed = MarkdownImageStore.allowsRemoteRedirect(to: request.url, count: count)
            if !allowed {
                finish(nil, retryable: false)
            }
            completionHandler(allowed ? request : nil)
        }

        public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(nil, retryable: MarkdownImageStore.isRetryableTransportError(error))
            } else {
                finish(lock.withLock { data }, retryable: false)
            }
        }
    }

    /// Whether a remote image response may be read: https, 2xx, `image/*`, within `byteLimit`.
    /// Content-Type is advisory (ImageIO decoding in the view is the real gate); a length of -1
    /// (chunked / unknown) is allowed because the streaming cap still applies.
    public nonisolated static func acceptsRemoteResponse(_ response: URLResponse) -> Bool {
        guard response.url?.scheme?.lowercased() == "https",
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let type = response.mimeType?.lowercased(),
              // Many CDNs serve images as octet-stream; ImageIO decoding is the real content gate.
              type.hasPrefix("image/") || type == "application/octet-stream" else { return false }
        return response.expectedContentLength <= Int64(byteLimit)
    }

    /// Remote images must be https without userinfo (which can disguise the host) and must not
    /// point at this device or a literal private address on the local network.
    // Host names are checked as written; a public name resolving to a private address (DNS rebinding)
    // is not caught here. Remote loads only start after an explicit per-image tap, which bounds that risk.
    public nonisolated static func allowsRemoteURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              var host = url.host()?.lowercased(), !host.isEmpty else { return false }
        while host.hasSuffix(".") { host.removeLast() }                     // `localhost.` is still localhost
        if host.isEmpty || host == "localhost" { return false }
        for suffix in [".localhost", ".local", ".internal", ".home.arpa", ".lan"] where host.hasSuffix(suffix) { return false }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // Parse with the system resolver's own rules so decimal / hex / short forms
        // (`2130706433`, `0x7f000001`, `127.1`) and IPv4-mapped IPv6 cannot slip past.
        var v4 = in_addr()
        if inet_aton(bare, &v4) != 0 { return isPublicIPv4(UInt32(bigEndian: v4.s_addr)) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {
                return isPublicIPv4(UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15]))
            }
            if b[0] == 0x20, b[1] == 0x02 {                                  // 6to4 embeds an IPv4
                return isPublicIPv4(UInt32(b[2]) << 24 | UInt32(b[3]) << 16 | UInt32(b[4]) << 8 | UInt32(b[5]))
            }
            if b[0..<4] == [0x00, 0x64, 0xff, 0x9b], b[4..<12].allSatisfy({ $0 == 0 }) {  // NAT64
                return isPublicIPv4(UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15]))
            }
            if b[0..<15].allSatisfy({ $0 == 0 }) { return false }           // :: and ::1
            if b[0..<12].allSatisfy({ $0 == 0 }) {                           // deprecated IPv4-compatible
                return isPublicIPv4(UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15]))
            }
            if b[0..<4] == [0x20, 0x01, 0x00, 0x00] { return false }         // Teredo hides the real peer
            if b[0..<4] == [0x20, 0x01, 0x0d, 0xb8] { return false }         // 2001:db8::/32 documentation
            if b[0..<6] == [0x00, 0x64, 0xff, 0x9b, 0x00, 0x01] { return false } // 64:ff9b:1::/48 local NAT64
            if b[0] & 0xfe == 0xfc || b[0] == 0xff { return false }          // fc00::/7, multicast
            if b[0] == 0xfe, b[1] & 0x80 == 0x80 { return false }            // fe80::/10, fec0::/10
            return true
        }
        // Names are allowed; a public name resolving to a private address is not detected here.
        return true
    }

    /// Non-public IPv4 blocks as (network, prefix length).
    private nonisolated static let reservedIPv4: [(UInt32, UInt32)] = [
        (0x0000_0000, 8), (0x0A00_0000, 8), (0x6440_0000, 10), (0x7F00_0000, 8), (0xA9FE_0000, 16),
        (0xAC10_0000, 12), (0xC000_0000, 24), (0xC000_0200, 24), (0xC0A8_0000, 16), (0xC612_0000, 15),
        (0xC058_6300, 24), (0xC633_6400, 24), (0xCB00_7100, 24), (0xE000_0000, 3),   // last: multicast and reserved
    ]

    public nonisolated static func isPublicIPv4(_ ip: UInt32) -> Bool {
        !reservedIPv4.contains { net, bits in (ip ^ net) >> (32 - bits) == 0 }
    }

    /// Redirects stay on allowed hosts and stop after 5 hops.
    public nonisolated static func allowsRemoteRedirect(to url: URL?, count: Int) -> Bool {
        guard count <= 5, let url else { return false }
        return allowsRemoteURL(url)
    }

    /// Anonymous https fetch with a hard byte cap, off the main actor.
    public nonisolated static func fetchRemote(_ url: URL) async -> Data? {
        guard allowsRemoteURL(url) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.setValue("HappyClaw-Image", forHTTPHeaderField: "User-Agent")  // no app/OS version to third parties
        return await RemoteFetch().run(request)
    }

    /// Remote images only load after the user asks (they leak IP and read time to the host).
    /// Workspace files are only downloaded when they look like images, so `![](.env)` costs nothing.
    public nonisolated static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif"].contains(ext)
    }

    /// Asks for the file's declared size first and skips files over `byteLimit` without
    /// downloading them; an unknown size (no header, older server) falls back to the download,
    /// whose bytes are still checked against the limit.
    public nonisolated static func boundedWorkspaceFetch(size: @Sendable () async -> Int64?,
                                                         download: @Sendable () async -> Data?) async -> Data? {
        if let declared = await size(), declared > Int64(byteLimit) { return nil }
        guard let data = await download(), data.count <= byteLimit else { return nil }
        return data
    }

    public static func remoteCacheKey(_ url: URL) -> String { "remote:" + url.absoluteString }
    /// One key for both the shared download and the byte cache, so the two never drift apart.
    public static func workspaceCacheKey(_ path: String, _ workspace: WorkspaceContext?) -> String {
        "workspace:" + (workspace?.workspaceJid ?? "") + "#" + (workspace?.sessionId ?? "") + ":" + path
    }

    /// Bytes for a Markdown image: workspace-relative paths go through the authenticated
    /// file-download API; https URLs load anonymously,
    /// streamed with a hard byte cap.
    /// The account's task scope is checked before caching so a closed account never stores late results.
    public func load(_ source: MarkdownImageSource,
                     workspace: WorkspaceContext?,
                     scope: AccountTaskScope) async -> Data? {
        await loadWithPolicy(source, workspace: workspace, scope: scope)?.data
    }

    public func loadWithPolicy(_ source: MarkdownImageSource,
                               workspace: WorkspaceContext?,
                               scope: AccountTaskScope) async -> CachedDownloadResult? {
        let flightKey: String
        switch source {
        case .remote(let url): flightKey = Self.remoteCacheKey(url)
        case .workspace(let path):
            flightKey = Self.workspaceCacheKey(path, workspace)
        }
        // Rows showing the same image share one request instead of each downloading it.
        // A row that goes away is answered with nil at once and taken off the request; the
        // download itself is cancelled once no row is waiting on it.
        let waiter = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CachedDownloadResult?, Never>) in
                if Task.isCancelled { continuation.resume(returning: nil); return }
                if inFlight[flightKey] != nil {
                    inFlight[flightKey]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = Task {
                    let fetched = await self.fetch(source, workspace: workspace, scope: scope)
                    self.complete(flightKey, id: id, result: fetched)
                }
                inFlight[flightKey] = Flight(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.leave(flightKey, waiter: waiter) }
        }
        return Task.isCancelled ? nil : result
    }

    /// Answers one departing row with nil; the last one out cancels the download.
    private func leave(_ key: String, waiter: UUID) {
        guard var flight = inFlight[key], let continuation = flight.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        if flight.waiters.isEmpty {
            inFlight[key] = nil
            flight.task.cancel()
        } else {
            inFlight[key] = flight
        }
    }

    /// Hands the result to every row still waiting; a flight that was abandoned (or replaced) is ignored.
    private func complete(_ key: String, id: UUID, result: CachedDownloadResult?) {
        guard let flight = inFlight[key], flight.id == id else { return }
        inFlight[key] = nil
        for continuation in flight.waiters.values { continuation.resume(returning: result) }
    }

    private func fetch(_ source: MarkdownImageSource,
                       workspace: WorkspaceContext?,
                       scope: AccountTaskScope) async -> CachedDownloadResult? {
        let startGen = resetGeneration
        switch source {
        case .remote(let url):
            // Plain http is not fetched: no TLS for third-party content.
            // Keyed by URL alone: once the user has loaded a URL, other copies of it show without
            // asking again (nothing new is disclosed to that host by reusing the cached bytes).
            let key = Self.remoteCacheKey(url)
            return await fetchRemoteImageWithDiskAndRetry(url, key: key, startGen: startGen, scope: scope)
        case .workspace(let path):
            guard let workspace, Self.isImagePath(path) else { return nil }
            let key = Self.workspaceCacheKey(path, workspace)
            if let at = workspaceFetchedAt[key], now().timeIntervalSince(at) < Self.workspaceTTL,
               let hit = cachedData(forKey: key) { return CachedDownloadResult(data: hit, cacheable: true) }
            // Bytes from the user's own authenticated workspace; oversized files are refused
            // by declared size before download (see `boundedWorkspaceFetch`) and checked again here.
            let fetched: CachedDownloadResult?
            if let cachedDownload = workspace.cachedDownload {
                let declaredSize = try? await workspace.client.workspaceFileSize(
                    workspaceJid: workspace.workspaceJid, sessionId: workspace.sessionId, path: path)
                guard !Task.isCancelled, resetGeneration == startGen else { return nil }
                if let declaredSize, declaredSize > Self.byteLimit { return nil }
                fetched = try? await cachedDownload(workspace.workspaceJid, workspace.sessionId, path)
            } else if let raw = await workspaceFetcher(workspace, path) {
                fetched = CachedDownloadResult(data: raw, cacheable: true)
            } else {
                fetched = nil
            }
            guard let fetched, fetched.data.count <= Self.byteLimit,
                  !Task.isCancelled, resetGeneration == startGen, scope.isActive else { return nil }
            if fetched.cacheable {
                cache.setObject(fetched.data as NSData, forKey: key as NSString, cost: fetched.data.count)
                let stamp = now()
                pruneWorkspaceStamps(now: stamp)
                workspaceFetchedAt[key] = stamp
            } else {
                cache.removeObject(forKey: key as NSString)
                workspaceFetchedAt.removeValue(forKey: key)
                if !decodedKeysByFingerprint.isEmpty {
                    let bytes = fetched.data
                    // Complete no-store invalidation independently of waiter cancellation while awaiting
                    // completion on the happy path so callers never observe stale cached bitmaps after return.
                    let evictionTask = Task { @MainActor [weak self] in
                        let fp = await OffMainWork.run(priority: .utility) {
                            FileETagDiskCache.digest(bytes)
                        }
                        guard let self, self.resetGeneration == startGen else { return }
                        if let removed = self.decodedKeysByFingerprint.removeValue(forKey: fp) {
                            for slot in removed.keys {
                                self.decodedCache.removeObject(forKey: slot as NSString)
                                if self.fingerprintByDecodedKey[slot]?.fingerprint == fp {
                                    self.fingerprintByDecodedKey.removeValue(forKey: slot)
                                }
                            }
                        }
                    }
                    await evictionTask.value
                }
            }
            return Task.isCancelled ? nil : fetched
        }
    }
}

public extension MarkdownImageStore {
    nonisolated static func strippingCustomCwdPrefix(
        _ source: MarkdownImageSource,
        customCwd: String?
    ) -> MarkdownImageSource {
        guard case .workspace(let path) = source, let rawCwd = customCwd else { return source }
        let trimmedCwd = rawCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedCwd.hasPrefix("/") else { return source }
        let normalizedCwd = URL(fileURLWithPath: trimmedCwd).standardizedFileURL.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalizedCwd.isEmpty else { return source }
        let prefix = normalizedCwd + "/"
        guard path.hasPrefix(prefix) else { return source }
        let stripped = String(path.dropFirst(prefix.count))
        return stripped.isEmpty ? source : .workspace(stripped)
    }

    /// What the view does before loading: ask for consent (remote image not yet approved in this
    /// account session), refuse, or go ahead.
    enum LoadGate: Equatable, Sendable { case askConsent(host: String), unsupported(String), proceed }

    nonisolated static func loadGate(_ source: MarkdownImageSource, remoteApproved: Bool,
                                     hasDecoded: Bool, hasCachedBytes: Bool) -> LoadGate {
        switch source {
        case .remote(let url):
            guard !remoteApproved, !hasDecoded, !hasCachedBytes else { return .proceed }
            guard allowsRemoteURL(url) else { return .unsupported("出于安全考虑，只加载公网 https 地址的图片") }
            return .askConsent(host: url.host() ?? url.absoluteString)
        case .workspace(let path):
            return isImagePath(path) ? .proceed : .unsupported("不是图片文件")
        }
    }

    /// Whether to refresh after restoring a decoded image: never for a remote image shown from
    /// cache without a fresh tap, so the remote host is not contacted on our own.
    nonisolated static func refreshesAfterRestore(_ source: MarkdownImageSource, remoteApproved: Bool) -> Bool {
        if case .remote = source { return remoteApproved }
        return true
    }
}
