import Foundation
import Testing
@testable import HappyClawKit

private final class ProtocolReliabilityURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async throws -> (Int, [String: String], String))?
    private var loadingTask: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        loadingTask = Task { @Sendable [self, req] in
            do {
                let (status, extraHeaders, body): (Int, [String: String], String)
                if let handler = Self.handler {
                    (status, extraHeaders, body) = try await handler(req)
                } else {
                    (status, extraHeaders, body) = (200, [:], "{}")
                }
                guard !Task.isCancelled else { return }
                var headers = extraHeaders
                if headers["Content-Type"] == nil && status != 304 {
                    headers["Content-Type"] = "application/json"
                }
                if let url = req.url,
                   let response = HTTPURLResponse(
                       url: url,
                       statusCode: status,
                       httpVersion: "HTTP/1.1",
                       headerFields: headers
                   ) {
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                }
                if !body.isEmpty {
                    client?.urlProtocol(self, didLoad: Data(body.utf8))
                }
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !Task.isCancelled else { return }
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        loadingTask?.cancel()
    }
}

private func readProtocolBody(_ request: URLRequest) -> Data? {
    if let body = request.httpBody {
        return body
    }
    guard let stream = request.httpBodyStream else {
        return nil
    }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(buffer, count: count)
    }
    return data
}

private actor AsyncGate {
    private var released = false
    private var arrivedCount = 0
    private var arrivalWaiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arriveAndWait() async {
        arrivedCount += 1
        let ready = arrivalWaiters.filter { arrivedCount >= $0.target }
        arrivalWaiters.removeAll { arrivedCount >= $0.target }
        for entry in ready {
            entry.cont.resume()
        }
        guard !released else { return }
        await withCheckedContinuation { cont in
            if released {
                cont.resume()
            } else {
                releaseWaiters.append(cont)
            }
        }
    }

    func waitForArrivals(_ target: Int) async {
        guard arrivedCount < target else { return }
        await withCheckedContinuation { cont in
            if arrivedCount >= target {
                cont.resume()
            } else {
                arrivalWaiters.append((target, cont))
            }
        }
    }

    func release() {
        released = true
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        for cont in pending {
            cont.resume()
        }
    }
}

