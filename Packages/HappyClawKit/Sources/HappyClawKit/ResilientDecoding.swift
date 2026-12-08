import Foundation

/// Well-known structured error codes returned in HappyClaw API error envelopes (`{ "code": "..." }`).
///
/// Feature and retry logic switches on these documented codes instead of matching human-readable
/// error message text (RFC-0001 W7 / R0-4.10).
public enum HappyClawErrorCode: String, Sendable, Equatable, CaseIterable {
    case sessionRequired = "session_required"
    case dedupConflict = "DEDUP_CONFLICT"
    case tooManyAttempts = "TOO_MANY_ATTEMPTS"
    case hydrateUnsupported = "HYDRATE_UNSUPPORTED"
    case hydrateForbidden = "HYDRATE_FORBIDDEN"
    case sessionNotFound = "SESSION_NOT_FOUND"
    case groupNotFound = "GROUP_NOT_FOUND"
    case routeNotFound = "ROUTE_NOT_FOUND"
    case endpointNotFound = "ENDPOINT_NOT_FOUND"
    case notFoundRoute = "NOT_FOUND_ROUTE"
    case conflict = "CONFLICT"
    case forbidden = "FORBIDDEN"
    case fileTooLarge = "FILE_TOO_LARGE"

    /// Resolves a raw server error `code` string to a documented `HappyClawErrorCode`.
    /// Performs exact matching first, then case-insensitive fallback for mixed-case server variants.
    public static func from(_ raw: String?) -> HappyClawErrorCode? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = HappyClawErrorCode(rawValue: trimmed) {
            return exact
        }
        let lowered = trimmed.lowercased()
        return Self.allCases.first { $0.rawValue.lowercased() == lowered }
    }

    /// True when the error code explicitly indicates the HTTP route itself is absent on the server
    /// (as opposed to a domain resource lookup 404 such as `SESSION_NOT_FOUND`).
    public var isMissingRouteCode: Bool {
        switch self {
        case .hydrateUnsupported, .routeNotFound, .endpointNotFound, .notFoundRoute:
            return true
        default:
            return false
        }
    }
}

/// Decodes a JSON array element-by-element so one malformed element never turns an entire REST
/// page or WebSocket list into an empty list or throws away valid peers (RFC-0001 W7 / R0-4.11).
///
/// Each element is decoded through an internal non-throwing wrapper so Foundation's `JSONDecoder`
/// unkeyed container always advances by exactly one element regardless of failure shape.
public struct ResilientArray<Element: Decodable>: Decodable {
    private struct ElementBox: Decodable {
        let result: Result<Element, any Error>

        init(from decoder: Decoder) throws {
            do {
                result = .success(try Element(from: decoder))
            } catch {
                result = .failure(error)
            }
        }
    }

    public let elements: [Element]
    public let droppedCount: Int
    public let firstError: String?

    public init(elements: [Element] = [], droppedCount: Int = 0, firstError: String? = nil) {
        self.elements = elements
        self.droppedCount = droppedCount
        self.firstError = firstError
    }

    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        var dropped = 0
        var firstErr: String?
        while !container.isAtEnd {
            let box = try container.decode(ElementBox.self)
            switch box.result {
            case let .success(item):
                decoded.append(item)
            case let .failure(error):
                dropped += 1
                if firstErr == nil {
                    firstErr = error.localizedDescription
                }
            }
        }
        self.elements = decoded
        self.droppedCount = dropped
        self.firstError = firstErr
    }

    /// Records a diagnostic warning when any element failed decoding.
    public func logDroppedIfNeeded(
        category: HCDiagnosticEvent.Category = .http,
        context: String
    ) {
        guard droppedCount > 0 else { return }
        HCDiagnosticSink.record(
            category: category,
            level: .warning,
            title: "\(context): skipped \(droppedCount) malformed element(s)",
            detail: firstError
        )
    }
}

extension ResilientArray: Sendable where Element: Sendable {}

/// Decodes a JSON object keyed by `String` entry-by-entry so one malformed dictionary entry
/// (for example, a single workspace in `GET /api/groups`) does not fail decoding the other entries.
public struct ResilientDictionary<Value: Decodable>: Decodable {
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

    public let elements: [String: Value]
    public let droppedCount: Int
    public let firstError: String?

    public init(elements: [String: Value] = [:], droppedCount: Int = 0, firstError: String? = nil) {
        self.elements = elements
        self.droppedCount = droppedCount
        self.firstError = firstError
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        var decoded: [String: Value] = [:]
        var dropped = 0
        var firstErr: String?
        for key in container.allKeys {
            do {
                decoded[key.stringValue] = try container.decode(Value.self, forKey: key)
            } catch {
                dropped += 1
                if firstErr == nil {
                    firstErr = "\(key.stringValue): \(error.localizedDescription)"
                }
            }
        }
        self.elements = decoded
        self.droppedCount = dropped
        self.firstError = firstErr
    }

    public func logDroppedIfNeeded(
        category: HCDiagnosticEvent.Category = .http,
        context: String
    ) {
        guard droppedCount > 0 else { return }
        HCDiagnosticSink.record(
            category: category,
            level: .warning,
            title: "\(context): skipped \(droppedCount) malformed entry/entries",
            detail: firstError
        )
    }
}

extension ResilientDictionary: Sendable where Value: Sendable {}

// MARK: - Structured API Error Envelope & Retry-After Parsing (R0-4.10)

