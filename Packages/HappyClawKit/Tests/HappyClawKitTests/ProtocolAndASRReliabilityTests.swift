import Foundation
import Testing
@testable import HappyClawKit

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

@Suite("Protocol & ASR Reliability Fixes")
struct ProtocolAndASRReliabilityTests {
    private let transport = StubHTTPTransport()

    private func makeClient(enableResponseCache: Bool = false) -> HappyClawAPIClient {
        HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "cookie:happyclaw_session=test-tok",
            transport: transport,
            enableResponseCache: enableResponseCache
        )
    }

    private func stubResponse(
        for req: URLRequest,
        status: Int,
        headers: [String: String] = [:],
        body: String
    ) -> (Data, HTTPURLResponse) {
        StubHTTPTransport.response(
            for: req,
            status: status,
            body: body,
            contentType: status == 304 ? "" : "application/json",
            headers: headers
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
        let getHitIndex = LockedBox(0)
        let recordedIfNoneMatch = LockedBox<[String?]>([])

        transport.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            if method == "PATCH" && path == "/api/groups/web:home" {
                return self.stubResponse(for: req, status: 200, body: #"{"pinned_at":"2026-12-07T00:00:00Z"}"#)
            }
            if method == "GET" && path == "/api/groups" {
                let hit = getHitIndex.withLock { $0 += 1; return $0 }
                recordedIfNoneMatch.withLock { $0.append(req.value(forHTTPHeaderField: "If-None-Match")) }
                switch hit {
                case 1:
                    return self.stubResponse(for: req, status: 200, headers: ["ETag": #"W/"v1""#], body: #"{"groups":{"web:home":{"name":"Before","folder":"main","is_my_home":true}}}"#)
                case 2:
                    await getGate.arriveAndWait()
                    return self.stubResponse(for: req, status: 304, headers: ["ETag": #"W/"v1""#], body: "")
                case 3:
                    return self.stubResponse(for: req, status: 200, headers: ["ETag": #"W/"v2""#], body: #"{"groups":{"web:home":{"name":"After","folder":"main","is_my_home":true}}}"#)
                default:
                    return self.stubResponse(for: req, status: 200, headers: ["ETag": #"W/"v2""#], body: #"{"groups":{"web:home":{"name":"After","folder":"main","is_my_home":true}}}"#)
                }
            }
            return self.stubResponse(for: req, status: 404, body: "{}")
        }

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
        let headers = recordedIfNoneMatch.value
        #expect(headers == [nil, #"W/"v1""#, nil, #"W/"v2""#])

        // Also verify stale 200 does not repopulate TTL response cache after a concurrent mutation.
        let ttlGate = AsyncGate()
        let ttlHits = LockedBox(0)
        transport.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            if method == "PATCH" && path == "/api/groups/web:home" {
                return self.stubResponse(for: req, status: 200, body: #"{"pinned_at":null}"#)
            }
            if method == "GET" && path == "/api/groups" {
                let hit = ttlHits.withLock { $0 += 1; return $0 }
                if hit == 1 {
                    await ttlGate.arriveAndWait()
                    return self.stubResponse(for: req, status: 200, body: #"{"groups":{"web:home":{"name":"Stale200","folder":"main","is_my_home":true}}}"#)
                }
                return self.stubResponse(for: req, status: 200, body: #"{"groups":{"web:home":{"name":"Fresh200","folder":"main","is_my_home":true}}}"#)
            }
            return self.stubResponse(for: req, status: 404, body: "{}")
        }

        let cachedClient = makeClient(enableResponseCache: true)
        let preMutationGet = Task { try await cachedClient.fetchWorkspaces() }
        await ttlGate.waitForArrivals(1)
        _ = try await cachedClient.setWorkspacePinned(workspaceJid: "web:home", pinned: false)
        await ttlGate.release()
        #expect(try await preMutationGet.value.first?.name == "Stale200")

        let freshGet = try await cachedClient.fetchWorkspaces()
        #expect(freshGet.first?.name == "Fresh200")
        #expect(ttlHits.value == 2)
    }

    @Test("no-cache GET bypasses ETag conditional headers and in-flight coalescing")
    func noCacheBypassesETagAndCoalescing() async throws {
        let gate = AsyncGate()
        let networkHits = LockedBox(0)
        let seenIfNoneMatch = LockedBox<[String?]>([])

        transport.handler = { req in
            let hit = networkHits.withLock { $0 += 1; return $0 }
            seenIfNoneMatch.withLock { $0.append(req.value(forHTTPHeaderField: "If-None-Match")) }
            if hit == 2 {
                await gate.arriveAndWait()
            }
            return self.stubResponse(for: req, status: 200, headers: ["ETag": #"W/"file-v\#(hit)""#], body: #"{"content":"v\#(hit)","size":2}"#)
        }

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
        #expect(networkHits.value == 3)
        #expect(seenIfNoneMatch.value == [nil, nil, nil])
    }

    @Test("clearHistory routes to single-session /reset-session endpoint with agentId")
    func clearHistoryRoutesToResetSession() async throws {
        let captured = LockedBox<(method: String, path: String, agentId: String?)>(("", "", nil))

        transport.handler = { req in
            let body = readProtocolBody(req).flatMap { try? JSONDecoder().decode(HCJSON.self, from: $0) }
            captured.withLock {
                $0 = (req.httpMethod ?? "", req.url?.path ?? "", body?["agentId"].string)
            }
            return self.stubResponse(for: req, status: 200, body: #"{"success":true}"#)
        }

        let client = makeClient()
        try await client.clearHistory(workspaceJid: "web:home", sessionId: "sess-7")

        let result = captured.value
        #expect(result.method == "POST")
        #expect(result.path == "/api/groups/web:home/reset-session")
        #expect(result.agentId == "sess-7")
    }

}
