import Compression
import Foundation
import Testing
@testable import HappyClawKit

private final class MockDoubaoTransport: DoubaoWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var incomingQueue: [Result<Data?, any Error>] = []
    private var receiveWaiter: CheckedContinuation<Data?, any Error>?
    private var sentFrames: [Data] = []
    private var failSendError: (any Error)?
    private var closed = false
    private var onSendHook: (@Sendable (Data) -> Void)?

    func setFailSend(_ error: (any Error)?) {
        lock.withLock { failSendError = error }
    }

    func setOnSend(_ hook: (@Sendable (Data) -> Void)?) {
        lock.withLock { onSendHook = hook }
    }

    func enqueueIncoming(_ item: Result<Data?, any Error>) {
        let waiter: CheckedContinuation<Data?, any Error>? = lock.withLock {
            if let existing = receiveWaiter {
                receiveWaiter = nil
                return existing
            }
            incomingQueue.append(item)
            return nil
        }
        if let waiter {
            waiter.resume(with: item)
        }
    }

    func sentCount() -> Int {
        lock.withLock { sentFrames.count }
    }

    func isClosed() -> Bool {
        lock.withLock { closed }
    }

    func resume() {}

    func send(_ data: Data) async throws {
        let (err, hook): ((any Error)?, (@Sendable (Data) -> Void)?) = lock.withLock {
            if let failSendError {
                return (failSendError, nil)
            }
            sentFrames.append(data)
            return (nil, onSendHook)
        }
        if let err {
            throw err
        }
        hook?(data)
    }

    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Result<Data?, any Error>? = lock.withLock {
                if !incomingQueue.isEmpty {
                    return incomingQueue.removeFirst()
                }
                if closed {
                    return .failure(CancellationError())
                }
                receiveWaiter = cont
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
    }

    func close() {
        let waiter: CheckedContinuation<Data?, any Error>? = lock.withLock {
            closed = true
            let pending = receiveWaiter
            receiveWaiter = nil
            return pending
        }
        waiter?.resume(throwing: CancellationError())
    }
}

private func buildGzipFrame(from raw: Data) -> Data {
    // Minimal RFC 1952 gzip container wrapping raw DEFLATE output from Apple Compression.
    var compressed = Data()
    var stream = compression_stream(
        dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
        dst_size: 0,
        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
        src_size: 0,
        state: nil
    )
    precondition(compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK)
    defer { compression_stream_destroy(&stream) }

    let chunkSize = 8192
    let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
    defer { dstBuf.deallocate() }

    raw.withUnsafeBytes { rawBuf in
        stream.src_ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress!
        stream.src_size = raw.count
        while true {
            stream.dst_ptr = dstBuf
            stream.dst_size = chunkSize
            let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = chunkSize - stream.dst_size
            if produced > 0 {
                compressed.append(dstBuf, count: produced)
            }
            if status == COMPRESSION_STATUS_END { break }
            precondition(status == COMPRESSION_STATUS_OK)
        }
    }

    var gzip = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
    gzip.append(compressed)
    // 8-byte trailer (CRC32 + ISIZE placeholder; decompressGzip strips header/trailer and inflates payload)
    var isizeLE = UInt32(truncatingIfNeeded: raw.count).littleEndian
    gzip.append(Data(repeating: 0, count: 4))
    withUnsafeBytes(of: &isizeLE) { gzip.append(contentsOf: $0) }
    return gzip
}

