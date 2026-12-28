import Foundation
@testable import HappyClawDemo
import HappyClawKit
import Testing

struct TransportSyncTests {
    @Test func binaryAndChunked() async throws {
        let hub = DemoHub()
        let api = hub.makeAPIClient()
        let bytes = Data("hello".utf8)
        let direct = try await api.uploadAttachmentBinary(data: bytes, filename: "a b.txt", mimeType: "text/plain")
        #expect(direct.name == "a b.txt")
        #expect(direct.size == 5)
        let config = AttachmentUploadConfig(chunkSizeBytes: 2)
        let chunked = try await api.uploadAttachmentChunked(data: bytes, filename: "a b.txt", mimeType: "text/plain", config: config)
        #expect(chunked.ref == direct.ref)
        guard case let .modified(data, tag, type) = try await api.fetchAttachmentRef(direct.ref) else {
            Issue.record("Expected attachment")
            return
        }
        #expect(type == "text/plain" && data == bytes && tag != nil)
        #expect(try await api.fetchAttachmentRef(direct.ref, ifNoneMatch: tag) == .notModified(etag: tag))
        let strong = String(try #require(tag).dropFirst(2))
        for condition in ["*", strong, "W/\"other\", " + strong] {
            #expect(try await api.fetchAttachmentRef(direct.ref, ifNoneMatch: condition) == .notModified(etag: tag))
        }
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try bytes.write(to: url)
        let file = try await api.uploadWorkspaceFileChunked(workspaceJid: "w", sessionId: "s", targetPath: "docs",
            fileURL: url, filename: "test.txt", mimeType: "text/plain", config: config)
        #expect(file.path == "docs/test.txt")
        guard case let .modified(download, etag, _) = try await api.downloadWorkspaceFile(
            workspaceJid: "w", sessionId: "s", path: file.path, ifNoneMatch: nil) else {
            Issue.record("Expected download")
            return
        }
        #expect(download == bytes && etag != nil)
        #expect(try await api.downloadWorkspaceFile(workspaceJid: "w", sessionId: "s", path: file.path, ifNoneMatch: etag) == .notModified(etag: etag))
        #expect(try await api.previewWorkspaceFile(workspaceJid: "w", sessionId: "s", path: file.path, ifNoneMatch: etag) == .notModified(etag: etag))
    }

    @Test func chunkOffset() throws {
        let hub = DemoHub()
        for (offset, status, size) in [(0, 200, 2), (1, 409, 2), (2, 200, 4), (0, 200, 2)] {
            var req = URLRequest(url: DemoHub.baseURL.appending(path: "api/attachments/chunk"))
            req.httpMethod = "POST"
            req.httpBody = Data([1, 2])
            req.setValue("abcdefgh", forHTTPHeaderField: "X-Upload-Id")
            req.setValue(String(offset), forHTTPHeaderField: "X-Offset")
            let response = hub.handleHTTP(req)
            #expect(response.1.statusCode == status)
            let ack = try JSONDecoder().decode(ChunkUploadAck.self, from: response.0)
            #expect(ack.size == size)
        }
    }

    @Test func snapshots() async throws {
        let hub = DemoHub()
        let jid = "w#agent:s"
        hub.lock.withLock {
            for key in [jid, "other#agent:s"] {
                hub.state.activeTurns[key] = .init(runId: "r", sessionKey: key, workspaceJid: "w", sessionId: "s",
                    task: Task {}, partialText: "partial")
            }
        }
        for query in ["activeChatJid=w", "afterSeq=1&activeChatJid=w", "afterSeq=99&activeChatJid=w"] {
            let url = try #require(URL(string: DemoHub.baseURL.absoluteString + "/ws?" + query))
            let connection = hub.makeEventConnection(for: URLRequest(url: url))
            defer { connection.close() }
            try await connection.open()
            connection.push(.text("end"))
            let ack = try await connection.receive()
            guard case let .text(raw) = ack, case let .resumed(_, gap) = HappyClawWebSocketClient.parseFrame(raw) else {
                Issue.record("Expected ack")
                return
            }
            #expect(gap == query.hasPrefix("afterSeq=99"))
            if !query.hasPrefix("afterSeq=1&") {
                try await checkSnapshot(connection)
            }
            #expect(try await connection.receive() == .text("end"))
            try await connection.sendText(#"{"type":"set_active_chat","chatJid":"w#agent:s"}"#)
            #expect(hub.lock.withLock { hub.state.activeChats.values.contains(jid) })
            try await connection.sendText(#"{"type":"request_stream_snapshot","chatJid":"w#agent:s"}"#)
            connection.push(.text("end"))
            try await checkSnapshot(connection)
            try await connection.sendText(#"{"type":"set_active_chat","chatJid":null}"#)
            #expect(hub.lock.withLock { hub.state.activeChats.isEmpty })
        }
    }

    private func checkSnapshot(_ connection: DemoEventConnection) async throws {
        guard case let .text(raw) = try await connection.receive(),
              case let .streamSnapshot(jid, _, snap) = HappyClawWebSocketClient.parseFrame(raw) else {
            throw URLError(.badServerResponse)
        }
        #expect(jid == "w#agent:s" && snap.partialText == "partial")
    }

    @Test func chunkUploadedTextServesThroughContentEndpoint() async throws {
        let hub = DemoHub()
        let client = HappyClawAPIClient(baseURL: DemoHub.baseURL, sessionToken: "demo", transport: hub)
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("hello-demo-chunk".utf8).write(to: url)
        let uploaded = try await client.uploadWorkspaceFileChunked(
            workspaceJid: "web:demo", sessionId: "s1", targetPath: "docs",
            fileURL: url, filename: "note.txt", mimeType: "text/plain"
        )
        #expect(uploaded.path == "docs/note.txt")
        let content = try await client.fetchFileContent(workspaceJid: "web:demo", sessionId: "s1", path: "docs/note.txt")
        #expect(content.content == "hello-demo-chunk")
        // Directory listing is scoped by agentId so s2 does not see s1's uploaded file.
        let s1Files = try await client.fetchFiles(workspaceJid: "web:demo", sessionId: "s1", subpath: "docs")
        let s2Files = try await client.fetchFiles(workspaceJid: "web:demo", sessionId: "s2", subpath: "docs")
        #expect(s1Files.contains { $0.path == "docs/note.txt" })
        #expect(!s2Files.contains { $0.path == "docs/note.txt" })
    }
}
