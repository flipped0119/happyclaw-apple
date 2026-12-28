import Foundation

/// Low-level HTTP transport boundary injected into `HappyClawAPIClient` (RFC-0001 §3.4 / #81).
///
/// Production sessions inject `URLSessionHTTPTransport`; interactive Demo injects `DemoHub`;
/// unit tests inject isolated per-test `ClosureHTTPTransport` or `FakeHub` instances with zero
/// global `URLProtocol` state (R0-7.3).
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func clearCache()
}

public extension HTTPTransport {
    func clearCache() {}
}

/// Thrown by `URLSessionHTTPTransport` when `URLSession` returns a non-HTTP `URLResponse`.
public struct NonHTTPResponseError: Error, Sendable {
    public init() {}
}

/// Live `URLSession`-backed `HTTPTransport`.
public struct URLSessionHTTPTransport: HTTPTransport, Sendable {
    public let session: URLSession
    public let authorizedBaseURL: URL?
    private let redirectDelegate: DeviceSecretRedirectDelegate?

    public init(
        session: URLSession = HappyClawAPIClient.defaultSession,
        authorizedBaseURL: URL? = nil,
        redirectDelegate: DeviceSecretRedirectDelegate? = nil
    ) {
        self.session = session
        self.authorizedBaseURL = authorizedBaseURL
        self.redirectDelegate = redirectDelegate
    }

    public func makeRedirectDelegate(for request: URLRequest) -> DeviceSecretRedirectDelegate? {
        if let redirectDelegate {
            return redirectDelegate
        }
        if HCDeviceSecretRedirectPolicy.carriesDeviceSecret(request) || authorizedBaseURL != nil {
            return DeviceSecretRedirectDelegate(authorizedBaseURL: authorizedBaseURL)
        }
        return nil
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let activeDelegate = makeRedirectDelegate(for: request)

        let data: Data
        let response: URLResponse
        do {
            if let activeDelegate {
                (data, response) = try await session.data(for: request, delegate: activeDelegate)
            } else {
                (data, response) = try await session.data(for: request)
            }
        } catch {
            if let blocked = activeDelegate?.consumeLatestBlockedError() {
                throw blocked
            }
            throw error
        }
        if let blocked = activeDelegate?.consumeLatestBlockedError() {
            throw blocked
        }
        guard let http = response as? HTTPURLResponse else {
            throw NonHTTPResponseError()
        }
        return (data, http)
    }

    public func clearCache() {
        session.configuration.urlCache?.removeAllCachedResponses()
    }
}

/// Per-test / inline closure-backed `HTTPTransport` with no global mutable state.
public struct ClosureHTTPTransport: HTTPTransport, Sendable {
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public init(_ handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await handler(request)
    }
}

/// Raw WebSocket frame delivered by an `EventTransportConnection`.
public enum EventTransportFrame: Sendable, Equatable {
    case text(String)
    case data(Data)
}

/// One live or simulated WebSocket connection created by an `EventTransport`.
///
/// Termination contract: `close()` MUST unblock any suspended `receive()` call by throwing
/// (typically `CancellationError` or a transport error) so `EventFrameSequence` exits promptly
/// when the client disconnects or reconnects.
public protocol EventTransportConnection: Sendable {
    /// RFC 6455 close status code reported by the remote peer when the connection closed
    /// (e.g. `1001` Going Away, `1008` Policy Violation, `4001` auth error), or `nil` when
    /// the close was client-initiated or carried no peer close frame.
    var closeCode: Int? { get }
    func open() async throws
    func receive() async throws -> EventTransportFrame
    func sendText(_ text: String) async throws
    func sendPing() async throws
    func probePing(timeout: Duration) async throws
    func close()
}

public extension EventTransportConnection {
    var closeCode: Int? { nil }
    func sendText(_ text: String) async throws {}
    func sendPing() async throws {}
    func probePing(timeout: Duration) async throws { try await sendPing() }
    var frames: EventFrameSequence { EventFrameSequence(connection: self) }
}

/// Pull-based `AsyncSequence` of raw WebSocket frames over an `EventTransportConnection`.
public struct EventFrameSequence: AsyncSequence, Sendable {
    public typealias Element = EventTransportFrame

    private let connection: any EventTransportConnection

    public init(connection: any EventTransportConnection) {
        self.connection = connection
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        private let connection: any EventTransportConnection

        init(connection: any EventTransportConnection) {
            self.connection = connection
        }

        public mutating func next() async throws -> EventTransportFrame? {
            try Task.checkCancellation()
            return try await connection.receive()
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(connection: connection)
    }
}

/// Injectable WebSocket/event transport boundary for `HappyClawWebSocketClient` (RFC-0001 §3.4 / #81).
public protocol EventTransport: Sendable {
    func connect(request: URLRequest) -> any EventTransportConnection
}

/// Closure-backed `EventTransport` for unit tests and previews.
public struct ClosureEventTransport: EventTransport, Sendable {
    private let connector: @Sendable (URLRequest) -> any EventTransportConnection

    public init(_ connector: @escaping @Sendable (URLRequest) -> any EventTransportConnection) {
        self.connector = connector
    }

    public func connect(request: URLRequest) -> any EventTransportConnection {
        connector(request)
    }
}

/// Live `URLSessionWebSocketTask`-backed `EventTransport`.
public struct URLSessionEventTransport: EventTransport, Sendable {
    public let session: URLSession?

    public init(session: URLSession? = nil) {
        self.session = session
    }

    public func connect(request: URLRequest) -> any EventTransportConnection {
        URLSessionWebSocketTransport(request: request, customSession: session)
    }
}

/// Paired HTTP + WebSocket transports injected into session and store layers.
public struct HappyClawTransports: Sendable {
    public let http: any HTTPTransport
    public let events: any EventTransport
    public let enableResponseCacheByDefault: Bool
    /// Controls whether sessions backed by this transport persist state to disk, iCloud KVS,
    /// durable outbox storage, extension keychains, or push-token registrations.
    /// Live transports persist (`true`); ephemeral/simulated transports such as `DemoHub` set `false`.
    public let persistsState: Bool

    public init(
        http: any HTTPTransport,
        events: any EventTransport,
        enableResponseCacheByDefault: Bool = false,
        persistsState: Bool = true
    ) {
        self.http = http
        self.events = events
        self.enableResponseCacheByDefault = enableResponseCacheByDefault
        self.persistsState = persistsState
    }

    public static func live(
        session: URLSession = HappyClawAPIClient.defaultSession,
        authorizedBaseURL: URL? = nil
    ) -> HappyClawTransports {
        let isDefault = session === HappyClawAPIClient.defaultSession
        return HappyClawTransports(
            http: URLSessionHTTPTransport(session: session, authorizedBaseURL: authorizedBaseURL),
            events: URLSessionEventTransport(session: isDefault ? nil : session),
            enableResponseCacheByDefault: isDefault,
            persistsState: true
        )
    }
}
