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

public struct PreparedAttachmentRef: Codable, Sendable, Equatable {
    public let ref: String
    public let mimeType: String
    public let name: String?
    public let size: Int
    public let width: Int?
    public let height: Int?

    public init(ref: String, mimeType: String, name: String? = nil, size: Int, width: Int? = nil, height: Int? = nil) {
        self.ref = ref
        self.mimeType = mimeType
        self.name = name
        self.size = size
        self.width = width
        self.height = height
    }
}

public enum PreparedMessageAttachment: Codable, Sendable, Equatable {
    case inline
    case ref(PreparedAttachmentRef)

    func asOutgoing(fallback image: OutgoingImageAttachment?) -> OutgoingMessageAttachment? {
        switch self {
        case .inline:
            return image.map(OutgoingMessageAttachment.inline)
        case let .ref(item):
            return .ref(
                UploadedAttachmentRef(
                    ref: item.ref, sha256: nil, mimeType: item.mimeType,
                    name: item.name, size: item.size, width: item.width, height: item.height, url: nil
                ),
                item.name
            )
        }
    }
}

enum OutgoingMessageAttachment: Encodable {
    case inline(OutgoingImageAttachment)
    case ref(UploadedAttachmentRef, String?)

    var asPrepared: PreparedMessageAttachment {
        switch self {
        case .inline:
            return .inline
        case let .ref(item, filename):
            return .ref(PreparedAttachmentRef(
                ref: item.ref, mimeType: item.mimeType, name: item.name ?? filename,
                size: item.size, width: item.width, height: item.height
            ))
        }
    }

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

private enum ChunkUploadFallbackSignal: Error {
    case unsupportedRoute(HappyClawAPIError)
}

extension HappyClawAPIClient {
    private static let uploadLimit = 16 * 1024 * 1024

    private static func isUnsupportedAttachmentUpload(_ error: any Error) -> Bool {
        if error is ChunkUploadFallbackSignal { return true }
        guard let error = error as? HappyClawAPIError else { return false }
        return error.statusCode == 404 || error.statusCode == 405 || error.statusCode == 501
    }

    private static func isUnsupportedChunkRoute(_ error: any Error) -> Bool {
        if error is ChunkUploadFallbackSignal { return true }
        guard let error = error as? HappyClawAPIError else { return false }
        return error.statusCode == 404 || error.statusCode == 405 || error.statusCode == 501
    }

    private static func unwrapFallbackError(_ error: any Error) -> any Error {
        if case let ChunkUploadFallbackSignal.unsupportedRoute(underlying) = error { return underlying }
        return error
    }

    private static func isHTMLFallbackResponse(data: Data, http: HTTPURLResponse) -> Bool {
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           contentType.contains("text/html") || contentType.contains("application/xhtml") {
            return true
        }
        if let prefix = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           prefix.hasPrefix("<") {
            return true
        }
        return false
    }

