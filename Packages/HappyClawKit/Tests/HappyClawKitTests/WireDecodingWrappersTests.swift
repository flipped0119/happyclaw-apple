import Foundation
import Testing
@testable import HappyClawKit

@Suite("WireDecodingWrappers & UnknownFallbackEnum")
struct WireDecodingWrappersTests {
    private enum SampleClosedEnum: String, Codable, UnknownFallbackEnum {
        case alpha, beta, unknown

        static func unknownFallback(_ rawValue: String) -> SampleClosedEnum { .unknown }
    }

    private enum SamplePreservingEnum: UnknownFallbackCodableEnum {
        case open
        case closed
        case unknown(String)

        init?(knownWireValue: String) {
            switch knownWireValue {
            case "open": self = .open
            case "closed": self = .closed
            default: return nil
            }
        }

        static func unknownFallback(_ rawValue: String) -> SamplePreservingEnum { .unknown(rawValue) }

        var rawValue: String {
            switch self {
            case .open: "open"
            case .closed: "closed"
            case let .unknown(raw): raw
            }
        }
    }

    private struct SampleWirePayload: Codable, Equatable, Hashable, Sendable {
        @LossyOptional var count: Int?
        @DefaultFalse var enabled: Bool
        @DefaultEmpty var title: String
        @DefaultEmpty var tags: [String]
        @DefaultEmpty var meta: [String: String]
        @DefaultEmpty var flags: Set<String>
        @NonEmptyString var note: String?

        init(
            count: Int? = nil,
            enabled: Bool = false,
            title: String = "",
            tags: [String] = [],
            meta: [String: String] = [:],
            flags: Set<String> = [],
            note: String? = nil
        ) {
            self._count = LossyOptional(wrappedValue: count)
            self._enabled = DefaultFalse(wrappedValue: enabled)
            self._title = DefaultEmpty(wrappedValue: title)
            self._tags = DefaultEmpty(wrappedValue: tags)
            self._meta = DefaultEmpty(wrappedValue: meta)
            self._flags = DefaultEmpty(wrappedValue: flags)
            self._note = NonEmptyString(wrappedValue: note)
        }
    }

