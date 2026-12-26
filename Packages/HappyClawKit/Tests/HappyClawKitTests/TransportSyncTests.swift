import Foundation
@testable import HappyClawKit
import Testing

private actor ControlConnection: EventTransportConnection {
    private let pipe = AsyncStream<EventTransportFrame>.makeStream()
    private let sentStream = AsyncStream<String>.makeStream()
    var sent: [String] = []
    func open() {}
    nonisolated func close() {
        pipe.continuation.finish()
        sentStream.continuation.finish()
    }
    func receive() async throws -> EventTransportFrame {
        for await frame in pipe.stream { return frame }
        throw CancellationError()
    }
    func sendText(_ text: String) throws {
        sent.append(text)
        sentStream.continuation.yield(text)
        if sent.count == 1 { throw URLError(.networkConnectionLost) }
    }
    func waitForSentCount(_ target: Int) async {
        if sent.count >= target { return }
        for await _ in sentStream.stream {
            if sent.count >= target { return }
        }
    }
}

private actor UploadTrace {
    var requests: [URLRequest] = []
    func record(_ request: URLRequest) -> Int {
        requests.append(request)
        return requests.count
    }
}

struct TransportSyncTests {
    private static let response = #"{"ref":"abcdef0123456789.png","mimeType":"image/png","size":5,"width":7,"height":9}"#
    private static func reply(_ req: URLRequest, _ status: Int, _ json: String = "", tag: String? = nil) throws -> (Data, HTTPURLResponse) {
        let url = try #require(req.url)
        var headers = ["Content-Type": "application/json"]
        headers["ETag"] = tag
        return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)))
    }

    private func client(_ handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) throws -> HappyClawAPIClient {
        HappyClawAPIClient(baseURL: try #require(URL(string: "https://test.example")), sessionToken: "token",
                           transport: ClosureHTTPTransport(handler))
    }

    @Test func initialActiveChatURL() async throws {
        let socket = HappyClawWebSocketClient(baseURL: try #require(URL(string: "https://test.example")),
            sessionToken: "token", eventTransport: ClosureEventTransport { _ in ControlConnection() },
            initialActiveChatJid: " w#agent:a ")
        let url = try #require(await socket.makeWebSocketURL())
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(items?.first { $0.name == "activeChatJid" }?.value == "w#agent:a")
    }

    @Test func activeChat() async throws {
        let connection = ControlConnection()
        let socket = HappyClawWebSocketClient(baseURL: try #require(URL(string: "https://test.example")),
            sessionToken: "token", eventTransport: ClosureEventTransport { _ in connection })
        await socket.setActiveChatJid(String(repeating: "x", count: 513))
        #expect(await socket.activeChatJid == nil)
        await socket.setActiveChatJid(" w#agent:a ")
        let url = await socket.makeWebSocketURL()
        let items = URLComponents(url: try #require(url), resolvingAgainstBaseURL: false)?.queryItems
        #expect(items?.first(where: { $0.name == "activeChatJid" })?.value == "w#agent:a")
        #expect(items?.first(where: { $0.name == "resume" })?.value == "1")
        var events = await socket.frames().makeAsyncIterator()
        _ = await events.next()
        await socket.setActiveChatJid("w#agent:b")
        // First sendText failed -> automatic bounded retry delivers without requiring manual reselection.
        await connection.waitForSentCount(2)
        // Subsequent call for the same chat after automatic recovery is deduplicated.
        await socket.setActiveChatJid(" w#agent:b ")
        await socket.requestStreamSnapshot(chatJid: " ")
        await socket.requestStreamSnapshot(chatJid: " w#agent:b ")
        await socket.setActiveChatJid(nil)
        await socket.setActiveChatJid(" ")
        await socket.disconnect()
        let frames = try await connection.sent.map { try JSONDecoder().decode([String: HCJSON].self, from: Data($0.utf8)) }
        #expect(frames == [
            ["type": .string("set_active_chat"), "chatJid": .string("w#agent:b")],
            ["type": .string("set_active_chat"), "chatJid": .string("w#agent:b")],
            ["type": .string("request_stream_snapshot"), "chatJid": .string("w#agent:b")],
            ["type": .string("set_active_chat"), "chatJid": .null]
        ])
    }

    @Test(arguments: [true, false]) func resume(gap: Bool) {
        let raw = #"{"type":"ws_resume_ack","latestSeq":9,"replayed":3,"gap":\#(gap)}"#
        guard case let .resumed(count, actual) = HappyClawWebSocketClient.parseFrame(raw) else {
            Issue.record("Missing resume ack")
            return
        }
        #expect(count == 3)
        #expect(actual == gap)
        #expect(!HappyClawWebSocketClient.advanceCursor(6, with: raw).regressed)
    }

    @Test(arguments: ["download", "preview", "attachments"]) func conditional(route: String) async throws {
        let old = "W/\"old\""
        let api = try client { req in
            #expect(req.url?.path.contains("/" + route + "/") == true)
            if req.value(forHTTPHeaderField: "If-None-Match") == old {
                return try Self.reply(req, 304, tag: old)
            }
            return try Self.reply(req, 200, "new", tag: "\"new\"")
        }
        func fetch(_ tag: String?) async throws -> ConditionalFileFetchResult {
            switch route {
            case "download": return try await api.downloadWorkspaceFile(workspaceJid: "w", path: "x", ifNoneMatch: tag)
            case "preview": return try await api.previewWorkspaceFile(workspaceJid: "w", path: "x", ifNoneMatch: tag)
            default: return try await api.fetchAttachmentRef("item.png", ifNoneMatch: tag)
            }
        }
        #expect(try await fetch(old) == .notModified(etag: old))
        #expect(try await fetch(nil) == .modified(data: Data("new".utf8), etag: "\"new\"", contentType: "application/json"))

        // Responses with Cache-Control: no-store must not be persisted or retained.
        let noStoreAPI = try client { req in
            let url = try #require(req.url)
            let is304 = req.value(forHTTPHeaderField: "If-None-Match") == old
            let headers = ["Content-Type": "application/json", "ETag": "\"secret\"", "Cache-Control": "private, no-store"]
            return (Data(is304 ? "" .utf8 : "secret".utf8),
                    try #require(HTTPURLResponse(url: url, statusCode: is304 ? 304 : 200, httpVersion: nil, headerFields: headers)))
        }
        #expect(try await noStoreAPI.downloadWorkspaceFile(workspaceJid: "w", sessionId: "s", path: "a", ifNoneMatch: nil)
            == .modifiedNoStore(data: Data("secret".utf8), contentType: "application/json"))
        #expect(try await noStoreAPI.downloadWorkspaceFile(workspaceJid: "w", sessionId: "s", path: "a", ifNoneMatch: old)
            == .notModifiedNoStore)
    }

    @Test(arguments: [0, 1, 2]) func upload(mode: Int) async throws {
        let data = Data("abcde".utf8)
        let trace = UploadTrace()
        let api = try client { req in
            let attempt = await trace.record(req)
            if req.url?.lastPathComponent == "upload" {
                #expect(req.httpBody == data)
                #expect(req.value(forHTTPHeaderField: "Content-Type") == "image/png")
                #expect(req.value(forHTTPHeaderField: "X-Filename") == "a%20b.png")
                return try Self.reply(req, 200, Self.response)
            }
            if req.url?.lastPathComponent == "finish" {
                let body = try JSONDecoder().decode([String: HCJSON].self, from: #require(req.httpBody))
                #expect(body["size"] == .number(5))
                return try Self.reply(req, 200, Self.response)
            }
            let offset = try #require(req.value(forHTTPHeaderField: "X-Offset").flatMap(Int.init))
            let end = min(offset + 2, 5)
            #expect(req.httpBody == data.subdata(in: offset..<end))
            #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            if mode == 2, attempt == 2 { return try Self.reply(req, 409, #"{"error":"offset","size":3}"#) }
            return try Self.reply(req, 200, #"{"receivedBytes":\#(end)}"#)
        }
        let config = AttachmentUploadConfig(chunkThresholdBytes: mode == 0 ? 5 : 4, chunkSizeBytes: 2)
        if mode == 2 {
            let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)
            _ = try await api.uploadAttachmentFileChunked(fileURL: url, mimeType: "image/png", uploadId: "resume_123", config: config)
        } else {
            _ = try await api.uploadAttachmentSmart(data: data, filename: "a b.png", mimeType: "image/png", config: config)
        }
        let requests = await trace.requests
        #expect(requests.count == (mode == 0 ? 1 : 4))
        let offsets = requests.compactMap { $0.value(forHTTPHeaderField: "X-Offset") }
        #expect(offsets == (mode == 0 ? [] : ["0", "2", mode == 2 ? "3" : "4"]))
    }

    @Test(arguments: [-1, 0, 6]) func boundedConflicts(offset: Int) async throws {
        let trace = UploadTrace()
        let api = try client { req in
            _ = await trace.record(req)
            return try Self.reply(req, 409, #"{"error":"offset","size":\#(offset)}"#)
        }
        do {
            _ = try await api.uploadAttachmentChunked(data: Data("abcde".utf8), mimeType: "image/png",
                config: .init(maxOffsetResyncAttempts: 2))
            Issue.record("Expected offset error")
        } catch let error as HappyClawAPIError { #expect(error.statusCode == 409) }
        #expect(await trace.requests.count == (offset == 0 ? 3 : 1))
    }

    @Test(arguments: [200, 404, 405, 501], ["chunk", "finish"]) func workspace(status: Int, route: String) async throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abcde".utf8).write(to: url)
        let trace = UploadTrace()
        let api = try client { req in
            _ = await trace.record(req)
            if status != 200, req.url?.lastPathComponent == route { return try Self.reply(req, status) }
            switch req.url?.lastPathComponent {
            case "chunk": return try Self.reply(req, 200, #"{"size":5}"#)
            case "finish":
                let body = try JSONDecoder().decode([String: HCJSON].self, from: #require(req.httpBody))
                #expect(body["targetPath"] == .string("docs"))
                #expect(body["agentId"] == .string("s"))
                #expect(body["workspaceJid"] == .string("w"))
                return try Self.reply(req, 200, #"{"file":{"name":"a.txt","path":"docs/a.txt","size":5}}"#)
            default:
                #expect(req.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data") == true)
                let bodyText = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
                #expect(bodyText.contains("name=\"path\"\r\n\r\ndocs\r\n"))
                #expect(req.url?.query?.contains("agentId=s") == true)
                #expect(req.url?.query?.contains("path=") != true)
                #expect(status != 200)
                return try Self.reply(req, 200, #"{"files":["a.txt"]}"#)
            }
        }
        for _ in 0..<2 {
            let file = try await api.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: "s", targetPath: "docs",
                                                               fileURL: url, filename: "a.txt")
            #expect(file.path == "docs/a.txt")
        }
        let paths = await trace.requests.compactMap { $0.url?.path }
        let chunk = "/api/attachments/chunk"
        let legacy = "/api/groups/w/files"
        let probe = route == "chunk" ? [chunk] : [chunk, chunk + "/finish"]
        #expect(paths == (status == 200 ? [chunk, chunk + "/finish", chunk, chunk + "/finish"] : probe + [legacy, legacy]))
    }

    @Test(arguments: [(200, Self.response), (404, "{}"), (405, "{}"), (501, "{}"),
                      (200, "{}"), (200, "<html>App</html>")])
    func messages(response: (Int, String)) async throws {
        let (status, payload) = response
        let usesRef = status == 200 && payload == Self.response
        let uploads = UploadTrace()
        let api = try client { req in
            if req.url?.lastPathComponent == "upload" {
                _ = await uploads.record(req)
                return try Self.reply(req, status, payload)
            }
            let body = try JSONSerialization.jsonObject(with: #require(req.httpBody)) as? [String: Any]
            let item = try #require((body?["attachments"] as? [[String: Any]])?.first)
            #expect(item["ref"] as? String == (usesRef ? "abcdef0123456789.png" : nil))
            #expect(item["data"] as? String == (usesRef ? nil : "YWJjZGU="))
            return try Self.reply(req, 200, #"{"messageId":"m","timestamp":"t","delivery":"started"}"#)
        }
        for _ in 0..<2 {
            _ = try await api.sendMessage(workspaceJid: "w", sessionId: "s", content: "hi",
                attachments: [.init(data: "YWJjZGU=", mimeType: "image/png")])
        }
        #expect(await uploads.requests.count == (usesRef ? 2 : 1))
    }

    @Test(arguments: [401, 413, 500]) func messageUploadErrorsPropagate(status: Int) async throws {
        let trace = UploadTrace()
        let api = try client { req in
            _ = await trace.record(req)
            return try Self.reply(req, status, "{}")
        }
        for _ in 0..<2 {
            do {
                _ = try await api.sendMessage(workspaceJid: "w", sessionId: "s", content: "hi",
                    attachments: [.init(data: "YWJjZGU=", mimeType: "image/png")])
                Issue.record("Expected upload failure")
            } catch HappyClawAPIError.unauthorized {
                #expect(status == 401)
            } catch let error as HappyClawAPIError {
                #expect(status != 401 && error.statusCode == status)
            }
        }
        let paths = await trace.requests.compactMap { $0.url?.path }
        #expect(paths == ["/api/attachments/upload", "/api/attachments/upload"])
    }

    @Test func attachmentDecoding() throws {
        let item = try JSONDecoder().decode(MessageAttachment.self, from: Data(
            #"{"type":"image","ref":"r","url":"/api/attachments/r","width":1,"height":2,"sha256":"abc"}"#.utf8))
        #expect(item.isImage && item.width == 1 && item.height == 2)
        #expect(item.id == "image:ref:r")
        #expect(item.url == "/api/attachments/r" && item.sha256 == "abc")
        let legacy = try JSONDecoder().decode(MessageAttachment.self, from: Data(#"{"type":"image","data":"YQ==","width":false}"#.utf8))
        #expect(legacy.isImage && legacy.width == nil && legacy.ref == nil)
        // Empty or whitespace-only refs normalize to nil and preserve distinct inline digests.
        let emptyRefA = MessageAttachment(type: "image", data: "QUFB", ref: "")
        let emptyRefB = MessageAttachment(type: "image", data: "QkJC", ref: "   ")
        #expect(emptyRefA.ref == nil && emptyRefB.ref == nil)
        #expect(emptyRefA.contentDigest != emptyRefB.contentDigest)
        // Distinct inline previews sharing the same ref keep distinct contentDigests.
        let sameRefA = MessageAttachment(type: "image", data: "QUFB", ref: "shared.png")
        let sameRefB = MessageAttachment(type: "image", data: "QkJC", ref: "shared.png")
        #expect(sameRefA.contentDigest != sameRefB.contentDigest)
    }

    @Test(arguments: [
        ("application/json", #"{"unexpected":true}"#),
        ("text/html", "<html>Proxy Error</html>")
    ])
    func chunkFinishAmbiguousResponseDoesNotRetryMultipart(contentType: String, body: String) async throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abcde".utf8).write(to: url)
        let trace = UploadTrace()
        let api = try client { req in
            _ = await trace.record(req)
            switch req.url?.lastPathComponent {
            case "chunk": return try Self.reply(req, 200, #"{"size":5}"#)
            case "finish":
                let u = try #require(req.url)
                return (Data(body.utf8),
                        try #require(HTTPURLResponse(url: u, statusCode: 200, httpVersion: nil,
                                                     headerFields: ["Content-Type": contentType])))
            default: return try Self.reply(req, 200, #"{"files":["dup.txt"]}"#)
            }
        }
        do {
            _ = try await api.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: "s", targetPath: "docs",
                                                         fileURL: url, filename: "a.txt")
            Issue.record("Expected decodingError")
        } catch HappyClawAPIError.decodingError {
            // Expected: potentially committed finish must never replay via multipart fallback.
        }
        let paths = await trace.requests.compactMap { $0.url?.path }
        #expect(paths == ["/api/attachments/chunk", "/api/attachments/chunk/finish"])
    }

    @Test func chunkHTMLFallbackAndMaxBytesBound() async throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abcde".utf8).write(to: url)
        let trace = UploadTrace()
        let api = try client { req in
            _ = await trace.record(req)
            if req.url?.lastPathComponent == "chunk" {
                let u = try #require(req.url)
                return (Data("<html>App</html>".utf8),
                        try #require(HTTPURLResponse(url: u, statusCode: 200, httpVersion: nil,
                                                     headerFields: ["Content-Type": "text/html"])))
            }
            return try Self.reply(req, 200, #"{"files":["a.txt"]}"#)
        }
        // Exceeding maxBytes rejects before chunk upload.
        do {
            _ = try await api.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: nil, targetPath: "",
                                                         fileURL: url, filename: "a.txt", maxBytes: 4)
            Issue.record("Expected 413")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 413)
        }
        #expect(await trace.requests.isEmpty)

        // HTML SPA response triggers multipart fallback and caches unsupported status.
        let uploaded = try await api.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: nil, targetPath: "",
                                                                fileURL: url, filename: "a.txt", maxBytes: 5)
        #expect(uploaded.path == "a.txt")
        // Multipart fallback path also enforces maxBytes against actual opened file bytes (including Int.max and negative limits).
        let maxOk = try await api.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: nil, targetPath: "",
                                                             fileURL: url, filename: "a.txt", maxBytes: Int.max)
        #expect(maxOk.path == "a.txt")
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await api.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: nil, targetPath: "",
                                                         fileURL: url, filename: "a.txt", maxBytes: -1)
        }
        do {
            _ = try await api.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: nil, targetPath: "",
                                                         fileURL: url, filename: "a.txt", maxBytes: 4)
            Issue.record("Expected 413 on fallback read")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 413)
        }
    }

    @Test func composerLargeImageAmbiguousChunkFinishDoesNotFallbackInline() async throws {
        // 5 MiB exceeds the 4 MiB default chunk threshold -> uses /chunk + /chunk/finish.
        let largeData = Data(repeating: 0x41, count: 5 * 1024 * 1024)
        let trace = UploadTrace()
        let api = try client { req in
            _ = await trace.record(req)
            switch req.url?.lastPathComponent {
            case "chunk":
                let offset = Int(req.value(forHTTPHeaderField: "X-Offset") ?? "0") ?? 0
                let next = offset + (req.httpBody?.count ?? 0)
                return try Self.reply(req, 200, #"{"size":\#(next)}"#)
            case "finish":
                let u = try #require(req.url)
                return (Data("<html>Gateway</html>".utf8),
                        try #require(HTTPURLResponse(url: u, statusCode: 200, httpVersion: nil,
                                                     headerFields: ["Content-Type": "text/html"])))
            default:
                return try Self.reply(req, 200, #"{"messageId":"m","timestamp":"t","delivery":"started"}"#)
            }
        }
        do {
            _ = try await api.sendMessage(
                workspaceJid: "w", sessionId: "s", content: "hi",
                attachments: [.init(data: largeData.base64EncodedString(), mimeType: "image/png")]
            )
            Issue.record("Expected decodingError without inline fallback")
        } catch HappyClawAPIError.decodingError {
            // Expected: must not resend 5 MiB inline to /api/messages after ambiguous /chunk/finish.
        }
        let paths = await trace.requests.compactMap { $0.url?.path }
        #expect(!paths.contains("/api/messages"))
        #expect(paths.last == "/api/attachments/chunk/finish")

        // 503 on /chunk/finish must surface a non-retryable error so outbox never re-uploads under a new uploadId.
        let ambiguousAPI = try client { req in
            switch req.url?.lastPathComponent {
            case "chunk":
                let offset = Int(req.value(forHTTPHeaderField: "X-Offset") ?? "0") ?? 0
                return try Self.reply(req, 200, #"{"size":\#(offset + (req.httpBody?.count ?? 0))}"#)
            default:
                return try Self.reply(req, 503, #"{"error":"unavailable"}"#)
            }
        }
        do {
            _ = try await ambiguousAPI.sendMessage(
                workspaceJid: "w", sessionId: "s", content: "hi",
                attachments: [.init(data: largeData.base64EncodedString(), mimeType: "image/png")]
            )
            Issue.record("Expected non-retryable error on ambiguous /chunk/finish")
        } catch {
            #expect(!HappyClawAPIClient.isRetryableSendError(error))
        }

        // Receipt with mismatched size on /chunk/finish is rejected as non-retryable without fallback.
        let badReceiptAPI = try client { req in
            switch req.url?.lastPathComponent {
            case "chunk":
                let offset = Int(req.value(forHTTPHeaderField: "X-Offset") ?? "0") ?? 0
                return try Self.reply(req, 200, #"{"size":\#(offset + (req.httpBody?.count ?? 0))}"#)
            default:
                return try Self.reply(req, 200, #"{"ref":"bad.png","mimeType":"image/png","size":1}"#)
            }
        }
        do {
            _ = try await badReceiptAPI.sendMessage(
                workspaceJid: "w", sessionId: "s", content: "hi",
                attachments: [.init(data: largeData.base64EncodedString(), mimeType: "image/png")]
            )
            Issue.record("Expected invalid receipt rejection")
        } catch {
            #expect(!HappyClawAPIClient.isRetryableSendError(error))
        }

        // Public uploadAttachmentBinary & uploadAttachmentSmart also reject invalid receipts (empty ref / wrong size).
        let badPublicAPI = try client { req in
            if req.url?.lastPathComponent == "chunk" {
                return try Self.reply(req, 200, #"{"size":5}"#)
            }
            return try Self.reply(req, 200, #"{"ref":"","mimeType":"image/png","size":1}"#)
        }
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await badPublicAPI.uploadAttachmentBinary(data: Data("abcde".utf8), mimeType: "image/png")
        }
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await badPublicAPI.uploadAttachmentChunked(data: Data("abcde".utf8), mimeType: "image/png")
        }
        // Workspace chunk finish with mismatched size is also rejected without multipart replay.
        let badWsFileURL = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: badWsFileURL) }
        try Data("abcde".utf8).write(to: badWsFileURL)
        let badWsTrace = UploadTrace()
        let badWsAPI = try client { req in
            _ = await badWsTrace.record(req)
            if req.url?.lastPathComponent == "chunk" { return try Self.reply(req, 200, #"{"size":5}"#) }
            return try Self.reply(req, 200, #"{"file":{"name":"a.txt","path":"docs/a.txt","size":1}}"#)
        }
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await badWsAPI.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: nil, targetPath: "docs",
                                                              fileURL: badWsFileURL, filename: "a.txt")
        }
        #expect(await badWsTrace.requests.compactMap { $0.url?.path } == ["/api/attachments/chunk", "/api/attachments/chunk/finish"])

        // Multipart fallback rejects missing/empty `files` receipts instead of synthesizing success.
        let emptyMultipartAPI = try client { req in
            if req.url?.lastPathComponent == "chunk" { return try Self.reply(req, 404, "{}") }
            return try Self.reply(req, 200, #"{"files":[]}"#)
        }
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await emptyMultipartAPI.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: nil, targetPath: "docs",
                                                                     fileURL: badWsFileURL, filename: "a.txt")
        }

        // Zero-byte file failing with 404 on multipart does NOT replay twice or poison chunk capability cache.
        let zeroFileURL = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: zeroFileURL) }
        try Data().write(to: zeroFileURL)
        let zeroTrace = UploadTrace()
        let zeroAPI = try client { req in
            _ = await zeroTrace.record(req)
            return try Self.reply(req, 404, "{}")
        }
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await zeroAPI.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: nil, targetPath: "docs",
                                                             fileURL: zeroFileURL, filename: "empty.txt")
        }
        #expect(await zeroTrace.requests.count == 1)
    }
}