    private func postChunkRoute<Response: Decodable>(
        path: String,
        bodyData: Data,
        headers: [String: String],
        allowHTMLFallback: Bool,
        treatDecodeErrorAsUnsupported: Bool = false
    ) async throws -> Response {
        var req = URLRequest(url: baseURL.appending(path: path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))),
                             cachePolicy: .reloadIgnoringLocalCacheData)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.httpShouldHandleCookies = false
        if let token = currentSessionToken() { Self.applyAuthHeader(token: token, to: &req) }
        for (key, value) in headers { req.setValue(value, forHTTPHeaderField: key) }
        applyTraceParentIfEnabled(to: &req)
        let wire = try await Self.executeWireRequest(req, method: "POST", logTitle: "POST \(path)", transport: transport)
        let http = wire.http
        if http.statusCode == 401 {
            clearResponseCache()
            throw HappyClawAPIError.unauthorized
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let parsed = Self.parseErrorEnvelope(data: wire.data, response: http, decoder: decoder)
            let apiError = HappyClawAPIError.serverError(
                status: http.statusCode,
                message: parsed.message ?? "上传失败",
                code: parsed.code,
                retryAfter: parsed.retryAfter,
                extra: parsed.extra
            )
            if http.statusCode == 404 || http.statusCode == 405 || http.statusCode == 501 {
                throw ChunkUploadFallbackSignal.unsupportedRoute(apiError)
            }
            throw apiError
        }
        if Self.isHTMLFallbackResponse(data: wire.data, http: http) {
            if allowHTMLFallback {
                throw ChunkUploadFallbackSignal.unsupportedRoute(.decodingError("Unexpected HTML response"))
            }
            throw HappyClawAPIError.decodingError("Unexpected HTML response")
        }
        do {
            return try decoder.decode(Response.self, from: wire.data)
        } catch {
            let apiError = HappyClawAPIError.decodingError(error.localizedDescription)
            if treatDecodeErrorAsUnsupported {
                throw ChunkUploadFallbackSignal.unsupportedRoute(apiError)
            }
            throw apiError
        }
    }

    private static func readBoundedFile(_ url: URL, maxBytes: Int?) throws -> Data {
        if let maxBytes, maxBytes < 0 {
            throw HappyClawAPIError.validationFailed("Invalid upload byte limit")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if let maxBytes {
            var data = Data()
            let readChunkSize = 512 * 1024
            while true {
                let remaining = maxBytes - data.count
                let toRead = remaining == 0 ? 1 : min(readChunkSize, remaining)
                let piece = try handle.read(upToCount: toRead) ?? Data()
                if piece.isEmpty { break }
                if data.count > maxBytes - piece.count {
                    throw HappyClawAPIError.serverError(status: 413, message: "文件超过 50 MB 上限，请压缩后再上传", code: "FILE_TOO_LARGE")
                }
                data.append(piece)
            }
            return data
        }
        return try handle.readToEnd() ?? Data()
    }

    private static func validateAttachmentReceipt(_ item: UploadedAttachmentRef, expectedSize: Int, chunked: Bool) throws -> UploadedAttachmentRef {
        let trimmedRef = item.ref.trimmingCharacters(in: .whitespacesAndNewlines)
        let validRef = !trimmedRef.isEmpty && trimmedRef != "." && trimmedRef != ".." && !trimmedRef.contains("/")
        guard validRef, item.size == expectedSize else {
            if chunked {
                throw HappyClawAPIError.serverError(
                    status: 500,
                    message: "附件上传回执异常，请确认历史记录后再重试",
                    code: "INVALID_UPLOAD_RECEIPT"
                )
            }
            throw HappyClawAPIError.decodingError("Invalid attachment upload receipt")
        }
        return item
    }

    func prepareAttachments(
        _ images: [OutgoingImageAttachment],
        existingPreparedByIndex: [Int: PreparedMessageAttachment] = [:],
        beforeStep: (@Sendable () async throws -> Void)? = nil,
        beforeChunkFinish: (@Sendable () async throws -> Void)? = nil,
        afterChunkFinish: (@Sendable (_ definitiveOutcome: Bool) async throws -> Void)? = nil,
        onItemPrepared: (@Sendable (_ index: Int, _ prepared: PreparedMessageAttachment) async throws -> Void)? = nil
    ) async throws -> [OutgoingMessageAttachment]? {
        guard !images.isEmpty else { return nil }
        var result: [OutgoingMessageAttachment] = []
        for (index, image) in images.enumerated() {
            try Task.checkCancellation()
            if let existing = existingPreparedByIndex[index],
               let outgoing = existing.asOutgoing(fallback: image) {
                result.append(outgoing)
                continue
            }
            try await beforeStep?()
            guard !(unsupportedUploadUntil.map { $0 > .now } ?? false),
                  let data = Data(base64Encoded: image.data), !data.isEmpty else {
                try await onItemPrepared?(index, .inline)
                result.append(.inline(image))
                continue
            }
            do {
                let item = try await uploadAttachmentSmartInternal(
                    data: data, filename: image.fileName, mimeType: image.mimeType,
                    beforeStep: beforeStep, beforeChunkFinish: beforeChunkFinish,
                    afterChunkFinish: afterChunkFinish,
                    onChunkFinished: { receipt in
                        let prepared = OutgoingMessageAttachment.ref(receipt, image.fileName).asPrepared
                        try await onItemPrepared?(index, prepared)
                    }
                )
                let outgoing = OutgoingMessageAttachment.ref(item, image.fileName)
                if data.count <= min(AttachmentUploadConfig().chunkThresholdBytes, Self.uploadLimit) {
                    try await onItemPrepared?(index, outgoing.asPrepared)
                }
                result.append(outgoing)
            } catch where Self.isUnsupportedAttachmentUpload(error) {
                unsupportedUploadUntil = .now.advanced(by: .seconds(300))
                try await beforeStep?()
                if result.isEmpty {
                    for i in images.indices { try await onItemPrepared?(i, .inline) }
                    return images.map(OutgoingMessageAttachment.inline)
                }
                // Preserve already-persisted refs for earlier indices; fall back remaining items to inline.
                for i in index..<images.count {
                    try await onItemPrepared?(i, .inline)
                    result.append(.inline(images[i]))
                }
                return result
            } catch {
                throw Self.unwrapFallbackError(error)
            }
        }
        return result
    }

    private func uploadAttachmentSmartInternal(
        data: Data, filename: String? = nil, mimeType: String,
        config: AttachmentUploadConfig = .init(), onProgress: UploadProgress? = nil,
        beforeStep: (@Sendable () async throws -> Void)? = nil,
        beforeChunkFinish: (@Sendable () async throws -> Void)? = nil,
        afterChunkFinish: (@Sendable (_ definitiveOutcome: Bool) async throws -> Void)? = nil,
        onChunkFinished: (@Sendable (UploadedAttachmentRef) async throws -> Void)? = nil
    ) async throws -> UploadedAttachmentRef {
        try await beforeStep?()
        if data.count <= min(config.chunkThresholdBytes, Self.uploadLimit) {
            guard data.count <= Self.uploadLimit else { throw HappyClawAPIError.validationFailed("Attachment exceeds 16 MiB") }
            let name = (filename ?? "attachment").addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))
            let result: UploadedAttachmentRef = try await postChunkRoute(
                path: "/api/attachments/upload",
                bodyData: data,
                headers: ["Content-Type": mimeType, "X-Filename": name ?? "attachment"],
                allowHTMLFallback: true,
                treatDecodeErrorAsUnsupported: true
            )
            let validated = try Self.validateAttachmentReceipt(result, expectedSize: data.count, chunked: false)
            onProgress?(data.count, data.count)
            return validated
        }
        let id = try await sendChunks(total: data.count, uploadId: nil, config: config, progress: onProgress, beforeStep: beforeStep) { offset, length in
            let start = data.startIndex + offset
            return data.subdata(in: start..<(start + length))
        }
        try await beforeStep?()
        try await beforeChunkFinish?()
        let body = try JSONEncoder().encode(
            FinishUpload(uploadId: id, size: data.count, filename: filename ?? "attachment", mimeType: mimeType)
        )
        do {
            let result: UploadedAttachmentRef = try await postChunkRoute(
                path: "/api/attachments/chunk/finish", bodyData: body,
                headers: ["Content-Type": "application/json"], allowHTMLFallback: false
            )
            let validated = try Self.validateAttachmentReceipt(result, expectedSize: data.count, chunked: true)
            // Persist the completed ref BEFORE clearing the in-flight chunk-finish fence.
            try await onChunkFinished?(validated)
            try await afterChunkFinish?(true)
            return validated
        } catch where HappyClawAPIClient.isRetryableSendError(error) {
            // A transport timeout or 502/503/504 after `/chunk/finish` leaves commit state ambiguous;
            // surface a non-retryable error so outbox auto-replay never re-uploads under a new uploadId.
            try? await afterChunkFinish?(false)
            throw HappyClawAPIError.serverError(
                status: 500,
                message: "附件上传完成状态未确认，请稍后确认历史记录后再重试",
                code: "AMBIGUOUS_CHUNK_FINISH"
            )
        } catch {
            // Definitive non-commit rejections (e.g. 401/400/404/405/413/422/501) clear the in-flight finish fence;
            // ambiguous 200 decode/receipt errors keep the fence set.
            let isDefinitiveRejection: Bool = {
                if error is ChunkUploadFallbackSignal { return true }
                guard let apiError = error as? HappyClawAPIError else { return false }
                switch apiError {
                case .unauthorized, .validationFailed:
                    return true
                case let .serverError(status, _, code, _, _):
                    return status < 500 && code != "INVALID_UPLOAD_RECEIPT" && code != "AMBIGUOUS_CHUNK_FINISH"
                default:
                    return false
                }
            }()
            try? await afterChunkFinish?(isDefinitiveRejection)
            throw error
        }
    }

    public func uploadAttachmentBinary(data: Data, filename: String? = nil, mimeType: String) async throws -> UploadedAttachmentRef {
        guard data.count <= Self.uploadLimit else { throw HappyClawAPIError.validationFailed("Attachment exceeds 16 MiB") }
        let name = (filename ?? "attachment").addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))
        let result: UploadedAttachmentRef = try await requestRawBody("POST", path: "/api/attachments/upload", bodyData: data,
            extraHeaders: ["Content-Type": mimeType, "X-Filename": name ?? "attachment"])
        return try Self.validateAttachmentReceipt(result, expectedSize: data.count, chunked: false)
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

    public func sendMessage(
        workspaceJid: String,
        sessionId: String,
        content: String,
        attachments: [OutgoingImageAttachment] = [],
        followUpBehavior: FollowUpMode = .queue,
        clientMessageId: String? = nil,
        retryTransientErrors: Bool = true,
        preparedAttachmentsByIndex: [Int: PreparedMessageAttachment] = [:],
        beforeAttachmentStep: (@Sendable () async throws -> Void)? = nil,
        beforeChunkFinish: (@Sendable () async throws -> Void)? = nil,
        afterChunkFinish: (@Sendable (_ definitiveOutcome: Bool) async throws -> Void)? = nil,
        onItemPrepared: (@Sendable (_ index: Int, _ prepared: PreparedMessageAttachment) async throws -> Void)? = nil,
        beforeMessageDispatch: (@Sendable () async throws -> Void)?
    ) async throws -> MessageCreateResponse {
        struct SendBody: Encodable {
            let chatJid: String
            let agentId: String
            let content: String
            let attachments: [OutgoingMessageAttachment]?
            let followUpBehavior: String
            let clientMessageId: String
        }
        let idempotencyKey = clientMessageId ?? UUID().uuidString.lowercased()
        let outgoingAttachments = try await prepareAttachments(
            attachments,
            existingPreparedByIndex: preparedAttachmentsByIndex,
            beforeStep: beforeAttachmentStep,
            beforeChunkFinish: beforeChunkFinish,
            afterChunkFinish: afterChunkFinish,
            onItemPrepared: onItemPrepared
        )
        try await beforeMessageDispatch?()
        let body = SendBody(
            chatJid: workspaceJid,
            agentId: sessionId,
            content: content,
            attachments: outgoingAttachments,
            followUpBehavior: followUpBehavior.rawValue,
            clientMessageId: idempotencyKey
        )
        do {
            return try await request("POST", path: "/api/messages", body: body)
        } catch let err as URLError where retryTransientErrors && Self.isTransientNetworkError(err) {
            try? await Task.sleep(nanoseconds: 450_000_000)
            try await beforeMessageDispatch?()
            return try await request("POST", path: "/api/messages", body: body)
        }
    }

    private func sendChunks(total: Int, uploadId: String?, config: AttachmentUploadConfig, progress: UploadProgress?,
                            beforeStep: (@Sendable () async throws -> Void)? = nil,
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
            try await beforeStep?()
            let length = min(config.chunkSizeBytes, total - offset)
            let bytes = try read(offset, length)
            guard bytes.count == length else { throw CocoaError(.fileReadCorruptFile) }
            do {
                let ack: ChunkUploadAck = try await postChunkRoute(
                    path: "/api/attachments/chunk",
                    bodyData: bytes,
                    headers: ["Content-Type": "application/octet-stream", "X-Upload-Id": id, "X-Offset": String(offset)],
                    allowHTMLFallback: true
                )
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
        do {
            let id = try await sendChunks(total: data.count, uploadId: uploadId, config: config, progress: onProgress) { offset, length in
                let start = data.startIndex + offset
                return data.subdata(in: start..<(start + length))
            }
            let body = try JSONEncoder().encode(
                FinishUpload(uploadId: id, size: data.count, filename: filename ?? "attachment", mimeType: mimeType)
            )
            let result: UploadedAttachmentRef = try await postChunkRoute(
                path: "/api/attachments/chunk/finish", bodyData: body,
                headers: ["Content-Type": "application/json"], allowHTMLFallback: false
            )
            return try Self.validateAttachmentReceipt(result, expectedSize: data.count, chunked: true)
        } catch {
            throw Self.unwrapFallbackError(error)
        }
    }

    private func sendFile(_ url: URL, filename: String, mimeType: String, uploadId: String?,
                          maxBytes: Int?, config: AttachmentUploadConfig, progress: UploadProgress?,
                          beforeStep: (@Sendable () async throws -> Void)? = nil) async throws -> FinishUpload? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var statBuf = stat()
        let initialMeta: (size: off_t, sec: Int, nsec: Int)? = fstat(file.fileDescriptor, &statBuf) == 0
            ? (statBuf.st_size, statBuf.st_mtimespec.tv_sec, statBuf.st_mtimespec.tv_nsec)
            : nil
        func verifyFileUnchanged() throws {
            guard let initialMeta else { return }
            var currentStat = stat()
            guard fstat(file.fileDescriptor, &currentStat) == 0,
                  currentStat.st_size == initialMeta.size,
                  currentStat.st_mtimespec.tv_sec == initialMeta.sec,
                  currentStat.st_mtimespec.tv_nsec == initialMeta.nsec else {
                throw HappyClawAPIError.serverError(
                    status: 409,
                    message: "文件在上传过程中被修改，请重新选择后再上传",
                    code: "FILE_MODIFIED_DURING_UPLOAD"
                )
            }
        }
        guard let total = Int(exactly: try file.seekToEnd()) else { throw CocoaError(.fileReadTooLarge) }
        if let maxBytes, total > maxBytes {
            throw HappyClawAPIError.serverError(status: 413, message: "文件超过 50 MB 上限，请压缩后再上传", code: "FILE_TOO_LARGE")
        }
        if total == 0 { return nil }
        let id = try await sendChunks(total: total, uploadId: uploadId, config: config, progress: progress, beforeStep: beforeStep) { offset, length in
            try verifyFileUnchanged()
            try file.seek(toOffset: UInt64(offset))
            let chunk = try file.read(upToCount: length) ?? Data()
            try verifyFileUnchanged()
            return chunk
        }
        try verifyFileUnchanged()
        return FinishUpload(uploadId: id, size: total, filename: filename, mimeType: mimeType)
    }

    public func uploadAttachmentFileChunked(fileURL: URL, filename: String? = nil, mimeType: String,
                                            uploadId: String? = nil, config: AttachmentUploadConfig = .init(),
                                            onProgress: UploadProgress? = nil) async throws -> UploadedAttachmentRef {
        do {
            guard let finish = try await sendFile(fileURL, filename: filename ?? fileURL.lastPathComponent, mimeType: mimeType,
                                                  uploadId: uploadId, maxBytes: nil, config: config, progress: onProgress) else {
                throw HappyClawAPIError.validationFailed("Invalid chunk upload parameters")
            }
            let body = try JSONEncoder().encode(finish)
            let result: UploadedAttachmentRef = try await postChunkRoute(
                path: "/api/attachments/chunk/finish", bodyData: body,
                headers: ["Content-Type": "application/json"], allowHTMLFallback: false
            )
            return try Self.validateAttachmentReceipt(result, expectedSize: finish.size, chunked: true)
        } catch {
            throw Self.unwrapFallbackError(error)
        }
    }

    private static func validateWorkspaceFileReceipt(_ file: UploadedWorkspaceFile, expectedSize: Int, chunked: Bool) throws -> UploadedWorkspaceFile {
        let validName = !file.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let validPath = !file.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let validSize = file.size == nil || file.size == expectedSize
        guard validName && validPath && validSize else {
            if chunked {
                throw HappyClawAPIError.serverError(
                    status: 500,
                    message: "文件上传回执异常，请刷新文件列表确认后重试",
                    code: "INVALID_UPLOAD_RECEIPT"
                )
            }
            throw HappyClawAPIError.decodingError("Invalid workspace file upload receipt")
        }
        return file
    }

    private func uploadWorkspaceFileMultipartStrict(
        workspaceJid: String,
        fileName: String,
        data: Data,
        mimeType: String,
        subpath: String,
        sessionId: String?
    ) async throws -> UploadedWorkspaceFile {
        enum Entry: Decodable {
            case result(UploadedWorkspaceFile)
            case name(String)
            init(from decoder: Decoder) throws {
                if let name = try? decoder.singleValueContainer().decode(String.self) {
                    self = .name(name)
                    return
                }
                self = .result(try UploadedWorkspaceFile(from: decoder))
            }
        }
        struct Envelope: Decodable { let files: [Entry]? }

        let encoded = encodePathSegment(workspaceJid)
        let boundary = "HappyClawBoundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let safeName = fileName
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        var body = Data()
        if !subpath.isEmpty {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"path\"\r\n\r\n".utf8))
            body.append(Data("\(subpath)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"files\"; filename=\"\(safeName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var queryItems: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty { queryItems.append(URLQueryItem(name: "agentId", value: sessionId)) }
        let envelope: Envelope = try await requestRawBody(
            "POST",
            path: "/api/groups/\(encoded)/files",
            queryItems: queryItems,
            bodyData: body,
            extraHeaders: ["Content-Type": "multipart/form-data; boundary=\(boundary)"]
        )
        guard let first = envelope.files?.first else {
            throw HappyClawAPIError.decodingError("Missing uploaded file receipt")
        }
        let fallbackPath: (String) -> String = { name in subpath.isEmpty ? name : "\(subpath)/\(name)" }
        let file: UploadedWorkspaceFile
        switch first {
        case let .result(result):
            file = result
        case let .name(name):
            file = UploadedWorkspaceFile(name: name, path: fallbackPath(name), size: data.count)
        }
        return try Self.validateWorkspaceFileReceipt(file, expectedSize: data.count, chunked: false)
    }

    public func uploadWorkspaceFileChunked(workspaceJid: String, sessionId: String? = nil, targetPath: String,
                                            fileURL: URL, filename: String, mimeType: String? = nil, uploadId: String? = nil,
                                            maxBytes: Int? = nil, config: AttachmentUploadConfig = .init(),
                                            onProgress: UploadProgress? = nil,
                                            beforeStep: (@Sendable () async throws -> Void)? = nil) async throws -> UploadedWorkspaceFile {
        if let maxBytes, maxBytes < 0 {
            throw HappyClawAPIError.validationFailed("Invalid upload byte limit")
        }
        let mime = mimeType ?? "application/octet-stream"
        if !(unsupportedUploadUntil.map { $0 > .now } ?? false) {
            do {
                try await beforeStep?()
                if var finish = try await sendFile(fileURL, filename: filename, mimeType: mime,
                                                   uploadId: uploadId, maxBytes: maxBytes, config: config,
                                                   progress: onProgress, beforeStep: beforeStep) {
                    try await beforeStep?()
                    finish.workspaceJid = workspaceJid
                    finish.agentId = sessionId
                    finish.targetPath = targetPath
                    let body = try JSONEncoder().encode(finish)
                    let response: ChunkedWorkspaceFileResult = try await postChunkRoute(
                        path: "/api/attachments/chunk/finish",
                        bodyData: body,
                        headers: ["Content-Type": "application/json"],
                        allowHTMLFallback: false
                    )
                    let validated = try Self.validateWorkspaceFileReceipt(response.file, expectedSize: finish.size, chunked: true)
                    invalidateResponseCache(forMutationPath: "/api/groups/\(encodePathSegment(workspaceJid))/files")
                    return validated
                }
                // Zero-byte file: exit chunk path cleanly and use multipart once below without touching capability cache.
            } catch where Self.isUnsupportedChunkRoute(error) {
                unsupportedUploadUntil = .now.advanced(by: .seconds(300))
            } catch {
                throw Self.unwrapFallbackError(error)
            }
        }
        try Task.checkCancellation()
        try await beforeStep?()
        let data = try Self.readBoundedFile(fileURL, maxBytes: maxBytes)
        try await beforeStep?()
        return try await uploadWorkspaceFileMultipartStrict(
            workspaceJid: workspaceJid, fileName: filename, data: data,
            mimeType: mime, subpath: targetPath, sessionId: sessionId
        )
    }
}
