import Foundation

/// Optional server capabilities declared via `GET /api/capabilities` or an embedded `features`
/// block on `GET /api/auth/me` (RFC-0001 W7 / R0-4.4).
///
/// Feature availability is decided strictly from declared capabilities — never from server
/// version strings or error-body text.
public enum ServerCapability: String, CaseIterable, Codable, Sendable, Hashable {
    case wsResume = "ws_resume"
    case hydrate = "hydrate"
    case includeSessions = "include_sessions"
    case agentsPaging = "agents_paging"
    case bearerAuth = "bearer_auth"
    case apns = "apns"
    case pairCodes = "pair_codes"
    case audio = "audio"
    case passkeyBridge = "passkey_bridge"
}

/// Capability document describing which optional HappyClaw endpoints the connected server exposes.
public struct ServerCapabilities: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    /// `true` when decoded from an explicit server capability document (`/api/capabilities` or
    /// `auth/me.features`). `false` when synthesized as `.undeclaredFallback` because an older
    /// server returned 404/405/501 for `/api/capabilities`.
    public let isDeclared: Bool
    /// Raw feature map (`feature_name -> supported`), preserving unknown future server capabilities.
    public let features: [String: Bool]

    public init(
        protocolVersion: Int = 1,
        isDeclared: Bool = true,
        features: [String: Bool]
    ) {
        self.protocolVersion = protocolVersion
        self.isDeclared = isDeclared
        self.features = features
    }

    public init(
        protocolVersion: Int = 1,
        isDeclared: Bool = true,
        supported: Set<ServerCapability>
    ) {
        self.protocolVersion = protocolVersion
        self.isDeclared = isDeclared
        self.features = Dictionary(
            ServerCapability.allCases.map { ($0.rawValue, supported.contains($0)) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    /// Stock HappyClaw `main` server with no optional native-integration endpoints enabled.
    public static let stockServerMain = ServerCapabilities(
        protocolVersion: 0,
        isDeclared: true,
        supported: []
    )

    /// Fallback returned when `/api/capabilities` is absent (404/405/501) on a server that predates
    /// capability negotiation. Callers degrade optional features cleanly without crashing.
    public static let undeclaredFallback = ServerCapabilities(
        protocolVersion: 0,
        isDeclared: false,
        features: [:]
    )

    public func supports(_ capability: ServerCapability) -> Bool {
        features[capability.rawValue] ?? false
    }

    public func supports(feature key: String) -> Bool {
        features[key] ?? false
    }

    public var wsResume: Bool { supports(.wsResume) }
    public var hydrate: Bool { supports(.hydrate) }
    public var includeSessions: Bool { supports(.includeSessions) }
    public var agentsPaging: Bool { supports(.agentsPaging) }
    public var bearerAuth: Bool { supports(.bearerAuth) }
    public var apns: Bool { supports(.apns) }
    public var pairCodes: Bool { supports(.pairCodes) }
    public var audio: Bool { supports(.audio) }
    public var passkeyBridge: Bool { supports(.passkeyBridge) }

    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion
        case protocolVersionSnake = "protocol_version"
        case isDeclared
        case features
        case capabilities
    }

    public init(from decoder: Decoder) throws {
        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        let version = (try? keyed.decodeIfPresent(Int.self, forKey: .protocolVersion))
            ?? (try? keyed.decodeIfPresent(Int.self, forKey: .protocolVersionSnake))
            ?? 0
        let declared = (try? keyed.decodeIfPresent(Bool.self, forKey: .isDeclared)) ?? true

        if let map = (try? keyed.decodeIfPresent([String: Bool].self, forKey: .features))
            ?? (try? keyed.decodeIfPresent([String: Bool].self, forKey: .capabilities)) {
            self.protocolVersion = version
            self.isDeclared = declared
            self.features = map
            return
        }

        // Also accept flat boolean capability maps (e.g. `{ "hydrate": true, "ws_resume": true }`).
        let dynamic = try decoder.container(keyedBy: AnyKey.self)
        var parsed: [String: Bool] = [:]
        for key in dynamic.allKeys {
            guard key.stringValue != "protocolVersion",
                  key.stringValue != "protocol_version",
                  key.stringValue != "isDeclared",
                  key.stringValue != "_source" else { continue }
            if let flag = try? dynamic.decode(Bool.self, forKey: key) {
                parsed[key.stringValue] = flag
            }
        }
        self.protocolVersion = version
        self.isDeclared = declared
        self.features = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(protocolVersion, forKey: .protocolVersion)
        try container.encode(isDeclared, forKey: .isDeclared)
        try container.encode(features, forKey: .features)
    }
}

public extension HappyClawAPIClient {
    /// Returns the currently cached server capabilities, if fetched or delivered via `auth/me`.
    func currentCapabilities() -> ServerCapabilities? {
        cachedCapabilities
    }

    /// Directly installs a server capability document (useful after `auth/me` or in unit tests)
    /// and synchronizes feature gates such as session hydration without network probing.
    func setServerCapabilities(_ capabilities: ServerCapabilities?) {
        cachedCapabilities = capabilities
        if let capabilities, capabilities.isDeclared {
            supportsSessionHydration = capabilities.hydrate
        } else {
            supportsSessionHydration = nil
        }
    }

    /// Fetches `GET /api/capabilities` once per client session (or refreshes when `forceRefresh`
    /// is true). Servers that do not expose `/api/capabilities` (404 / 405 / 501) degrade cleanly
    /// to `.undeclaredFallback` without throwing.
    @discardableResult
    func fetchCapabilities(forceRefresh: Bool = false) async -> ServerCapabilities {
        if !forceRefresh, let cachedCapabilities {
            return cachedCapabilities
        }
        do {
            let caps: ServerCapabilities = try await request(
                "GET",
                path: "/api/capabilities",
                authenticated: currentSessionToken() != nil
            )
            setServerCapabilities(caps)
            return caps
        } catch let error as HappyClawAPIError {
            if let status = error.statusCode, status == 404 || status == 405 || status == 501 {
                let fallback = ServerCapabilities.undeclaredFallback
                cachedCapabilities = fallback
                return fallback
            }
            HCDiagnosticSink.record(
                category: .http,
                level: .warning,
                title: "GET /api/capabilities failed",
                detail: error.localizedDescription,
                statusCode: error.statusCode
            )
            return cachedCapabilities ?? .undeclaredFallback
        } catch {
            HCDiagnosticSink.record(
                category: .http,
                level: .warning,
                title: "GET /api/capabilities failed",
                detail: error.localizedDescription
            )
            return cachedCapabilities ?? .undeclaredFallback
        }
    }
}
