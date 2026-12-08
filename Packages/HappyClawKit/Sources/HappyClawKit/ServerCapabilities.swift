import Foundation

/// Optional server capabilities declared via the forward-looking `GET /api/capabilities` endpoint
/// or an embedded `features` / `capabilities` block on `GET /api/auth/me` (RFC-0001 W7 / R0-4.4).
///
/// Current server status (`flipped0119/happyclaw` `main` `7edbd6a1` / `apple-ready` `8ef771f7`):
/// Neither `GET /api/capabilities` nor embedded `auth/me.features` is exposed yet on server `main`
/// or `apple-ready`. In production runtime today, capability ingestion is driven passively by
/// `HappyClawAPIClient.me()` (zero extra 404 requests at login) so the client immediately honors
/// declared features as soon as a server begins advertising them; `fetchCapabilities()` provides
/// the explicit forward-looking probe API with TTL-bounded `.undeclaredFallback` caching.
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
    /// `true` when decoded from an explicit server capability document (`features`/`capabilities`
    /// dictionary or flat boolean map). `false` when synthesized as `.undeclaredFallback` or when
    /// decoded from an empty/featureless JSON object (`{}`).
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
        let explicitDeclared = try? keyed.decodeIfPresent(Bool.self, forKey: .isDeclared)

        if let map = (try? keyed.decodeIfPresent([String: Bool].self, forKey: .features))
            ?? (try? keyed.decodeIfPresent([String: Bool].self, forKey: .capabilities)) {
            self.protocolVersion = version
            self.isDeclared = explicitDeclared ?? true
            self.features = map
            return
        }

        // Also accept flat boolean capability maps (e.g. `{ "hydrate": true, "ws_resume": true }`).
        // An empty or featureless object `{}` must NOT be treated as an explicit declaration.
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
        self.isDeclared = explicitDeclared ?? !parsed.isEmpty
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
    static let undeclaredCapabilitiesTTL: TimeInterval = 300

    /// Returns the currently cached server capabilities, if fetched or delivered via `auth/me`.
    func currentCapabilities() -> ServerCapabilities? {
        cachedCapabilities
    }

    /// Directly installs a server capability document (passively from `GET /api/auth/me` or in
    /// unit tests) and synchronizes feature gates such as session hydration without network probing.
    func setServerCapabilities(_ capabilities: ServerCapabilities?, now: Date = Date()) {
        cachedCapabilities = capabilities
        cachedCapabilitiesFetchedAt = capabilities == nil ? nil : now
        if let capabilities, capabilities.isDeclared {
            supportsSessionHydration = capabilities.hydrate
        } else {
            supportsSessionHydration = nil
        }
    }

    /// Forward-looking `GET /api/capabilities` probe (R0-4.4).
    ///
    /// Current HappyClaw `main` (`7edbd6a1`) and `apple-ready` (`8ef771f7`) do not expose this
    /// route yet, so login/startup currently relies on passive `GET /api/auth/me` ingestion rather
    /// than firing an unconditional 404 on every session start. When called directly, servers that
    /// return 404/405/501 degrade cleanly to `.undeclaredFallback`, cached for
    /// `undeclaredCapabilitiesTTL` (5 minutes) so a server upgrade is picked up without re-login.
    @discardableResult
    func fetchCapabilities(
        forceRefresh: Bool = false,
        now: () -> Date = Date.init
    ) async -> ServerCapabilities {
        let currentNow = now()
        if !forceRefresh, let cached = cachedCapabilities {
            if cached.isDeclared {
                return cached
            }
            if let fetchedAt = cachedCapabilitiesFetchedAt,
               currentNow.timeIntervalSince(fetchedAt) < Self.undeclaredCapabilitiesTTL {
                return cached
            }
        }
        do {
            let caps: ServerCapabilities = try await request(
                "GET",
                path: "/api/capabilities",
                authenticated: currentSessionToken() != nil
            )
            setServerCapabilities(caps, now: currentNow)
            return caps
        } catch let error as HappyClawAPIError {
            if let status = error.statusCode, status == 404 || status == 405 || status == 501 {
                let fallback = ServerCapabilities.undeclaredFallback
                cachedCapabilities = fallback
                cachedCapabilitiesFetchedAt = currentNow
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
