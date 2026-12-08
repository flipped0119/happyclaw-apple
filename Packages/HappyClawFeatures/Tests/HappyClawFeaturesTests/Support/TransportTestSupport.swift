import Foundation
import HappyClawKit

/// Thread-safe mutable container for concurrent test captures (R0-7.3).
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    @discardableResult
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        try lock.withLock { try body(&storage) }
    }
}

/// Per-test isolated `HTTPTransport` stub (R0-7.3).
final class StubHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var _handler: Handler?
    private var _clearCacheCount = 0

    init(handler: Handler? = nil) {
        self._handler = handler
    }

    var handler: Handler? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    var responseHandler: (@Sendable (URLRequest) async throws -> (HTTPURLResponse, Data))? {
        get { nil }
        set {
            if let newValue {
                handler = { req in
                    let (resp, data) = try await newValue(req)
                    return (data, resp)
                }
            } else {
                handler = nil
            }
        }
    }

    var statusBodyHandler: (@Sendable (URLRequest) async throws -> (Int, String))? {
        get { nil }
        set {
            if let newValue {
                handler = { req in
                    let (status, text) = try await newValue(req)
                    return StubHTTPTransport.response(for: req, status: status, body: text)
                }
            } else {
                handler = nil
            }
        }
    }

    var clearCacheCount: Int {
        lock.withLock { _clearCacheCount }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let current = lock.withLock({ _handler }) else {
            throw URLError(.badServerResponse)
        }
        return try await current(request)
    }

    func clearCache() {
        lock.withLock { _clearCacheCount += 1 }
    }

    static func response(
        for request: URLRequest,
        status: Int = 200,
        body: String,
        contentType: String = "application/json",
        headers: [String: String] = [:]
    ) -> (Data, HTTPURLResponse) {
        response(for: request, status: status, data: Data(body.utf8), contentType: contentType, headers: headers)
    }

    static func response(
        for request: URLRequest,
        status: Int = 200,
        data: Data,
        contentType: String = "application/json",
        headers: [String: String] = [:]
    ) -> (Data, HTTPURLResponse) {
        var merged = headers
        if merged["Content-Type"] == nil && !contentType.isEmpty {
            merged["Content-Type"] = contentType
        }
        let url = request.url ?? URL(string: "https://example.invalid")!
        let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: merged)!
        return (data, http)
    }
}