public enum HappyClawAPIError: LocalizedError, Sendable {
    case invalidBaseURL
    case insecureTransportBlocked
    case unauthorized
    case serverError(
        status: Int,
        message: String,
        code: String?,
        retryAfter: TimeInterval? = nil,
        extra: [String: HCJSON] = [:]
    )
    case decodingError(String)
    case validationFailed(String)
    case missingSessionToken

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return Self.invalidBaseURLMessage
        case .insecureTransportBlocked:
            return Self.insecureTransportBlockedMessage
        case .unauthorized:
            return "登录已失效，请重新登录。"
        case let .serverError(status, message, _, _, _):
            return message.isEmpty ? "服务器返回错误 (\(status))" : message
        case let .decodingError(detail):
            return "数据解析失败：\(detail)"
        case let .validationFailed(detail):
            return detail
        case .missingSessionToken:
            return "已收到登录响应，但未获取到会话凭证。请检查反向代理是否透传了 Set-Cookie 头，或升级至支持 Bearer Token 的 HappyClaw 服务端。"
        }
    }
}

struct ParsedAPIErrorEnvelope: Sendable {
    let message: String?
    let code: String?
    let retryAfter: TimeInterval?
    let extra: [String: HCJSON]
}

public extension HappyClawAPIError {
    var statusCode: Int? {
        if case let .serverError(status, _, _, _, _) = self { return status }
        if case .unauthorized = self { return 401 }
        return nil
    }

    var code: String? {
        if case let .serverError(_, _, code, _, _) = self { return code }
        return nil
    }

    var knownCode: HappyClawErrorCode? {
        HappyClawErrorCode.from(code)
    }

    var retryAfter: TimeInterval? {
        if case let .serverError(_, _, _, retryAfter, _) = self { return retryAfter }
        return nil
    }

    var extraFields: [String: HCJSON] {
        if case let .serverError(_, _, _, _, extra) = self { return extra }
        return [:]
    }

    /// Parses an HTTP `Retry-After` header value (RFC 9110 §10.2.3): non-negative delay-seconds
    /// or HTTP-date (IMF-fixdate / RFC 850 / asctime) relative to `now`.
    static func parseRetryAfterHeader(_ raw: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let seconds = Double(trimmed), seconds.isFinite, seconds >= 0 {
            return seconds
        }
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }
}

extension HappyClawAPIClient {
    static func parseErrorEnvelope(
        data: Data,
        response: HTTPURLResponse,
        decoder: JSONDecoder,
        now: Date = Date()
    ) -> ParsedAPIErrorEnvelope {
        let headerRetryAfter = HappyClawAPIError.parseRetryAfterHeader(
            response.value(forHTTPHeaderField: "Retry-After"),
            now: now
        )
        guard !data.isEmpty,
              let root = try? decoder.decode(HCJSON.self, from: data),
              case let .object(dict) = root else {
            return ParsedAPIErrorEnvelope(
                message: nil,
                code: nil,
                retryAfter: headerRetryAfter,
                extra: [:]
            )
        }
        let errorText: String? = {
            if case let .string(v) = dict["error"], !v.isEmpty { return v }
            if case let .string(v) = dict["message"], !v.isEmpty { return v }
            return nil
        }()
        let code: String? = {
            if case let .string(v) = dict["code"], !v.isEmpty { return v }
            return nil
        }()
        let bodyRetryAfter: TimeInterval? = {
            if let secs = numericRetrySeconds(dict["retryAfter"] ?? dict["retry_after"], scale: 1) {
                return secs
            }
            if let ms = numericRetrySeconds(dict["retryAfterMs"] ?? dict["retry_after_ms"], scale: 0.001) {
                return ms
            }
            return nil
        }()
        var extra: [String: HCJSON] = [:]
        for (key, value) in dict where key != "error" && key != "message" && key != "code" && key != "_source" {
            extra[key] = value
        }
        return ParsedAPIErrorEnvelope(
            message: errorText,
            code: code,
            retryAfter: headerRetryAfter ?? bodyRetryAfter,
            extra: extra
        )
    }

    private static func numericRetrySeconds(_ value: HCJSON?, scale: Double) -> TimeInterval? {
        guard let value else { return nil }
        switch value {
        case let .number(num) where num.isFinite && num >= 0:
            return num * scale
        case let .string(text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let num = Double(trimmed), num.isFinite, num >= 0 {
                return num * scale
            }
            return nil
        default:
            return nil
        }
    }

    /// Errors where the request may have failed in transit or hit a temporary gateway outage,
    /// making an idempotent `clientMessageId` replay safe and useful.
    public static func isRetryableSendError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                 .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff,
                 .dataNotAllowed, .callIsActive:
                return true
            default:
                return false
            }
        }
        if let apiError = error as? HappyClawAPIError {
            if let known = apiError.knownCode {
                switch known {
                case .dedupConflict, .sessionRequired, .forbidden, .sessionNotFound, .groupNotFound, .fileTooLarge:
                    return false
                case .tooManyAttempts:
                    return true
                default:
                    break
                }
            }
            if case let .serverError(status, _, _, _, _) = apiError {
                return status == 408 || status == 429 || status == 502 || status == 503 || status == 504
            }
        }
        return false
    }

    /// Computes the effective retry delay for a retryable send error, honouring a server-supplied
    /// `Retry-After` (HTTP header or JSON body) clamped to `maxDelay` and never shorter than `fallback`.
    public static func retryDelay(
        for error: Error,
        fallback: Duration,
        maxDelay: Duration = .seconds(300)
    ) -> Duration {
        guard let apiError = error as? HappyClawAPIError,
              let retryAfter = apiError.retryAfter,
              retryAfter.isFinite,
              retryAfter >= 0 else {
            return fallback
        }
        let maxSeconds = Double(maxDelay.components.seconds) + Double(maxDelay.components.attoseconds) / 1e18
        let clampedSeconds = min(retryAfter, max(0, maxSeconds))
        let serverDelay = Duration.seconds(clampedSeconds)
        return serverDelay > fallback ? serverDelay : fallback
    }
}
