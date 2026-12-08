import Foundation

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
