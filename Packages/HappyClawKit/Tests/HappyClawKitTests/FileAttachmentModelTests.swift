import Foundation
import Testing
@testable import HappyClawKit

@Suite("File MessageAttachment decoding & identity")
struct FileAttachmentModelTests {
    @Test("Decodes send_file payload with path, size, agentId and preserves round-trip Codable")
    func decodesSendFileAttachment() throws {
        let json = """
        {
          "type": "file",
          "data": "",
          "mimeType": "application/pdf",
          "name": "Q4 Report.pdf",
          "path": "output/reports/Q4 Report.pdf",
          "size": 245760,
          "agentId": "worktree-analysis"
        }
        """
        let decoded = try JSONDecoder().decode(MessageAttachment.self, from: Data(json.utf8))
        #expect(decoded.type == "file")
        #expect(decoded.data == "")
        #expect(decoded.mimeType == "application/pdf")
        #expect(decoded.name == "Q4 Report.pdf")
        #expect(decoded.path == "output/reports/Q4 Report.pdf")
        #expect(decoded.size == 245_760)
        #expect(decoded.agentId == "worktree-analysis")
        #expect(decoded.isFile == true)
        #expect(decoded.isImage == false)

        let reencoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(MessageAttachment.self, from: reencoded)
        #expect(roundTripped == decoded)
    }

    @Test("Accepts snake_case legacy fields agent_id and mime_type")
    func decodesSnakeCaseFields() throws {
        let json = """
        {
          "type": "file",
          "mime_type": "text/csv",
          "name": "metrics.csv",
          "path": "exports/metrics.csv",
          "size": 1024,
          "agent_id": "agent-1"
        }
        """
        let decoded = try JSONDecoder().decode(MessageAttachment.self, from: Data(json.utf8))
        #expect(decoded.isFile == true)
        #expect(decoded.mimeType == "text/csv")
        #expect(decoded.agentId == "agent-1")
        #expect(decoded.data == "")
    }

    @Test("Multiple file attachments with empty data produce distinct IDs")
    func multipleFileAttachmentsDoNotCollide() {
        let a = MessageAttachment(type: "file", data: "", mimeType: "application/pdf", name: "a.pdf", path: "out/a.pdf", size: 100)
        let b = MessageAttachment(type: "file", data: "", mimeType: "application/pdf", name: "b.pdf", path: "out/b.pdf", size: 200)
        let samePathOtherWorktree = MessageAttachment(type: "file", data: "", mimeType: "application/pdf", name: "a.pdf", path: "out/a.pdf", size: 100, agentId: "wt-2")
        let samePathOtherName = MessageAttachment(type: "file", data: "", mimeType: "application/pdf", name: "alias.pdf", path: "out/a.pdf", size: 100)

        #expect(Set([a.id, b.id, samePathOtherWorktree.id, samePathOtherName.id]).count == 4)
        #expect(a.id.hasSuffix(a.contentDigest))
    }

    @Test("File attachment with image mimeType is classified as file, not inline image")
    func fileWithImageMimeTypeIsNotInlineImage() {
        let file = MessageAttachment(type: "file", data: "", mimeType: "image/png", name: "diagram.png", hasOriginal: true, path: "out/diagram.png")
        #expect(file.isFile == true)
        #expect(file.isImage == false)
    }

    @Test("File attachment missing path or whitespace path is not treated as downloadable file")
    func fileWithoutPathIsNotFile() {
        let missing = MessageAttachment(type: "file", data: "", mimeType: nil, name: "orphan.txt", path: nil)
        let blank = MessageAttachment(type: "file", data: "", mimeType: nil, name: "blank.txt", path: "   \n ")
        #expect(missing.isFile == false)
        #expect(blank.isFile == false)
    }

    @Test("ChatMessage decodes send_file attachments from JSON string or array")
    func chatMessageDecodesSendFileAttachments() throws {
        let msgJSON = """
        {
          "id": "m-file-1",
          "chat_jid": "web:ws1#agent:s1",
          "sender": "assistant",
          "sender_name": "HappyClaw",
          "content": "[文件: report.pdf]",
          "timestamp": "2026-12-15T10:00:00.000Z",
          "is_from_me": true,
          "attachments": [
            {"type": "file", "name": "report.pdf", "path": "output/report.pdf", "size": 4096, "agentId": "s1"},
            {"type": "file", "name": "data.csv", "path": "output/data.csv", "size": 512}
          ]
        }
        """
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(msgJSON.utf8))
        let files = try #require(message.attachments).filter(\.isFile)
        #expect(files.count == 2)
        #expect(files[0].id != files[1].id)
        #expect(files[0].agentId == "s1")
        #expect(files[1].agentId == nil)

        // Wire format where `attachments` is a JSON-encoded string containing mixed/corrupt entries.
        let escapedList = #"[{\"type\":\"automation_run_context\",\"data\":\"\"},{\"type\":\"image\",\"data\":\"AAAA\",\"mimeType\":\"image/png\"},\"corrupt-element\",{\"type\":\"file\",\"name\":\"a.pdf\",\"path\":\"out/a.pdf\",\"size\":10,\"agentId\":\"s1\"},{\"type\":\"file\",\"name\":\"b.pdf\",\"path\":\"out/b.pdf\",\"size\":20}]"#
        let wireJSON = """
        {
          "id": "m-file-2",
          "chat_jid": "web:ws1#agent:s1",
          "sender": "assistant",
          "sender_name": "HappyClaw",
          "content": "[文件: a.pdf]\\n[文件: b.pdf]",
          "timestamp": "2026-12-15T10:01:00.000Z",
          "is_from_me": true,
          "attachments": "\(escapedList)"
        }
        """
        let wireMsg = try JSONDecoder().decode(ChatMessage.self, from: Data(wireJSON.utf8))
        let all = try #require(wireMsg.attachments)
        #expect(all.count == 5)
        #expect(all[1].isImage == true)
        #expect(all[2].type == "")
        #expect(all[3].isFile == true && all[3].path == "out/a.pdf")
        #expect(all[4].isFile == true && all[4].path == "out/b.pdf")
        #expect(all[3].id != all[4].id)
    }
}