    @Test("Property wrappers tolerate missing keys, explicit nulls, and type mismatches")
    func wrappersTolerateMissingNullAndMalformedFields() throws {
        // Missing keys
        let empty = try JSONDecoder().decode(SampleWirePayload.self, from: Data("{}".utf8))
        #expect(empty == SampleWirePayload(count: nil, enabled: false, title: "", tags: [], meta: [:], flags: [], note: nil))

        // Explicit nulls
        let nulls = try JSONDecoder().decode(
            SampleWirePayload.self,
            from: Data(#"{"count":null,"enabled":null,"title":null,"tags":null,"meta":null,"flags":null,"note":null}"#.utf8)
        )
        #expect(nulls == empty)

        // Malformed types + whitespace-only NonEmptyString
        let malformed = try JSONDecoder().decode(
            SampleWirePayload.self,
            from: Data(#"{"count":"bad","enabled":"yes","title":123,"tags":"nope","meta":[1],"flags":42,"note":"   \n\t  "}"#.utf8)
        )
        #expect(malformed == empty)

        // Valid values + NonEmptyString trimming
        let valid = try JSONDecoder().decode(
            SampleWirePayload.self,
            from: Data(#"{"count":7,"enabled":true,"title":"Hello","tags":["a"],"meta":{"k":"v"},"flags":["f"],"note":"  hi  "}"#.utf8)
        )
        #expect(valid.count == 7)
        #expect(valid.enabled == true)
        #expect(valid.title == "Hello")
        #expect(valid.tags == ["a"])
        #expect(valid.meta == ["k": "v"])
        #expect(valid.flags == ["f"])
        #expect(valid.note == "hi")
    }

    @Test("LossyOptional and NonEmptyString omit nil keys on encoding and round-trip non-nil values")
    func encodingOmitsNilOptionalWrappers() throws {
        let minimal = SampleWirePayload(count: nil, enabled: false, title: "", tags: [], meta: [:], flags: [], note: "   ")
        #expect(minimal.note == nil)

        let data = try JSONEncoder().encode(minimal)
        let dict = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(dict["count"] == nil)
        #expect(dict["note"] == nil)
        #expect(dict["enabled"] as? Bool == false)

        let populated = SampleWirePayload(count: 5, enabled: true, title: "ok", tags: ["t"], meta: ["a": "b"], flags: ["x"], note: " trimmed ")
        let encoded = try JSONEncoder().encode(populated)
        let roundTripped = try JSONDecoder().decode(SampleWirePayload.self, from: encoded)
        #expect(roundTripped == populated)
        #expect(roundTripped.note == "trimmed")
    }

    @Test("UnknownFallbackEnum and UnknownFallbackCodableEnum handle unknown and malformed wire values")
    func unknownFallbackEnums() throws {
        let known = try JSONDecoder().decode(SampleClosedEnum.self, from: Data(#""alpha""#.utf8))
        let trimmed = try JSONDecoder().decode(SampleClosedEnum.self, from: Data(#""  beta ""#.utf8))
        let future = try JSONDecoder().decode(SampleClosedEnum.self, from: Data(#""gamma_v2""#.utf8))
        let nonString = try JSONDecoder().decode(SampleClosedEnum.self, from: Data("42".utf8))
        #expect(known == .alpha)
        #expect(trimmed == .beta)
        #expect(future == .unknown)
        #expect(nonString == .unknown)

        let preserved = try JSONDecoder().decode(SamplePreservingEnum.self, from: Data(#""paused_v3""#.utf8))
        #expect(preserved == .unknown("paused_v3"))
        #expect(!preserved.isKnown)
        let reencoded = try JSONEncoder().encode(preserved)
        #expect(String(data: reencoded, encoding: .utf8) == #""paused_v3""#)

        let open = try JSONDecoder().decode(SamplePreservingEnum.self, from: Data(#""open""#.utf8))
        #expect(open == .open)
        #expect(open.isKnown)
    }

    @Test("Refactored HappyClawKit models preserve backward compatibility and tolerate malformed optional fields")
    func refactoredModelsCompatibility() throws {
        // UsageSummary with missing arrays and malformed optional numbers
        let usage = try JSONDecoder().decode(
            UsageSummary.self,
            from: Data(#"{"totalTokens":100,"totalRequests":4,"cacheHitRate":"bad","bySource":"invalid"}"#.utf8)
        )
        #expect(usage.totalTokens == 100)
        #expect(usage.totalRequests == 4)
        #expect(usage.cacheHitRate == nil)
        #expect(usage.estimatedCostUSD == nil)
        #expect(usage.byModel.isEmpty)
        #expect(usage.bySource.isEmpty)

        // MonitorGroupStatus & MonitorExecutionMode
        let group = try JSONDecoder().decode(
            MonitorGroupStatus.self,
            from: Data(#"{"jid":"g1","active":"bad","pendingTasks":"nope","executionMode":"HOST"}"#.utf8)
        )
        #expect(group.jid == "g1")
        #expect(group.active == false)
        #expect(group.pendingMessages == false)
        #expect(group.pendingTasks == 0)
        #expect(group.parsedExecutionMode == .host)

        // MemoryDreamConfig & enums
        let config = try JSONDecoder().decode(
            MemoryDreamConfig.self,
            from: Data(#"{"enabled":"bad","mode":"future_mode","min_hours":12,"model_config_id":"  cfg-1  ","model":"   "}"#.utf8)
        )
        #expect(config.enabled == false)
        #expect(config.mode == .unknown)
        #expect(config.minHours == 12)
        #expect(config.minSessions == 3)
        #expect(config.modelConfigId == "cfg-1")
        #expect(config.model == nil)
    }
}
