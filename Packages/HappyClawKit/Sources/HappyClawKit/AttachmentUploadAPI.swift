import Foundation

public struct UploadedAttachmentRef: Decodable, Sendable, Equatable {
    public let ref: String
    public let sha256: String?
    public let mimeType: String
    public let name: String?
    public let size: Int
    public let width: Int?
    public let height: Int?
    public let url: String?
}

public struct ChunkUploadAck: Decodable, Sendable {
    public let size: Int?
    public let receivedBytes: Int?
}

public typealias UploadedWorkspaceFile = UploadedFileResult

public struct ChunkedWorkspaceFileResult: Decodable, Sendable {
    public let file: UploadedWorkspaceFile
}

public struct AttachmentUploadConfig: Sendable {
    public var chunkThresholdBytes: Int
    public var chunkSizeBytes: Int
    public var maxOffsetResyncAttempts: Int

    public init(chunkThresholdBytes: Int = 4 * 1024 * 1024, chunkSizeBytes: Int = 4 * 1024 * 1024,
                maxOffsetResyncAttempts: Int = 8) {
        self.chunkThresholdBytes = chunkThresholdBytes
        self.chunkSizeBytes = chunkSizeBytes
        self.maxOffsetResyncAttempts = maxOffsetResyncAttempts
    }
}

public typealias UploadProgress = @Sendable (_ received: Int, _ total: Int) -> Void

enum OutgoingMessageAttachment: Encodable {
    case inline(OutgoingImageAttachment)
    case ref(UploadedAttachmentRef, String?)

    func encode(to encoder: Encoder) throws {
        switch self {
        case let .inline(image):
            try image.encode(to: encoder)
        case let .ref(item, filename):
            struct Payload: Encodable {
                let type = "image"
                let ref: String
                let mimeType: String
                let name: String?
                let size: Int
                let width: Int?
                let height: Int?
            }
            try Payload(ref: item.ref, mimeType: item.mimeType, name: item.name ?? filename,
                        size: item.size, width: item.width, height: item.height).encode(to: encoder)
        }
    }
}

private struct FinishUpload: Encodable {
    let uploadId: String
    let size: Int
    let filename: String
    let mimeType: String
    var workspaceJid: String?
    var targetPath: String?
    var agentId: String?
}

extension HappyClawAPIClient {
    private static let uploadLimit = 16 * 1024 * 1024

    private static func isUnsupportedAttachmentUpload(_ error: any Error) -> Bool {
        guard let error = error as? HappyClawAPIError else { return false }
        // Legacy servers and SPA proxies can return a successful response with no upload payload.
        if case .decodingError = error { return true }
        return error.statusCode == 404 || error.statusCode == 405 || error.statusCode == 501
    }

    func prepareAttachments(_ images: [OutgoingImageAttachment]) async throws -> [OutgoingMessageAttachment]? {
        guard !images.isEmpty else { return nil }
        var result: [OutgoingMessageAttachment] = []
        for image in images {
            try Task.checkCancellation()
            guard !(unsupportedUploadUntil.map { $0 > .now } ?? false),
                  let data = Data(base64Encoded: image.data), !data.isEmpty else {
                result.append(.inline(image))
                continue
            }
            do {
                let item = try await uploadAttachmentSmart(data: data, filename: image.fileName, mimeType: image.mimeType)
                result.append(.ref(item, image.fileName))
            } catch where Self.isUnsupportedAttachmentUpload(error) {
                unsupportedUploadUntil = .now.advanced(by: .seconds(300))
                return images.map(OutgoingMessageAttachment.inline)
            }
        }
        return result
    }

