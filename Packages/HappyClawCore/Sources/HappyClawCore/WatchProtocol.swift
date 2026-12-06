import Foundation

/// Shared by direct source inclusion in the watch target; contains no credentials or API client.
public struct HCWatchQuestion: Codable, Sendable, Equatable, Identifiable {
    public var id: String { text }
    public let text: String
    public let options: [String]
    public let multiSelect: Bool
    public init(text: String, options: [String], multiSelect: Bool) { self.text = text; self.options = options; self.multiSelect = multiSelect }
}
public struct HCWatchItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let revision: String
    public let title: String
    public let subtitle: String
    public let kind: String
    public let questions: [HCWatchQuestion]
    public let actions: [HCWatchCommand.Kind]
    public init(id: String, revision: String, title: String, subtitle: String, kind: String, questions: [HCWatchQuestion] = [], actions: [HCWatchCommand.Kind] = []) {
        self.id = id; self.revision = revision; self.title = title; self.subtitle = subtitle
        self.kind = kind; self.questions = questions; self.actions = actions
    }
}
public struct HCWatchSnapshot: Codable, Sendable, Equatable {
    public let version: Int
    public let identity: String
    public let updatedAt: Date
    public let items: [HCWatchItem]
    public init(identity: String = "", updatedAt: Date = Date(), items: [HCWatchItem] = []) {
        version = 1; self.identity = identity; self.updatedAt = updatedAt; self.items = items
    }
    /// WatchConnectivity messages are bounded. Oversized questions stay view-only on the watch.
    public func bounded(maximumBytes: Int = 60_000) throws -> HCWatchSnapshot {
        var accepted: [HCWatchItem] = []
        let encoder = JSONEncoder()
        for original in items {
            var item = original
            var candidate = HCWatchSnapshot(identity: identity, updatedAt: updatedAt, items: accepted + [item])
            if try encoder.encode(candidate).count > maximumBytes {
                item = HCWatchItem(id: original.id, revision: original.revision, title: String(original.title.prefix(80)),
                    subtitle: String(original.subtitle.prefix(60)), kind: original.kind, actions: original.actions.filter { $0 != .answer })
                candidate = HCWatchSnapshot(identity: identity, updatedAt: updatedAt, items: accepted + [item])
            }
            guard try encoder.encode(candidate).count <= maximumBytes else { break }
            accepted.append(item)
        }
        return HCWatchSnapshot(identity: identity, updatedAt: updatedAt, items: accepted)
    }
    public func isFresh(now: Date = Date()) -> Bool { version == 1 && !identity.isEmpty && now.timeIntervalSince(updatedAt) >= -5 && now.timeIntervalSince(updatedAt) < 90 }
}
public struct HCWatchCommand: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case answer, approve, reject, stop }
    public let id: UUID
    public let identity: String
    public let itemID: String
    public let revision: String
    public let kind: Kind
    public let answers: [[String]]
    public let createdAt: Date
    public init(id: UUID = UUID(), identity: String, itemID: String, revision: String, kind: Kind, answers: [[String]] = [], createdAt: Date = Date()) {
        self.id = id; self.identity = identity; self.itemID = itemID; self.revision = revision
        self.kind = kind; self.answers = answers; self.createdAt = createdAt
    }
    public func validationError(snapshot: HCWatchSnapshot, now: Date = Date()) -> String? {
        guard snapshot.isFresh(now: now), identity == snapshot.identity,
              now.timeIntervalSince(createdAt) >= -5, now.timeIntervalSince(createdAt) < 90 else { return "状态已过期或账号已切换，请刷新" }
        guard let item = snapshot.items.first(where: { $0.id == itemID && $0.revision == revision }), item.actions.contains(kind) else { return "事项已变化或没有操作权限，请刷新" }
        if kind == .answer {
            guard !item.questions.isEmpty, answers.count == item.questions.count else { return "请回答全部问题" }
            for (question, choices) in zip(item.questions, answers) {
                guard !choices.isEmpty, Set(choices).count == choices.count,
                      question.multiSelect || choices.count == 1,
                      choices.allSatisfy(question.options.contains) else { return "回答选项无效，请刷新" }
            }
        }
        return nil
    }
    public func answerText(questions: [HCWatchQuestion]) -> String {
        zip(questions, answers).map { "\($0.text)：\($1.joined(separator: "、"))" }.joined(separator: "\n")
    }
}
