import Compression
import Foundation

public enum DoubaoASRError: LocalizedError, Sendable {
    case invalidEndpoint
    case missingCredentials
    case serverError(code: UInt32, message: String)
    case sendFailed(String)
    case finalResultTimedOut
    case connectionClosed

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "豆包语音服务地址无效。"
        case .missingCredentials:
            return "请先在语音设置中填写豆包 App Key 与 Access Key。"
        case let .serverError(code, message):
            return "豆包语音识别错误 (\(code))：\(message)"
        case let .sendFailed(detail):
            return "豆包语音音频上行失败：\(detail)"
        case .finalResultTimedOut:
            return "等待豆包语音最终识别结果超时。"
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

    /// Builds a SAUC v3 full client JSON config frame (`compression = none`).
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
        var frame = Data([versionAndHeaderSize, 0x10, 0x10, 0x00])
        var lengthBE = UInt32(jsonData.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(jsonData)
        return frame
    }

    /// Builds a SAUC v3 raw PCM16 audio chunk frame; pass `isLast = true` to flush final recognition.
    public static func buildAudioChunkRequest(pcm16Data: Data, isLast: Bool) -> Data {
        let typeAndFlags: UInt8 = isLast ? 0x22 : 0x20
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

        var sequence: Int32?
        if (flags & 0x01) != 0 {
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
            guard let inflated = decompressGzip(rawPayload) else {
                throw DoubaoASRError.serverError(code: 0, message: "豆包返回帧 gzip 解压失败")
            }
            jsonData = inflated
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

    /// Streaming DEFLATE decompressor with dynamic output growth (never truncates high-ratio gzip frames).
    public static func decompressGzip(_ data: Data) -> Data? {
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

        let deflateData = Data(data[idx ..< (data.count - 8)])
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0, src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 8192
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuf.deallocate() }
        var output = Data()

        let ok = deflateData.withUnsafeBytes { rawBuf -> Bool in
            guard let srcBase = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
            stream.src_ptr = srcBase
            stream.src_size = deflateData.count

            while true {
                let srcBefore = stream.src_size
                stream.dst_ptr = dstBuf
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                let consumed = srcBefore - stream.src_size
                if produced > 0 {
                    output.append(dstBuf, count: produced)
                    // Check size cap BEFORE honoring COMPRESSION_STATUS_END so final chunk cannot exceed 8 MiB.
                    if output.count > 8 * 1024 * 1024 {
                        return false
                    }
                }
                if status == COMPRESSION_STATUS_END {
                    return true
                }
                if status != COMPRESSION_STATUS_OK {
                    return false
                }
                // No-progress guard: truncated or malformed stream that neither consumes input nor emits bytes.
                if consumed == 0 && produced == 0 {
                    return false
                }
            }
        }
        guard ok else { return nil }

        // Verify RFC 1952 gzip trailer ISIZE (last 4 bytes, little-endian mod 2^32) to catch truncated frames.
        let trailerStart = data.count - 4
        let expectedISize = UInt32(data[trailerStart])
            | (UInt32(data[trailerStart + 1]) << 8)
            | (UInt32(data[trailerStart + 2]) << 16)
            | (UInt32(data[trailerStart + 3]) << 24)
        let actualISize = UInt32(truncatingIfNeeded: output.count)
        guard expectedISize == actualISize else { return nil }
        return output
    }
}

/// Injectable WebSocket transport for `DoubaoStreamingASRClient` so streaming final-frame,
/// timeout, send-error, and receive-error paths remain 100% unit-testable offline.
public protocol DoubaoWebSocketTransport: Sendable {
    func resume()
    func send(_ data: Data) async throws
    func receive() async throws -> Data?
    func close()
}

private final class URLSessionDoubaoTransport: DoubaoWebSocketTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(request: URLRequest) {
        self.task = HappyClawAPIClient.defaultSession.webSocketTask(with: request)
    }