private func buildDoubaoServerResponseFrame(text: String, isFinal: Bool, sequence: Int32) -> Data {
    let payload = Data(#"{"result":{"text":"\#(text)"}}"#.utf8)
    let flags: UInt8 = isFinal ? 0x03 : 0x01
    var frame = Data([0x11, (0x09 << 4) | flags, 0x10, 0x00])
    var seqBE = sequence.bigEndian
    withUnsafeBytes(of: &seqBE) { frame.append(contentsOf: $0) }
    var lenBE = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
    frame.append(payload)
    return frame
}

@Suite("DoubaoStreamingASR")
struct DoubaoStreamingASRTests {
    @Test("decompressGzip inflates multi-chunk (>8 KiB) payloads and rejects non-gzip, truncated, and >8 MiB payloads")
    func gzipStreamingDecompressionEdgeCases() {
        // 1. Multi-chunk payload spanning > 3x 8 KiB output chunks
        let largeText = String(repeating: "HappyClaw-豆包流式识别测试-0123456789-", count: 1000)
        let original = Data(largeText.utf8)
        #expect(original.count > 24_000)
        let gzipped = buildGzipFrame(from: original)
        let inflated = DoubaoSAUCProtocol.decompressGzip(gzipped)
        #expect(inflated == original)

        // 2. Non-gzip magic header returns nil
        #expect(DoubaoSAUCProtocol.decompressGzip(Data("plain json text not gzip".utf8)) == nil)

        // 3. Truncated gzip stream returns nil (no infinite loop / no crash)
        let truncated = Data(gzipped.prefix(max(19, gzipped.count / 2)))
        #expect(DoubaoSAUCProtocol.decompressGzip(truncated) == nil)

        // 4. Payload expanding past 8 MiB guard returns nil
        let bombRaw = Data(repeating: 0x41, count: 8 * 1024 * 1024 + 4096)
        let bombGzip = buildGzipFrame(from: bombRaw)
        #expect(DoubaoSAUCProtocol.decompressGzip(bombGzip) == nil)
    }

    @Test("finishAndClose awaits isFinal frame and cleans up transport cleanly")
    func finishAndCloseReceivesFinalFrame() async throws {
        let mock = MockDoubaoTransport()
        mock.setOnSend { frame in
            // Detect last audio frame (type 0x2, flag 0x2 => 0x22)
            if frame.count >= 2 && frame[1] == 0x22 {
                mock.enqueueIncoming(.success(buildDoubaoServerResponseFrame(text: "最终带标点文本。", isFinal: true, sequence: -2)))
            }
        }

        let client = DoubaoStreamingASRClient(
            endpointURL: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!,
            appKey: "app-key",
            accessKey: "access-key",
            transportFactory: { _ in mock }
        )

        try await client.connect(onPartialText: { _ in }, onError: { _ in })
        try await client.sendPCM16Chunk(Data([0x00, 0x01, 0x02, 0x03]))
        let result = try await client.finishAndClose(timeoutSeconds: 2.0)

        #expect(result == "最终带标点文本。")
        #expect(mock.isClosed() == true)
        #expect(mock.sentCount() == 3) // init + 1 audio chunk + final flush
    }

    @Test("finishAndClose throws finalResultTimedOut when server never sends isFinal")
    func finishAndCloseTimesOut() async throws {
        let mock = MockDoubaoTransport()
        let client = DoubaoStreamingASRClient(
            endpointURL: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!,
            appKey: "app-key",
            accessKey: "access-key",
            transportFactory: { _ in mock }
        )

        try await client.connect(onPartialText: { _ in }, onError: { _ in })

        var timedOut = false
        do {
            _ = try await client.finishAndClose(timeoutSeconds: 0.15)
        } catch DoubaoASRError.finalResultTimedOut {
            timedOut = true
        }
        #expect(timedOut == true)
        #expect(mock.isClosed() == true)
    }

    @Test("sendPCM16Chunk propagates sendFailed and finishAndClose surfaces receive loop errors")
    func sendAndReceiveErrorsPropagate() async throws {
        // 1. Send error propagation
        let sendFailMock = MockDoubaoTransport()
        let client1 = DoubaoStreamingASRClient(
            endpointURL: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!,
            appKey: "app-key",
            accessKey: "access-key",
            transportFactory: { _ in sendFailMock }
        )
        try await client1.connect(onPartialText: { _ in }, onError: { _ in })
        sendFailMock.setFailSend(URLError(.networkConnectionLost))

        var gotSendFailed = false
        do {
            try await client1.sendPCM16Chunk(Data([0x01, 0x02]))
        } catch DoubaoASRError.sendFailed {
            gotSendFailed = true
        }
        #expect(gotSendFailed == true)
        await client1.cancelImmediately()

        // 2. Receive loop error immediately wakes finishAndClose waiter with terminalError
        let recvFailMock = MockDoubaoTransport()
        recvFailMock.setOnSend { frame in
            if frame.count >= 2 && frame[1] == 0x22 {
                recvFailMock.enqueueIncoming(.failure(DoubaoASRError.serverError(code: 4001, message: "auth expired")))
            }
        }
        let client2 = DoubaoStreamingASRClient(
            endpointURL: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!,
            appKey: "app-key",
            accessKey: "access-key",
            transportFactory: { _ in recvFailMock }
        )
        try await client2.connect(onPartialText: { _ in }, onError: { _ in })

        var gotServerErr = false
        do {
            _ = try await client2.finishAndClose(timeoutSeconds: 2.0)
        } catch let DoubaoASRError.serverError(code, _) where code == 4001 {
            gotServerErr = true
        }
        #expect(gotServerErr == true)
        #expect(recvFailMock.isClosed() == true)
    }
}
