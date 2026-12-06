import Compression
import Foundation

public enum DoubaoASRError: LocalizedError, Sendable {
    case invalidEndpoint
    case missingCredentials
    case serverError(code: UInt32, message: String)
    case connectionClosed

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "豆包语音服务地址无效。"
        case .missingCredentials:
            return "请先在语音设置中填写豆包 App Key 与 Access Key。"
        case let .serverError(code, message):
            return "豆包语音识别错误 (\(code))：\(message)"
        case .connectionClosed:
            return "豆包语音连接已关闭。"
        }
    }
}

/// Binary WebSocket framing codec and streaming client for ByteDance Volcano Engine
/// Doubao Streaming ASR 2.0 (SAUC v3: `wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async`).
public enum DoubaoSAUCProtocol {
    static let versionAndHeaderSize: UInt8 = 0x11 // v1 (0001) + 4-byte header (0001)

    public enum MessageType: UInt8, Sendable {
        case fullClientRequest = 0x1
        case audioOnlyRequest = 0x2
        case fullServerResponse = 0x9
        case errorResponse = 0xF
    }

    public struct ServerFrame: Sendable, Equatable {
        public let text: String
        public let isFinal: Bool
        public let sequence: Int32?

        public init(text: String, isFinal: Bool, sequence: Int32? = nil) {
            self.text = text
            self.isFinal = isFinal
            self.sequence = sequence
        }
    }

    /// Builds a SAUC v3 full client JSON config frame (`compression = none` for zero-overhead reliability).
    public static func buildFullClientRequest(
        language: String = "zh-CN",
        enableITN: Bool = true,
        enablePunc: Bool = true
    ) throws -> Data {
        let payloadObj: [String: Any] = [
            "user": ["uid": "happyclaw-apple"],
            "audio": [
                "format": "pcm",
                "rate": 16_000,
                "bits": 16,
                "channel": 1,
                "language": language,
            ],
            "request": [
                "model_name": "bigmodel",
                "enable_itn": enableITN,
                "enable_punc": enablePunc,
                "enable_ddc": true,
                "result_type": "full",
            ],
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: payloadObj)
        // Byte 0: 0x11 (v1, header 4B)
        // Byte 1: 0x10 (full client request, flags=0)
        // Byte 2: 0x10 (JSON serialization=1, no compression=0)
        // Byte 3: 0x00 (reserved)
        var frame = Data([versionAndHeaderSize, 0x10, 0x10, 0x00])
        var lengthBE = UInt32(jsonData.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(jsonData)
        return frame
    }

    /// Builds a SAUC v3 raw PCM16 audio chunk frame; pass `isLast = true` to flush final recognition.
    public static func buildAudioChunkRequest(pcm16Data: Data, isLast: Bool) -> Data {
        // Message type 0x2 (audio only), flags: 0x0 normal, 0x2 last packet
        let typeAndFlags: UInt8 = isLast ? 0x22 : 0x20
        // Serialization 0x0 (none/raw PCM), compression 0x0 (none)
        var frame = Data([versionAndHeaderSize, typeAndFlags, 0x00, 0x00])
        var lengthBE = UInt32(pcm16Data.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(pcm16Data)
        return frame
    }

    /// Parses a binary response frame returned by Doubao SAUC v3 WebSocket.
    public static func parseServerFrame(_ data: Data) throws -> ServerFrame? {
        guard data.count >= 4 else { return nil }
        let headerWords = Int(data[0] & 0x0F)
        let headerSize = max(4, headerWords * 4)
        guard data.count >= headerSize else { return nil }

        let messageType = data[1] >> 4
        let flags = data[1] & 0x0F
        let compression = data[2] & 0x0F

        var offset = headerSize

        if messageType == MessageType.errorResponse.rawValue {
            guard data.count >= offset + 8 else {
                throw DoubaoASRError.serverError(code: 0, message: "服务端返回未知错误帧")
            }
            let code = readUInt32BE(data, at: offset)
            let msgLen = Int(readUInt32BE(data, at: offset + 4))
            offset += 8
            let sliceEnd = min(data.count, offset + max(0, msgLen))
            let rawMsg = data[offset ..< sliceEnd]
            let msg = String(data: rawMsg, encoding: .utf8) ?? "错误码 \(code)"
            throw DoubaoASRError.serverError(code: code, message: msg)
        }

        guard messageType == MessageType.fullServerResponse.rawValue else {
            return nil
        }

        // Flags bit 0 (0x1) or 0x3 indicate a 4-byte sequence number precedes payload length.
        var sequence: Int32?
        if (flags & 0x01) != 0 || (flags & 0x02) != 0 {
            guard data.count >= offset + 4 else { return nil }
            sequence = Int32(bitPattern: readUInt32BE(data, at: offset))
            offset += 4
        }

        guard data.count >= offset + 4 else { return nil }
        let payloadLen = Int(readUInt32BE(data, at: offset))
        offset += 4
        guard payloadLen > 0, data.count >= offset + payloadLen else { return nil }

        let rawPayload = Data(data[offset ..< (offset + payloadLen)])
        let jsonData: Data
        if compression == 0x1 {
            jsonData = decompressGzip(rawPayload) ?? rawPayload
        } else {
            jsonData = rawPayload
        }

        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        let resultDict = obj["result"] as? [String: Any]
        let text = (resultDict?["text"] as? String) ?? ""
        let isFinal = (flags & 0x02) != 0 || ((sequence ?? 1) < 0)
        return ServerFrame(text: text, isFinal: isFinal, sequence: sequence)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset]) << 24
        let b1 = UInt32(data[offset + 1]) << 16
        let b2 = UInt32(data[offset + 2]) << 8
        let b3 = UInt32(data[offset + 3])
        return b0 | b1 | b2 | b3
    }

