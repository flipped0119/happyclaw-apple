import Foundation

public enum MemoryDreamOperationKind: String, Codable, Sendable, Equatable {
    case create, update, supersede, forget, unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }
}

public struct MemoryDreamEvidenceQuote: Codable, Sendable, Equatable {
    public let messageId: String
    public let quote: String

    public init(
        messageId: String,
        quote: String
    ) {
        self.messageId = messageId
        self.quote = quote
    }

    private enum CodingKeys: String, CodingKey {
        case messageId, quote
    }

    private enum LegacyKeys: String, CodingKey {
        case messageId = "message_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        messageId = try c.decodeIfPresent(String.self, forKey: .messageId)
            ?? legacy.decodeIfPresent(String.self, forKey: .messageId) ?? ""
        quote = try c.decode(String.self, forKey: .quote)
    }
}

public struct MemoryDreamPlannedOperation: Codable, Sendable, Equatable, Identifiable {
    public let op: MemoryDreamOperationKind
    public let itemId: String?
    public let expectedRevision: Int?
    public let kind: MemoryKind?
    public let title: String?
    public let content: String?
    public let canonicalKey: String?
    public let importance: Double?
    public let expiresAt: String?
    public let reason: String?
    public let sourceMessageIds: [String]?
    public let evidence: [MemoryDreamEvidenceQuote]?
    public let beforeTitle: String?
    public let beforeContent: String?
    public let beforeKind: MemoryKind?
    public let beforeImportance: Double?

    public var id: String {
        [op.rawValue, itemId ?? canonicalKey ?? "", title ?? "", content ?? ""].joined(separator: "|")
    }

    public init(
        op: MemoryDreamOperationKind,
        itemId: String? = nil,
        expectedRevision: Int? = nil,
        kind: MemoryKind? = nil,
        title: String? = nil,
        content: String? = nil,
        canonicalKey: String? = nil,
        importance: Double? = nil,
        expiresAt: String? = nil,
        reason: String? = nil,
        sourceMessageIds: [String]? = nil,
        evidence: [MemoryDreamEvidenceQuote]? = nil,
        beforeTitle: String? = nil,
        beforeContent: String? = nil,
        beforeKind: MemoryKind? = nil,
        beforeImportance: Double? = nil
    ) {
        self.op = op
        self.itemId = itemId
        self.expectedRevision = expectedRevision
        self.kind = kind
        self.title = title
        self.content = content
        self.canonicalKey = canonicalKey
        self.importance = importance
        self.expiresAt = expiresAt
        self.reason = reason
        self.sourceMessageIds = sourceMessageIds
        self.evidence = evidence
        self.beforeTitle = beforeTitle
        self.beforeContent = beforeContent
        self.beforeKind = beforeKind
        self.beforeImportance = beforeImportance
    }

    private enum CodingKeys: String, CodingKey {
        case op, itemId, expectedRevision, kind, title, content, canonicalKey, importance, expiresAt, reason, sourceMessageIds, evidence, beforeTitle, beforeContent, beforeKind, beforeImportance
    }

    private enum LegacyKeys: String, CodingKey {
        case itemId = "item_id"
        case expectedRevision = "expected_revision"
        case canonicalKey = "canonical_key"
        case expiresAt = "expires_at"
        case sourceMessageIds = "source_message_ids"
        case beforeTitle = "before_title"
        case beforeContent = "before_content"
        case beforeKind = "before_kind"
        case beforeImportance = "before_importance"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        op = try c.decode(MemoryDreamOperationKind.self, forKey: .op)
        itemId = try? c.decodeIfPresent(String.self, forKey: .itemId)
            ?? legacy.decodeIfPresent(String.self, forKey: .itemId)
        expectedRevision = try? c.decodeIfPresent(Int.self, forKey: .expectedRevision)
            ?? legacy.decodeIfPresent(Int.self, forKey: .expectedRevision)
        kind = try? c.decode(MemoryKind.self, forKey: .kind)
        title = try? c.decode(String.self, forKey: .title)
        content = try? c.decode(String.self, forKey: .content)
        canonicalKey = try? c.decodeIfPresent(String.self, forKey: .canonicalKey)
            ?? legacy.decodeIfPresent(String.self, forKey: .canonicalKey)
        importance = try? c.decode(Double.self, forKey: .importance)
        expiresAt = try? c.decodeIfPresent(String.self, forKey: .expiresAt)
            ?? legacy.decodeIfPresent(String.self, forKey: .expiresAt)
        reason = try? c.decode(String.self, forKey: .reason)
        sourceMessageIds = try? c.decodeIfPresent([String].self, forKey: .sourceMessageIds)
            ?? legacy.decodeIfPresent([String].self, forKey: .sourceMessageIds)
        evidence = (try? c.decode(ResilientArray<MemoryDreamEvidenceQuote>.self, forKey: .evidence))?.elements
        beforeTitle = try? c.decodeIfPresent(String.self, forKey: .beforeTitle)
            ?? legacy.decodeIfPresent(String.self, forKey: .beforeTitle)
        beforeContent = try? c.decodeIfPresent(String.self, forKey: .beforeContent)
            ?? legacy.decodeIfPresent(String.self, forKey: .beforeContent)
        beforeKind = try? c.decodeIfPresent(MemoryKind.self, forKey: .beforeKind)
            ?? legacy.decodeIfPresent(MemoryKind.self, forKey: .beforeKind)
        beforeImportance = try? c.decodeIfPresent(Double.self, forKey: .beforeImportance)
            ?? legacy.decodeIfPresent(Double.self, forKey: .beforeImportance)
    }
}

