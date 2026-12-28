import Foundation
import os

/// Immutable per-session snapshot of device-binding headers used by `DeviceBoundEventTransport`.
public struct DeviceBindingTransportSnapshot: Equatable, Sendable {
    public let sessionGeneration: UInt64
    public let authorizedBaseURL: URL
    public let deviceId: String
    public let deviceSecret: String
    public let bindingId: String

    public init(
        sessionGeneration: UInt64,
        authorizedBaseURL: URL,
        deviceId: String,
        deviceSecret: String,
        bindingId: String
    ) {
        self.sessionGeneration = sessionGeneration
        self.authorizedBaseURL = authorizedBaseURL
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingId = bindingId
    }
}

/// Thread-safe source of the current session's device-binding snapshot and monotonic generation.
public protocol DeviceBindingSnapshotProvider: Sendable {
    var currentGeneration: UInt64 { get }
    func currentBindingSnapshot() -> DeviceBindingTransportSnapshot?
}

/// Lock-protected mutable provider shared between an `AccountSession` coordinator and its
/// `DeviceBoundEventTransport`. Advancing generation immediately prevents any older session's
/// transport instance from attaching device credentials to a same-origin reconnect (RFC-0002 §4.3).
public final class MutableDeviceBindingSnapshotProvider: DeviceBindingSnapshotProvider, Sendable {
    private struct Storage: Sendable {
        var generation: UInt64
        var snapshot: DeviceBindingTransportSnapshot?
        var lastHandshakeBindingId: String?
    }

    private let state: OSAllocatedUnfairLock<Storage>

    public init(initialGeneration: UInt64 = 1, snapshot: DeviceBindingTransportSnapshot? = nil) {
        self.state = OSAllocatedUnfairLock(initialState: Storage(generation: initialGeneration, snapshot: snapshot, lastHandshakeBindingId: nil))
    }

    public var currentGeneration: UInt64 {
        state.withLock { $0.generation }
    }

    public var lastHandshakeBindingId: String? {
        state.withLock { $0.lastHandshakeBindingId }
    }

    public func recordHandshakeBindingId(_ bindingId: String?, expectedGeneration: UInt64) {
        state.withLock { storage in
            guard storage.generation == expectedGeneration else { return }
            storage.lastHandshakeBindingId = bindingId
        }
    }

    public func currentBindingSnapshot() -> DeviceBindingTransportSnapshot? {
        state.withLock { storage in
            guard let snapshot = storage.snapshot, snapshot.sessionGeneration == storage.generation else {
                return nil
            }
            return snapshot
        }
    }

    /// Installs a snapshot for the active generation (ignored if `snapshot.sessionGeneration` is stale).
    @discardableResult
    public func install(_ snapshot: DeviceBindingTransportSnapshot) -> Bool {
        state.withLock { storage in
            guard snapshot.sessionGeneration == storage.generation else {
                return false
            }
            storage.snapshot = snapshot
            return true
        }
    }

    /// Clears the current binding snapshot without changing the generation.
    public func clearSnapshot() {
        state.withLock {
            $0.snapshot = nil
            $0.lastHandshakeBindingId = nil
        }
    }

    /// Advances the session generation and clears any previous binding snapshot, immediately
    /// isolating older `DeviceBoundEventTransport` instances bound to prior generations.
    @discardableResult
    public func advanceGeneration() -> UInt64 {
        state.withLock { storage in
            storage.generation &+= 1
            storage.snapshot = nil
            storage.lastHandshakeBindingId = nil
            return storage.generation
        }
    }
}

/// `EventTransport` decorator bound to one immutable `expectedSessionGeneration` and
/// `authorizedBaseURL` (RFC-0002 §4.3).
///
/// Injects `X-HC-Device-Id`, `X-HC-Device-Secret`, and `X-HC-Binding-Id` onto the WebSocket
/// handshake request only when:
/// 1. `provider.currentGeneration == expectedSessionGeneration`
/// 2. `snapshot.sessionGeneration == expectedSessionGeneration`
/// 3. The request URL matches both `self.authorizedBaseURL` and `snapshot.authorizedBaseURL`
///    under normalized `https↔wss` / `http↔ws` origin, default port, and authorized `basePath`.
/// Otherwise strips any existing device-binding headers before forwarding to `base`.
public struct DeviceBoundEventTransport: EventTransport, Sendable {
    public let base: any EventTransport
    public let provider: any DeviceBindingSnapshotProvider
    public let expectedSessionGeneration: UInt64
    public let authorizedBaseURL: URL