    func resume() {
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> Data? {
        let message = try await task.receive()
        switch message {
        case let .data(binary): return binary
        case .string: return nil
        @unknown default: return nil
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

/// Live streaming WebSocket client for ByteDance Doubao ASR 2.0.
public actor DoubaoStreamingASRClient {
    public typealias TransportFactory = @Sendable (URLRequest) -> any DoubaoWebSocketTransport

    private let endpointURL: URL
    private let appKey: String
    private let accessKey: String
    private let resourceId: String
    private let language: String
    private let transportFactory: TransportFactory
    private var transport: (any DoubaoWebSocketTransport)?
    private var receiveLoop: Task<Void, Never>?
    private var latestText: String = ""
    private var terminalError: (any Error)?
    private var didReceiveFinal = false
    private var isCancelled = false
    private var isFinishing = false
    private var connectionGeneration: UInt64 = 0
    private var finalWaiter: CheckedContinuation<String, any Error>?

    public init(
        endpointURL: URL,
        appKey: String,
        accessKey: String,
        resourceId: String = "volc.seedasr.sauc.duration",
        language: String = "zh-CN",
        transportFactory: TransportFactory? = nil
    ) {
        self.endpointURL = endpointURL
        self.appKey = appKey
        self.accessKey = accessKey
        self.resourceId = resourceId
        self.language = language
        self.transportFactory = transportFactory ?? { URLSessionDoubaoTransport(request: $0) }
    }

    deinit {
        receiveLoop?.cancel()
        transport?.close()
    }

    public func connect(
        onPartialText: @escaping @Sendable (String) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) async throws {
        guard !appKey.isEmpty, !accessKey.isEmpty else {
            throw DoubaoASRError.missingCredentials
        }
        // Tear down any prior connection before establishing a fresh transport.
        cancelImmediately()
        connectionGeneration &+= 1
        let connGen = connectionGeneration
        isCancelled = false
        isFinishing = false

        var request = URLRequest(url: endpointURL)
        request.timeoutInterval = 20
        request.setValue(appKey, forHTTPHeaderField: "X-Api-App-Key")
        request.setValue(accessKey, forHTTPHeaderField: "X-Api-Access-Key")
        request.setValue(resourceId, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Connect-Id")

        let initFrame = try DoubaoSAUCProtocol.buildFullClientRequest(language: language)

        let ws = transportFactory(request)
        self.transport = ws
        self.didReceiveFinal = false
        self.terminalError = nil
        self.latestText = ""
        ws.resume()

        do {
            try await ws.send(initFrame)
        } catch {
            ws.close()
            if self.connectionGeneration == connGen {
                self.transport = nil
            }
            throw error
        }

        guard self.connectionGeneration == connGen, !self.isCancelled, !Task.isCancelled else {
            ws.close()
            if self.connectionGeneration == connGen {
                self.transport = nil
            }
            throw CancellationError()
        }

        receiveLoop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    if let binary = try await ws.receive() {
                        if let parsed = try DoubaoSAUCProtocol.parseServerFrame(binary) {
                            await self?.handleParsedFrame(parsed, generation: connGen, onPartialText: onPartialText)
                            if parsed.isFinal {
                                return
                            }
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        await self?.handleTerminalError(error, generation: connGen)
                        if await self?.isCurrentConnection(connGen) == true {
                            onError(error.localizedDescription)
                        }
                    }
                    break
                }
            }
        }
    }

    private func isCurrentConnection(_ generation: UInt64) -> Bool {
        connectionGeneration == generation && !isCancelled
    }

    private func handleParsedFrame(
        _ frame: DoubaoSAUCProtocol.ServerFrame,
        generation: UInt64,
        onPartialText: @Sendable (String) -> Void
    ) {
        guard connectionGeneration == generation, !isCancelled else { return }
        if !frame.text.isEmpty {
            latestText = frame.text
            onPartialText(frame.text)
        }
        if frame.isFinal {
            didReceiveFinal = true
            if let waiter = finalWaiter {
                finalWaiter = nil
                waiter.resume(returning: latestText)
            }
        }
    }

    private func handleTerminalError(_ error: any Error, generation: UInt64) {
        guard connectionGeneration == generation, !isCancelled else { return }
        terminalError = error
        if let waiter = finalWaiter {
            finalWaiter = nil
            waiter.resume(throwing: error)
        }
    }

    /// Sends a PCM16 chunk and propagates transport failures rather than swallowing them.
    public func sendPCM16Chunk(_ pcm16Data: Data) async throws {
        guard !isCancelled, let activeTransport = transport else { throw DoubaoASRError.connectionClosed }
        guard !pcm16Data.isEmpty else { return }
        let sendGen = connectionGeneration
        let frame = DoubaoSAUCProtocol.buildAudioChunkRequest(pcm16Data: pcm16Data, isLast: false)
        do {
            try await activeTransport.send(frame)
        } catch {
            let wrapped = DoubaoASRError.sendFailed(error.localizedDescription)
            handleTerminalError(wrapped, generation: sendGen)
            throw wrapped
        }
    }

    /// Sends the final flush packet and awaits the server's `isFinal` frame (with bounded timeout & instant cancellation).
    public func finishAndClose(timeoutSeconds: Double = 3.0) async throws -> String {
        guard !isFinishing else {
            throw CancellationError()
        }
        if let err = terminalError {
            cancelImmediately()
            throw err
        }
        if isCancelled || Task.isCancelled {
            cancelImmediately()
            throw CancellationError()
        }
        guard let activeTransport = transport else {
            return latestText
        }

        isFinishing = true
        let finishGen = connectionGeneration
        defer {
            if connectionGeneration == finishGen {
                isFinishing = false
                cancelImmediately()
            }
        }

        let finalFrame = DoubaoSAUCProtocol.buildAudioChunkRequest(pcm16Data: Data(), isLast: true)
        do {
            try await activeTransport.send(finalFrame)
        } catch {
            let wrapped = DoubaoASRError.sendFailed(error.localizedDescription)
            handleTerminalError(wrapped, generation: finishGen)
            throw wrapped
        }

        if connectionGeneration != finishGen || isCancelled || Task.isCancelled {
            throw CancellationError()
        }
        if didReceiveFinal {
            return latestText
        }
        if let err = terminalError {
            throw err
        }
        if transport == nil {
            throw CancellationError()
        }

        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeoutSeconds))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.timeoutFinalWaiter(generation: finishGen)
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if connectionGeneration != finishGen || isCancelled || Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else if didReceiveFinal {
                    cont.resume(returning: latestText)
                } else if let err = terminalError {
                    cont.resume(throwing: err)
                } else if transport == nil || finalWaiter != nil {
                    cont.resume(throwing: CancellationError())
                } else {
                    finalWaiter = cont
                }
            }
        } onCancel: {
            Task { await self.cancelIfMatching(generation: finishGen) }
        }
    }

    private func cancelIfMatching(generation: UInt64) {
        guard connectionGeneration == generation else { return }
        cancelImmediately()
    }

    private func timeoutFinalWaiter(generation: UInt64) {
        guard connectionGeneration == generation, let waiter = finalWaiter else { return }
        finalWaiter = nil
        waiter.resume(throwing: DoubaoASRError.finalResultTimedOut)
    }

    public func cancelImmediately() {
        isCancelled = true
        if let waiter = finalWaiter {
            finalWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
        receiveLoop?.cancel()
        receiveLoop = nil
        transport?.close()
        transport = nil
    }
}