public struct MemoryDreamRunResult: Codable, Sendable, Equatable {
    public let skipped: Bool
    public let skipReason: String?
    public let run: MemoryDreamRunRecord?
    public let state: MemoryDreamStateSnapshot?

    public init(
        skipped: Bool,
        skipReason: String? = nil,
        run: MemoryDreamRunRecord? = nil,
        state: MemoryDreamStateSnapshot? = nil
    ) {
        self.skipped = skipped
        self.skipReason = skipReason
        self.run = run
        self.state = state
    }

    private enum CodingKeys: String, CodingKey {
        case skipped, skipReason, run, state
    }

    private enum LegacyKeys: String, CodingKey {
        case skipReason = "skip_reason"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        skipped = try c.decodeIfPresent(Bool.self, forKey: .skipped) ?? false
        skipReason = try? c.decodeIfPresent(String.self, forKey: .skipReason)
            ?? legacy.decodeIfPresent(String.self, forKey: .skipReason)
        run = try? c.decode(MemoryDreamRunRecord.self, forKey: .run)
        state = try? c.decode(MemoryDreamStateSnapshot.self, forKey: .state)
    }
}

public struct MemoryDreamUndoResult: Codable, Sendable, Equatable {
    public let run: MemoryDreamRunRecord
    public let restoredCount: Int

    public init(
        run: MemoryDreamRunRecord,
        restoredCount: Int
    ) {
        self.run = run
        self.restoredCount = restoredCount
    }

    private enum CodingKeys: String, CodingKey {
        case run, restoredCount
    }

    private enum LegacyKeys: String, CodingKey {
        case restoredCount = "restored_count"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        run = try c.decode(MemoryDreamRunRecord.self, forKey: .run)
        restoredCount = try c.decodeIfPresent(Int.self, forKey: .restoredCount)
            ?? legacy.decodeIfPresent(Int.self, forKey: .restoredCount) ?? 0
    }
}

public enum MemoryDreamActionError: LocalizedError, Sendable, Equatable {
    case undoConflict(message: String)
    case undoExpired(message: String)
    case undoUnavailable(message: String)
    case alreadyRunning(message: String)
    case modelUnavailable(message: String)
    case unsupportedOrForbidden(status: Int)
    case serverError(message: String)

    static let codes: Set<String> = ["undo_conflict", "undo_expired", "undo_unavailable", "already_running", "model_unavailable"]

    public static func from(_ error: Error) -> Self {
        if let typed = error as? Self { return typed }
        guard let api = error as? HappyClawAPIError,
              case let .serverError(status, message, code, _, extra) = api else {
            return .serverError(message: error.localizedDescription)
        }
        if [403, 404, 405, 501, 503].contains(status) { return .unsupportedOrForbidden(status: status) }
        func field(_ key: String) -> String? {
            if case let .string(value) = extra[key] { return value }
            return nil
        }
        let details = field("message") ?? message
        let identifier = [code, message, field("error"), field("code")].compactMap { $0 }.first(where: codes.contains)
        switch (status, identifier) {
        case (409, "undo_conflict"): return .undoConflict(message: details)
        case (409, "undo_expired"): return .undoExpired(message: details)
        case (409, "undo_unavailable"): return .undoUnavailable(message: details)
        case (409, "already_running"): return .alreadyRunning(message: details)
        case (422, "model_unavailable"): return .modelUnavailable(message: details)
        default: return .serverError(message: details)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unsupportedOrForbidden(let status): return status == 503 ? "服务器处于待机状态" : "当前无法管理自动整理"
        case .undoConflict(let message), .undoExpired(let message), .undoUnavailable(let message),
             .alreadyRunning(let message), .modelUnavailable(let message), .serverError(let message): return message
        }
    }
}