    public func uploadAttachmentBinary(data: Data, filename: String? = nil, mimeType: String) async throws -> UploadedAttachmentRef {
        guard data.count <= Self.uploadLimit else { throw HappyClawAPIError.validationFailed("Attachment exceeds 16 MiB") }
        let name = (filename ?? "attachment").addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))
        return try await requestRawBody("POST", path: "/api/attachments/upload", bodyData: data,
            extraHeaders: ["Content-Type": mimeType, "X-Filename": name ?? "attachment"])
    }

    public func uploadAttachmentSmart(data: Data, filename: String? = nil, mimeType: String,
                                      config: AttachmentUploadConfig = .init(), onProgress: UploadProgress? = nil) async throws -> UploadedAttachmentRef {
        if data.count <= min(config.chunkThresholdBytes, Self.uploadLimit) {
            let result = try await uploadAttachmentBinary(data: data, filename: filename, mimeType: mimeType)
            onProgress?(data.count, data.count)
            return result
        }
        return try await uploadAttachmentChunked(data: data, filename: filename, mimeType: mimeType,
                                                 config: config, onProgress: onProgress)
    }

    private func sendChunks(total: Int, uploadId: String?, config: AttachmentUploadConfig, progress: UploadProgress?,
                            read: (Int, Int) throws -> Data) async throws -> String {
        let id = uploadId ?? UUID().uuidString
        guard (8...64).contains(id.utf8.count), id.utf8.allSatisfy({ byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
        }), total > 0, (1...Self.uploadLimit).contains(config.chunkSizeBytes) else {
            throw HappyClawAPIError.validationFailed("Invalid chunk upload parameters")
        }
        var offset = 0
        var conflicts = 0
        while offset < total {
            try Task.checkCancellation()
            let length = min(config.chunkSizeBytes, total - offset)
            let bytes = try read(offset, length)
            guard bytes.count == length else { throw CocoaError(.fileReadCorruptFile) }
            do {
                let ack: ChunkUploadAck = try await requestRawBody("POST", path: "/api/attachments/chunk", bodyData: bytes,
                    extraHeaders: ["Content-Type": "application/octet-stream", "X-Upload-Id": id, "X-Offset": String(offset)])
                guard let next = ack.size ?? ack.receivedBytes, next == offset + length else {
                    throw HappyClawAPIError.decodingError("Invalid acknowledged upload offset")
                }
                offset = next
            } catch let error as HappyClawAPIError where error.statusCode == 409 {
                guard conflicts < config.maxOffsetResyncAttempts,
                      case let .number(value) = error.extraFields["size"], let next = Int(exactly: value),
                      (0...total).contains(next) else { throw error }
                conflicts += 1
                offset = next
            }
            progress?(offset, total)
        }
        try Task.checkCancellation()
        return id
    }

    public func uploadAttachmentChunked(data: Data, filename: String? = nil, mimeType: String, uploadId: String? = nil,
                                        config: AttachmentUploadConfig = .init(), onProgress: UploadProgress? = nil) async throws -> UploadedAttachmentRef {
        let id = try await sendChunks(total: data.count, uploadId: uploadId, config: config, progress: onProgress) { offset, length in
            let start = data.startIndex + offset
            return data.subdata(in: start..<(start + length))
        }
        return try await request("POST", path: "/api/attachments/chunk/finish",
            body: FinishUpload(uploadId: id, size: data.count, filename: filename ?? "attachment", mimeType: mimeType))
    }

    private func sendFile(_ url: URL, filename: String, mimeType: String, uploadId: String?,
                          config: AttachmentUploadConfig, progress: UploadProgress?) async throws -> FinishUpload {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let total = Int(exactly: try file.seekToEnd()) else { throw CocoaError(.fileReadTooLarge) }
        let id = try await sendChunks(total: total, uploadId: uploadId, config: config, progress: progress) { offset, length in
            try file.seek(toOffset: UInt64(offset))
            return try file.read(upToCount: length) ?? Data()
        }
        return FinishUpload(uploadId: id, size: total, filename: filename, mimeType: mimeType)
    }

    public func uploadAttachmentFileChunked(fileURL: URL, filename: String? = nil, mimeType: String,
                                            uploadId: String? = nil, config: AttachmentUploadConfig = .init(),
                                            onProgress: UploadProgress? = nil) async throws -> UploadedAttachmentRef {
        let finish = try await sendFile(fileURL, filename: filename ?? fileURL.lastPathComponent, mimeType: mimeType,
                                        uploadId: uploadId, config: config, progress: onProgress)
        return try await request("POST", path: "/api/attachments/chunk/finish", body: finish)
    }

    public func uploadWorkspaceFileChunked(workspaceJid: String, sessionId: String? = nil, targetPath: String,
                                            fileURL: URL, filename: String, mimeType: String? = nil, uploadId: String? = nil,
                                            config: AttachmentUploadConfig = .init(), onProgress: UploadProgress? = nil) async throws -> UploadedWorkspaceFile {
        let mime = mimeType ?? "application/octet-stream"
        if !(unsupportedUploadUntil.map { $0 > .now } ?? false) {
            do {
                var finish = try await sendFile(fileURL, filename: filename, mimeType: mime,
                                                uploadId: uploadId, config: config, progress: onProgress)
                finish.workspaceJid = workspaceJid
                finish.agentId = sessionId
                finish.targetPath = targetPath
                let response: ChunkedWorkspaceFileResult = try await request("POST", path: "/api/attachments/chunk/finish", body: finish)
                invalidateResponseCache(forMutationPath: "/api/groups/\(encodePathSegment(workspaceJid))/files")
                return response.file
            } catch where Self.isUnsupportedAttachmentUpload(error) {
                unsupportedUploadUntil = .now.advanced(by: .seconds(300))
            }
        }
        try Task.checkCancellation()
        let files = try await uploadWorkspaceFile(workspaceJid: workspaceJid, fileName: filename,
            data: Data(contentsOf: fileURL, options: .mappedIfSafe), mimeType: mime, subpath: targetPath, sessionId: sessionId)
        guard let file = files.first else { throw HappyClawAPIError.decodingError("Missing uploaded file") }
        return file
    }
}
