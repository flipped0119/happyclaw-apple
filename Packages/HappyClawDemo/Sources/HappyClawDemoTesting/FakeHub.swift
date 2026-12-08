import Foundation
import HappyClawKit

/// Reusable per-test fake HTTP + WebSocket transport hub (RFC-0001 §3.4 / #81 / R0-7.3).
///
/// Replaces global mutable `URLProtocol` subclasses and `nonisolated(unsafe)` handlers in unit
/// tests: each test creates an isolated `FakeHub`, registers exact `METHOD path` JSON fixtures or
/// custom closures, and inspects `recordedRequests` without needing `.serialized`.
public final class FakeHub: HTTPTransport, EventTransport, @unchecked Sendable {
    public struct RouteKey: Hashable, Sendable {
        public let method: String
        public let path: String

        public init(method: String, path: String) {
            self.method = method.uppercased()
            self.path = path
        }
    }

    public typealias RouteHandler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var routes: [RouteKey: RouteHandler] = [:]
    private var fallbackHandler: RouteHandler?
    private var requests: [URLRequest] = []
    private var pendingFrames: [EventTransportFrame] = []
    private var connections: [UUID: FakeEventConnection] = [:]
    private var wsRequests: [URLRequest] = []

    public init(fallback: RouteHandler? = nil) {
        self.fallbackHandler = fallback
    }

    /// Registers a static JSON response for an exact `METHOD path` key.
    @discardableResult
    public func register(
        _ method: String,
        _ path: String,
        status: Int = 200,
        headers: [String: String] = [:],
        json: String
    ) -> Self {
        register(method, path, status: status, headers: headers, data: Data(json.utf8))
    }

    /// Registers static response bytes for an exact `METHOD path` key.
    @discardableResult
    public func register(
        _ method: String,
        _ path: String,
        status: Int = 200,
        headers: [String: String] = [:],
        data: Data
    ) -> Self {
        register(method, path) { request in
            Self.response(for: request, status: status, headers: headers, data: data)
        }
    }

    /// Registers a dynamic handler for an exact `METHOD path` key.
    @discardableResult
    public func register(
        _ method: String,
        _ path: String,
        handler: @escaping RouteHandler
    ) -> Self {
        lock.withLock {
            routes[RouteKey(method: method, path: path)] = handler
        }
        return self
    }

    /// Sets or replaces the catch-all handler used when no exact `METHOD path` matches.
    @discardableResult
    public func setFallback(_ handler: @escaping RouteHandler) -> Self {
        lock.withLock { fallbackHandler = handler }
        return self
    }

    public var recordedRequests: [URLRequest] {
        lock.withLock { requests }
    }

    public var recordedWebSocketRequests: [URLRequest] {
        lock.withLock { wsRequests }
    }

    public func requestCount(method: String? = nil, path: String? = nil) -> Int {
        lock.withLock {
            requests.filter { req in
                let methodOK = method == nil || (req.httpMethod ?? "GET").uppercased() == method!.uppercased()
                let pathOK = path == nil || req.url?.path == path
                return methodOK && pathOK
            }.count
        }
    }

    // MARK: - HTTPTransport

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handler: RouteHandler? = lock.withLock {
            requests.append(request)
            let key = RouteKey(method: request.httpMethod ?? "GET", path: request.url?.path ?? "/")
            return routes[key] ?? fallbackHandler
        }
        guard let handler else {
            return Self.response(
                for: request,
                status: 404,
                json: #"{"error":"FakeHub: no handler for route"}"#
            )
        }
        return try await handler(request)
    }

    // MARK: - EventTransport

    public func enqueueWebSocketFrame(_ text: String) {
        let active: [FakeEventConnection] = lock.withLock {
            if connections.isEmpty {
                pendingFrames.append(.text(text))
                return []
            }
            return Array(connections.values)
        }
        for conn in active {
            conn.push(.text(text))
        }
    }

    public func disconnectWebSockets(error: any Error = URLError(.networkConnectionLost)) {
        let active: [FakeEventConnection] = lock.withLock {
            let list = Array(connections.values)
            connections.removeAll()
            return list
        }
        for conn in active {
            conn.fail(error)
        }
    }

    public func connect(request: URLRequest) -> any EventTransportConnection {
        let id = UUID()
        let initialFrames: [EventTransportFrame] = lock.withLock {
            wsRequests.append(request)
            let queued = pendingFrames
            pendingFrames.removeAll()
            return queued
        }
        let connection = FakeEventConnection(initialFrames: initialFrames) { [weak self] in
            self?.lock.withLock { _ = self?.connections.removeValue(forKey: id) }
        }
        lock.withLock { connections[id] = connection }
        return connection
    }

    // MARK: - Response Helpers

    public static func response(
        for request: URLRequest,
        status: Int = 200,
        headers: [String: String] = [:],
        json: String
    ) -> (Data, HTTPURLResponse) {
        response(for: request, status: status, headers: headers, data: Data(json.utf8))
    }

    public static func response(
        for request: URLRequest,
        status: Int = 200,
        headers: [String: String] = [:],
        data: Data
    ) -> (Data, HTTPURLResponse) {
        var merged = headers
        if !merged.keys.contains(where: { $0.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
            merged["Content-Type"] = "application/json"
        }
        let url = request.url ?? URL(string: "https://claw.example.com")!
        let http = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: merged
        )!
        return (data, http)
    }
}

private final class FakeEventConnection: EventTransportConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [EventTransportFrame]
    private var closed = false
    private var terminalError: (any Error)?
    private var waiter: CheckedContinuation<EventTransportFrame, any Error>?
    private let onClose: @Sendable () -> Void

    init(initialFrames: [EventTransportFrame], onClose: @escaping @Sendable () -> Void) {
        self.queue = initialFrames
        self.onClose = onClose
    }

    func open() async throws {
        let err: (any Error)? = lock.withLock { closed ? (terminalError ?? CancellationError()) : nil }
        if let err { throw err }
    }

    func push(_ frame: EventTransportFrame) {
        let pending: CheckedContinuation<EventTransportFrame, any Error>? = lock.withLock {
            guard !closed else { return nil }
            if let waiter {
                self.waiter = nil
                return waiter
            }
            queue.append(frame)
            return nil
        }
        pending?.resume(returning: frame)
    }

    func fail(_ error: any Error) {
        let pending: CheckedContinuation<EventTransportFrame, any Error>? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            terminalError = error
            let w = waiter
            waiter = nil
            return w
        }
        pending?.resume(throwing: error)
    }

    func receive() async throws -> EventTransportFrame {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Action {
                    case yield(EventTransportFrame)
                    case fail(any Error)
                    case park
                }
                let action: Action = lock.withLock {
                    if !queue.isEmpty {
                        return .yield(queue.removeFirst())
                    }
                    if closed {
                        return .fail(terminalError ?? CancellationError())
                    }
                    waiter = continuation
                    return .park
                }
                switch action {
                case let .yield(frame):
                    continuation.resume(returning: frame)
                case let .fail(err):
                    continuation.resume(throwing: err)
                case .park:
                    break
                }
            }
        } onCancel: {
            close()
        }
    }

    func close() {
        let pending: CheckedContinuation<EventTransportFrame, any Error>? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            terminalError = terminalError ?? CancellationError()
            let w = waiter
            waiter = nil
            return w
        }
        pending?.resume(throwing: CancellationError())
        onClose()
    }
}