@Suite("Protocol & ASR Reliability Fixes", .serialized)
struct ProtocolAndASRReliabilityTests {
    private func makeClient(enableResponseCache: Bool = false) -> HappyClawAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProtocolReliabilityURLProtocol.self]
        return HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "cookie:happyclaw_session=test-tok",
            session: URLSession(configuration: config),
            enableResponseCache: enableResponseCache
        )
    }

    @Test("extractSessionCookieToken rejects Secure and expired cookies over plaintext HTTP even in raw Set-Cookie fallback")
    func extractSessionCookieRejectsSecureAndExpiredOnHTTP() throws {
        let httpURL = try #require(URL(string: "http://claw.example.com:3000/api/auth/login"))
        let httpsURL = try #require(URL(string: "https://claw.example.com/api/auth/login"))

        // 1. Plaintext HTTP with Secure cookie + Expires comma MUST return nil (no regex bypass).
        let secureOnHTTP = try #require(HTTPURLResponse(
            url: httpURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Set-Cookie": "happyclaw_session=secret.sig; Path=/; Expires=Wed, 21 Oct 2030 07:28:00 GMT; HttpOnly; Secure"
            ]
        ))
        #expect(HappyClawAPIClient.extractSessionCookieToken(from: secureOnHTTP, url: httpURL) == nil)

        // 2. Plaintext HTTP with Max-Age=0 expired directive followed by valid non-Secure directive selects only the valid one.
        let expiredThenValid = try #require(HTTPURLResponse(
            url: httpURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Set-Cookie": "happyclaw_session=stale.sig; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=0, happyclaw_session=fresh.sig; Path=/; HttpOnly"
            ]
        ))
        #expect(HappyClawAPIClient.extractSessionCookieToken(from: expiredThenValid, url: httpURL) == "cookie:happyclaw_session=fresh.sig")

        // 3. Plaintext HTTP with negative Max-Age MUST return nil.
        let negativeMaxAge = try #require(HTTPURLResponse(
            url: httpURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Set-Cookie": "happyclaw_session=cleared.sig; Path=/; Max-Age=-10; HttpOnly"
            ]
        ))
        #expect(HappyClawAPIClient.extractSessionCookieToken(from: negativeMaxAge, url: httpURL) == nil)

        // 4. HTTPS comma-joined header with Expires comma prefers __Host-happyclaw_session.
        let httpsDual = try #require(HTTPURLResponse(
            url: httpsURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Set-Cookie": "happyclaw_session=plain.sig; Path=/; Expires=Wed, 21 Oct 2026 07:28:00 GMT; HttpOnly, __Host-happyclaw_session=host.sig; Path=/; Secure; HttpOnly"
            ]
        ))
        #expect(HappyClawAPIClient.extractSessionCookieToken(from: httpsDual, url: httpsURL) == "cookie:__Host-happyclaw_session=host.sig")
    }

    @Test("Mutation invalidates in-flight GET coalescing and prevents stale 304/200 from repopulating ETag or TTL caches")
    func mutationInvalidatesInFlightCoalescingAndStaleCacheWriteback() async throws {
        let getGate = AsyncGate()
        let lock = NSLock()
        nonisolated(unsafe) var getHitIndex = 0
        nonisolated(unsafe) var recordedIfNoneMatch: [String?] = []

        ProtocolReliabilityURLProtocol.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            if method == "PATCH" && path == "/api/groups/web:home" {
                return (200, [:], #"{"pinned_at":"2026-12-07T00:00:00Z"}"#)
            }
            if method == "GET" && path == "/api/groups" {
                let hit = lock.withLock { () -> Int in
                    getHitIndex += 1
                    recordedIfNoneMatch.append(req.value(forHTTPHeaderField: "If-None-Match"))
                    return getHitIndex
                }
                switch hit {
                case 1:
                    return (200, ["ETag": #"W/"v1""#], #"{"groups":{"web:home":{"name":"Before","folder":"main","is_my_home":true}}}"#)
                case 2:
                    await getGate.arriveAndWait()
                    return (304, ["ETag": #"W/"v1""#], "")
                case 3:
                    return (200, ["ETag": #"W/"v2""#], #"{"groups":{"web:home":{"name":"After","folder":"main","is_my_home":true}}}"#)
                default:
                    return (200, ["ETag": #"W/"v2""#], #"{"groups":{"web:home":{"name":"After","folder":"main","is_my_home":true}}}"#)
                }
            }
            return (404, [:], "{}")
        }
        defer { ProtocolReliabilityURLProtocol.handler = nil }

        let client = makeClient(enableResponseCache: false)
        let initial = try await client.fetchWorkspaces()
        #expect(initial.first?.name == "Before")

        // Start GET #2 with If-None-Match W/"v1"; hold it in flight.
        let staleInFlight = Task { try await client.fetchWorkspaces() }
        await getGate.waitForArrivals(1)

        // Mutate while GET #2 is still in flight -> clears inFlightGets and etagCache & increments cacheGeneration.
        _ = try await client.setWorkspacePinned(workspaceJid: "web:home", pinned: true)

        // Post-mutation GET #3 must NOT join stale GET #2 and must NOT send stale If-None-Match.
        let postMutation = try await client.fetchWorkspaces()
        #expect(postMutation.first?.name == "After")

        // Release stale GET #2 (304 Not Modified) -> resolves via its paired conditionalEntry without failing,
        // and does NOT overwrite etagCache with stale W/"v1".
        await getGate.release()
        let resolvedStale = try await staleInFlight.value
        #expect(resolvedStale.first?.name == "Before")

        // Subsequent GET #4 must still revalidate against W/"v2".
        _ = try await client.fetchWorkspaces()
        let headers = lock.withLock { recordedIfNoneMatch }
        #expect(headers == [nil, #"W/"v1""#, nil, #"W/"v2""#])

        // Also verify stale 200 does not repopulate TTL response cache after a concurrent mutation.
        let ttlGate = AsyncGate()
        nonisolated(unsafe) var ttlHits = 0
        ProtocolReliabilityURLProtocol.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            if method == "PATCH" && path == "/api/groups/web:home" {
                return (200, [:], #"{"pinned_at":null}"#)
            }
            if method == "GET" && path == "/api/groups" {
                let hit = lock.withLock { () -> Int in
                    ttlHits += 1
                    return ttlHits
                }
                if hit == 1 {
                    await ttlGate.arriveAndWait()
                    return (200, [:], #"{"groups":{"web:home":{"name":"Stale200","folder":"main","is_my_home":true}}}"#)
                }
                return (200, [:], #"{"groups":{"web:home":{"name":"Fresh200","folder":"main","is_my_home":true}}}"#)
            }
            return (404, [:], "{}")
        }

        let cachedClient = makeClient(enableResponseCache: true)
        let preMutationGet = Task { try await cachedClient.fetchWorkspaces() }
        await ttlGate.waitForArrivals(1)
        _ = try await cachedClient.setWorkspacePinned(workspaceJid: "web:home", pinned: false)
        await ttlGate.release()
        #expect(try await preMutationGet.value.first?.name == "Stale200")

        let freshGet = try await cachedClient.fetchWorkspaces()
        #expect(freshGet.first?.name == "Fresh200")
        #expect(lock.withLock { ttlHits } == 2)
    }

    @Test("no-cache GET bypasses ETag conditional headers and in-flight coalescing")
    func noCacheBypassesETagAndCoalescing() async throws {
        let gate = AsyncGate()
        let lock = NSLock()
        nonisolated(unsafe) var networkHits = 0
        nonisolated(unsafe) var seenIfNoneMatch: [String?] = []

        ProtocolReliabilityURLProtocol.handler = { req in
            let hit = lock.withLock { () -> Int in
                networkHits += 1
                seenIfNoneMatch.append(req.value(forHTTPHeaderField: "If-None-Match"))
                return networkHits
            }
            if hit == 2 {
                await gate.arriveAndWait()
            }
            return (200, ["ETag": #"W/"file-v\#(hit)""#], #"{"content":"v\#(hit)","size":2}"#)
        }
        defer { ProtocolReliabilityURLProtocol.handler = nil }

        let client = makeClient(enableResponseCache: true)
        let first = try await client.fetchFileContent(workspaceJid: "web:home", sessionId: "s1", path: "README.md")
        #expect(first.content == "v1")

        let secondTask = Task {
            try await client.fetchFileContent(workspaceJid: "web:home", sessionId: "s1", path: "README.md")
        }
        await gate.waitForArrivals(1)

        // Third call starts while second is in flight: must NOT coalesce because Cache-Control: no-cache is set.
        let third = try await client.fetchFileContent(workspaceJid: "web:home", sessionId: "s1", path: "README.md")
        await gate.release()
        let second = try await secondTask.value

        #expect(second.content == "v2")
        #expect(third.content == "v3")
        #expect(lock.withLock { networkHits } == 3)
        #expect(lock.withLock { seenIfNoneMatch } == [nil, nil, nil])
    }

    @Test("clearHistory routes to single-session /reset-session endpoint with agentId")
    func clearHistoryRoutesToResetSession() async throws {
        let lock = NSLock()
        nonisolated(unsafe) var capturedMethod = ""
        nonisolated(unsafe) var capturedPath = ""
        nonisolated(unsafe) var capturedAgentId: String?

        ProtocolReliabilityURLProtocol.handler = { req in
            let body = readProtocolBody(req).flatMap { try? JSONDecoder().decode(HCJSON.self, from: $0) }
            lock.withLock {
                capturedMethod = req.httpMethod ?? ""
                capturedPath = req.url?.path ?? ""
                capturedAgentId = body?["agentId"].string
            }
            return (200, [:], #"{"success":true}"#)
        }
        defer { ProtocolReliabilityURLProtocol.handler = nil }

        let client = makeClient()
        try await client.clearHistory(workspaceJid: "web:home", sessionId: "sess-7")

        #expect(lock.withLock { capturedMethod } == "POST")
        #expect(lock.withLock { capturedPath } == "/api/groups/web:home/reset-session")
        #expect(lock.withLock { capturedAgentId } == "sess-7")
    }

}