    private static func decompressGzip(_ data: Data) -> Data? {
        // Strip minimal 10-byte gzip header if present and inflate raw DEFLATE stream via Apple Compression.
        guard data.count > 18, data[0] == 0x1F, data[1] == 0x8B else { return nil }
        var idx = 10
        let flg = data[3]
        if (flg & 0x04) != 0 {
            guard data.count > idx + 2 else { return nil }
            let xlen = Int(data[idx]) | (Int(data[idx + 1]) << 8)
            idx += 2 + xlen
        }
        if (flg & 0x08) != 0 {
            while idx < data.count && data[idx] != 0 { idx += 1 }
            idx += 1
        }
        if (flg & 0x10) != 0 {
            while idx < data.count && data[idx] != 0 { idx += 1 }
            idx += 1
        }
        if (flg & 0x02) != 0 { idx += 2 }
        guard idx < data.count - 8 else { return nil }

        let deflateSlice = data[idx ..< (data.count - 8)]
        let dstCapacity = max(4096, deflateSlice.count * 8)
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dstBuffer.deallocate() }

        let decodedSize = deflateSlice.withUnsafeBytes { rawBuf -> Int in
            guard let srcPtr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                dstBuffer,
                dstCapacity,
                srcPtr,
                deflateSlice.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
        guard decodedSize > 0 else { return nil }
        return Data(bytes: dstBuffer, count: decodedSize)
    }
}

/// Live streaming WebSocket client for ByteDance Doubao ASR 2.0.
public actor DoubaoStreamingASRClient {
    private let endpointURL: URL
    private let appKey: String
    private let accessKey: String
    private let resourceId: String
    private let language: String
    private var task: URLSessionWebSocketTask?
    private var receiveLoop: Task<Void, Never>?
    private var latestText: String = ""

    public init(
        endpointURL: URL,
        appKey: String,
        accessKey: String,
        resourceId: String = "volc.seedasr.sauc.duration",
        language: String = "zh-CN"
    ) {
        self.endpointURL = endpointURL
        self.appKey = appKey
        self.accessKey = accessKey
        self.resourceId = resourceId
        self.language = language
    }

    public func connect(
        onPartialText: @escaping @Sendable (String) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) async throws {
        guard !appKey.isEmpty, !accessKey.isEmpty else {
            throw DoubaoASRError.missingCredentials
        }
        var request = URLRequest(url: endpointURL)
        request.timeoutInterval = 20
        request.setValue(appKey, forHTTPHeaderField: "X-Api-App-Key")
        request.setValue(accessKey, forHTTPHeaderField: "X-Api-Access-Key")
        request.setValue(resourceId, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Connect-Id")

        let wsTask = HappyClawAPIClient.defaultSession.webSocketTask(with: request)
        self.task = wsTask
        wsTask.resume()

        let initFrame = try DoubaoSAUCProtocol.buildFullClientRequest(language: language)
        try await wsTask.send(.data(initFrame))

        receiveLoop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await wsTask.receive()
                    switch message {
                    case let .data(binary):
                        if let parsed = try DoubaoSAUCProtocol.parseServerFrame(binary), !parsed.text.isEmpty {
                            await self?.updateLatestText(parsed.text)
                            onPartialText(parsed.text)
                        }
                    case .string:
                        break
                    @unknown default:
                        break
                    }
                } catch {
                    if !Task.isCancelled {
                        onError(error.localizedDescription)
                    }
                    break
                }
            }
        }
    }

    private func updateLatestText(_ text: String) {
        latestText = text
    }

    public func sendPCM16Chunk(_ pcm16Data: Data) async {
        guard let task, !pcm16Data.isEmpty else { return }
        let frame = DoubaoSAUCProtocol.buildAudioChunkRequest(pcm16Data: pcm16Data, isLast: false)
        try? await task.send(.data(frame))
    }

    public func finishAndClose() async -> String {
        if let task {
            let finalFrame = DoubaoSAUCProtocol.buildAudioChunkRequest(pcm16Data: Data(), isLast: true)
            try? await task.send(.data(finalFrame))
            // Brief window for final punctuated transcript to arrive.
            try? await Task.sleep(for: .milliseconds(350))
            task.cancel(with: .normalClosure, reason: nil)
        }
        receiveLoop?.cancel()
        receiveLoop = nil
        task = nil
        return latestText
    }
}
