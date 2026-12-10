import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Account-scoped loader and bounded byte cache for images referenced from Markdown
/// (owned by `AccountSession`, so cached bytes never outlive or cross accounts).
@MainActor
final class MarkdownImageStore {
    nonisolated static let byteLimit = 25 * 1024 * 1024

    typealias RemoteFetcher = @Sendable (URL) async -> Data?
    typealias WorkspaceFetcher = @Sendable (WorkspaceContext, String) async -> Data?
    private let remoteFetcher: RemoteFetcher
    private let workspaceFetcher: WorkspaceFetcher

    /// Fetchers are injectable so sharing, cancellation and caching are testable without a network.
    init(remoteFetcher: @escaping RemoteFetcher = { await MarkdownImageStore.fetchRemote($0) },
         workspaceFetcher: @escaping WorkspaceFetcher = { workspace, path in
             try? await workspace.client.downloadWorkspaceFile(
                 workspaceJid: workspace.workspaceJid, sessionId: workspace.sessionId, path: path)
         }) {
        self.remoteFetcher = remoteFetcher
        self.workspaceFetcher = workspaceFetcher
    }

    /// Where a workspace-relative image path is resolved: the session the message belongs to.
    struct WorkspaceContext: Sendable {
        let client: HappyClawAPIClient
        let workspaceJid: String
        let sessionId: String?
    }

    private let cache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 60
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    /// Workspace bytes are cached briefly so scrolling a row back into view does not refetch,
    /// yet a file the agent overwrites shows up again within `workspaceTTL`.
    static let workspaceTTL: TimeInterval = 60
    private var workspaceFetchedAt: [String: Date] = [:]

    private func pruneWorkspaceStamps(now: Date) {
        workspaceFetchedAt = workspaceFetchedAt.filter { now.timeIntervalSince($0.value) < Self.workspaceTTL }
    }

    /// Last decoded image per rendered slot (session + source), so a recycled row restores its
    /// bitmap synchronously instead of flashing the placeholder and changing height.
    final class Decoded {
        let data: Data
        let bitmap: ChatBitmap
        init(data: Data, bitmap: ChatBitmap) { self.data = data; self.bitmap = bitmap }
    }
    private let decodedCache: NSCache<NSString, Decoded> = {
        let cache = NSCache<NSString, Decoded>()
        cache.countLimit = 60
        // Each entry holds source bytes plus a bitmap of up to 2048px (~16MB): bound by memory, not count.
        cache.totalCostLimit = 64 * 1024 * 1024  // NSCache also evicts under memory pressure
        return cache
    }()
    private struct Flight { let task: Task<Data?, Never>; var waiters: Set<UUID> }
    private var inFlight: [String: Flight] = [:]
    /// Rows currently waiting on a shared download (for tests).
    func waiterCount(forRemote url: URL) -> Int { inFlight[Self.remoteCacheKey(url)]?.waiters.count ?? 0 }
    func decoded(forKey key: String) -> Decoded? { decodedCache.object(forKey: key as NSString) }
    func storeDecoded(_ decoded: Decoded, forKey key: String) {
        let cost = decoded.data.count + decoded.bitmap.cgImage.bytesPerRow * decoded.bitmap.cgImage.height
        decodedCache.setObject(decoded, forKey: key as NSString, cost: cost)
    }

    func cachedData(forKey key: String) -> Data? { cache.object(forKey: key as NSString) as Data? }

    /// Delegate for one anonymous remote fetch: appends body chunks as they arrive, cancels the
    /// task once the declared or received size passes `byteLimit`, and refuses any redirect that
    /// leaves https so an https link cannot be bounced to cleartext.
    private final class RemoteFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var continuation: CheckedContinuation<Data?, Never>?
        private var finished = false
        private var result: Data?
        private var redirects = 0