    public init(
        base: any EventTransport,
        provider: any DeviceBindingSnapshotProvider,
        expectedSessionGeneration: UInt64,
        authorizedBaseURL: URL
    ) {
        self.base = base
        self.provider = provider
        self.expectedSessionGeneration = expectedSessionGeneration
        self.authorizedBaseURL = authorizedBaseURL
    }

    public static let authorizedBaseURLPropertyKey = "io.happyclaw.device-bound.authorized-base-url"

    public func decoratedRequest(for request: URLRequest) -> URLRequest {
        var decorated = request
        HCDeviceSecretRedirectPolicy.stripDeviceBindingHeaders(from: &decorated)

        guard provider.currentGeneration == expectedSessionGeneration,
              let snapshot = provider.currentBindingSnapshot(),
              snapshot.sessionGeneration == expectedSessionGeneration,
              let requestURL = decorated.url,
              HCDeviceSecretRedirectPolicy.matchesAuthorizedEndpoint(
                  candidateURL: requestURL,
                  authorizedBaseURL: authorizedBaseURL
              ),
              HCDeviceSecretRedirectPolicy.matchesAuthorizedEndpoint(
                  candidateURL: requestURL,
                  authorizedBaseURL: snapshot.authorizedBaseURL
              ),
              !snapshot.deviceId.isEmpty,
              !snapshot.bindingId.isEmpty,
              APNsIdentityHashing.isValidDeviceSecretHex(snapshot.deviceSecret) else {
            return decorated
        }

        decorated.setValue(snapshot.deviceId, forHTTPHeaderField: HCDeviceSecretRedirectPolicy.deviceIdHeader)
        decorated.setValue(snapshot.deviceSecret, forHTTPHeaderField: HCDeviceSecretRedirectPolicy.deviceSecretHeader)
        decorated.setValue(snapshot.bindingId, forHTTPHeaderField: HCDeviceSecretRedirectPolicy.bindingIdHeader)
        if let mutable = (decorated as NSURLRequest).mutableCopy() as? NSMutableURLRequest {
            URLProtocol.setProperty(authorizedBaseURL, forKey: Self.authorizedBaseURLPropertyKey, in: mutable)
            decorated = mutable as URLRequest
        }
        return decorated
    }

    public func connect(request: URLRequest) -> any EventTransportConnection {
        let decorated = decoratedRequest(for: request)
        if let mutable = provider as? MutableDeviceBindingSnapshotProvider {
            mutable.recordHandshakeBindingId(
                decorated.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.bindingIdHeader),
                expectedGeneration: expectedSessionGeneration
            )
        }
        return base.connect(request: decorated)
    }
}

// MARK: - WebSocket Handshake Redirect Guard (RFC-0002 §4.3)

/// Rejects cross-origin, protocol-downgrade, and out-of-basePath HTTP redirects during
/// `URLSessionWebSocketTask` handshakes carrying `X-HC-Device-Secret`.
extension URLSessionWebSocketTransport {
    static func shouldAllowWebSocketHandshakeRedirect(
        originalRequest: URLRequest,
        response: HTTPURLResponse,
        newRequest: URLRequest,
        authorizedBaseURL: URL? = nil
    ) -> Bool {
        let resolvedBase = authorizedBaseURL
            ?? (URLProtocol.property(forKey: DeviceBoundEventTransport.authorizedBaseURLPropertyKey, in: originalRequest) as? URL)
        return HCDeviceSecretRedirectPolicy.shouldAllowRedirect(
            originalRequest: originalRequest,
            response: response,
            newRequest: newRequest,
            authorizedBaseURL: resolvedBase
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let original = task.originalRequest ?? task.currentRequest ?? request
        if Self.shouldAllowWebSocketHandshakeRedirect(
            originalRequest: original,
            response: response,
            newRequest: request
        ) {
            completionHandler(request)
            return
        }
        task.cancel()
        completionHandler(nil)
    }
}