        func run(_ request: URLRequest) async -> Data? {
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

        private func finish(_ result: Data?) {
            let continuation: CheckedContinuation<Data?, Never>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                self.result = result
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: result)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard MarkdownImageStore.acceptsRemoteResponse(response) else {
                completionHandler(.cancel); finish(nil); return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            let tooLarge = lock.withLock {
                guard !finished else { return false }  // chunks racing a cancel are dropped
                data.append(chunk)
                return data.count > MarkdownImageStore.byteLimit
            }
            if tooLarge { dataTask.cancel(); finish(nil); lock.withLock { data = Data() } }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            let count = lock.withLock { redirects += 1; return redirects }
            completionHandler(MarkdownImageStore.allowsRemoteRedirect(to: request.url, count: count) ? request : nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(error == nil ? lock.withLock { data } : nil)
        }
    }

    /// Whether a remote image response may be read: https, 2xx, `image/*`, within `byteLimit`.
    /// Content-Type is advisory (ImageIO decoding in the view is the real gate); a length of -1
    /// (chunked / unknown) is allowed because the streaming cap still applies.
    nonisolated static func acceptsRemoteResponse(_ response: URLResponse) -> Bool {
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
    nonisolated static func allowsRemoteURL(_ url: URL) -> Bool {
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

    nonisolated static func isPublicIPv4(_ ip: UInt32) -> Bool {
        !reservedIPv4.contains { net, bits in (ip ^ net) >> (32 - bits) == 0 }
    }

    /// Redirects stay on allowed hosts and stop after 5 hops.
    nonisolated static func allowsRemoteRedirect(to url: URL?, count: Int) -> Bool {
        guard count <= 5, let url else { return false }
        return allowsRemoteURL(url)
    }

    /// Anonymous https fetch with a hard byte cap, off the main actor.
    nonisolated static func fetchRemote(_ url: URL) async -> Data? {
        guard allowsRemoteURL(url) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.setValue("HappyClaw-Image", forHTTPHeaderField: "User-Agent")  // no app/OS version to third parties
        return await RemoteFetch().run(request)
    }

    /// Remote images only load after the user asks (they leak IP and read time to the host).
    /// Workspace files are only downloaded when they look like images, so `![](.env)` costs nothing.
    nonisolated static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif"].contains(ext)
    }

    static func remoteCacheKey(_ url: URL) -> String { "remote:" + url.absoluteString }
    /// One key for both the shared download and the byte cache, so the two never drift apart.
    static func workspaceCacheKey(_ path: String, _ workspace: WorkspaceContext?) -> String {
        "workspace:" + (workspace?.workspaceJid ?? "") + "#" + (workspace?.sessionId ?? "") + ":" + path
    }

    /// Bytes for a Markdown image: workspace-relative paths go through the authenticated
    /// file-download API; https URLs load anonymously,
    /// streamed with a hard byte cap.
    /// The account's task scope is checked before caching so a closed account never stores late results.
    func load(_ source: MarkdownImageSource,
              workspace: WorkspaceContext?,
              scope: AccountTaskScope) async -> Data? {
        let flightKey: String
        switch source {
        case .remote(let url): flightKey = Self.remoteCacheKey(url)
        case .workspace(let path):
            flightKey = Self.workspaceCacheKey(path, workspace)
        }
        // Rows showing the same image share one request instead of each downloading it.
        // The download is cancelled once every row waiting on it has gone away.
        let task: Task<Data?, Never>
        let waiter = UUID()
        if let running = inFlight[flightKey] {
            task = running.task
            inFlight[flightKey]?.waiters.insert(waiter)
        } else {
            task = Task { await fetch(source, workspace: workspace, scope: scope) }
            inFlight[flightKey] = Flight(task: task, waiters: [waiter])
        }
        // Each waiter leaves exactly once by id (from the cancel handler, on exit, or both), so a
        // cancel racing completion can never strand a finished task that would pin stale bytes.
        // On cancellation both the handler and this defer call `leave`; the second is a no-op by design.
        defer { leave(flightKey, task: task, waiter: waiter) }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.leave(flightKey, task: task, waiter: waiter) }
        }
        return Task.isCancelled ? nil : result
    }

    private func leave(_ key: String, task: Task<Data?, Never>, waiter: UUID) {
        guard var flight = inFlight[key], flight.task == task,
              flight.waiters.remove(waiter) != nil else { return }
        if !flight.waiters.isEmpty { inFlight[key] = flight; return }
        inFlight[key] = nil
        task.cancel()
    }

    private func fetch(_ source: MarkdownImageSource,
                       workspace: WorkspaceContext?,
                       scope: AccountTaskScope) async -> Data? {
        switch source {
        case .remote(let url):
            // Plain http is not fetched: no TLS for third-party content.
            // Keyed by URL alone: once the user has loaded a URL, other copies of it show without
            // asking again (nothing new is disclosed to that host by reusing the cached bytes).
            let key = Self.remoteCacheKey(url)
            if let hit = cachedData(forKey: key) { return hit }
            guard Self.allowsRemoteURL(url),
                  let data = await remoteFetcher(url),
                  scope.isActive else { return nil }
            cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            return data
        case .workspace(let path):
            guard let workspace, Self.isImagePath(path) else { return nil }
            let key = Self.workspaceCacheKey(path, workspace)
            if let at = workspaceFetchedAt[key], Date().timeIntervalSince(at) < Self.workspaceTTL,
               let hit = cachedData(forKey: key) { return hit }
            // Bytes from the user's own authenticated workspace; the server bounds file size.
            guard let data = await workspaceFetcher(workspace, path),
                  data.count <= Self.byteLimit,
                  scope.isActive else { return nil }
            cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            let now = Date()
            pruneWorkspaceStamps(now: now)
            workspaceFetchedAt[key] = now
            return data
        }
    }
}

extension MarkdownImageStore {
    /// Loads `source` for the message's own session (`sessionKey`, e.g. `<workspace>#agent:<id>`);
    /// without one (review pane, streaming turn) the active session is used — the streaming row
    /// always renders the active session's reducer, so the two cannot diverge.
    func load(_ source: MarkdownImageSource, sessionKey: String?, for store: AppStore) async -> Data? {
        await load(source, workspace: Self.workspaceContext(of: store, sessionKey: sessionKey), scope: store.taskScope)
    }

    static func workspaceContext(of store: AppStore, sessionKey: String?) -> WorkspaceContext? {
        guard let client = store.apiClient else { return nil }
        let split = (sessionKey.flatMap { $0.isEmpty ? nil : $0 } ?? store.activeSessionKey).map(SessionAddress.split)
        guard let workspaceJid = split?.workspaceJid ?? store.selectedWorkspaceJid else { return nil }
        let sessionId: String?
        if let split {
            sessionId = split.sessionId.flatMap { $0.isEmpty ? nil : $0 }
        } else {
            sessionId = store.selectedSessionId.flatMap { $0.isEmpty ? nil : $0 }
        }
        return WorkspaceContext(client: client, workspaceJid: workspaceJid, sessionId: sessionId)
    }
}
