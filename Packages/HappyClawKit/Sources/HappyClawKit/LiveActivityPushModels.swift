import Foundation
// MARK: - Pure Wire Fleet DTOs (Zero Core Dependency, RFC-0002 §2.5 / §3.2)

public struct HCFleetWireProgress: Codable, Equatable, Hashable, Sendable {
    public let done: Int
    public let total: Int

    public init(done: Int, total: Int) {
        self.done = done
        self.total = total
    }
}

public struct HCFleetWireAvatarLook: Codable, Equatable, Hashable, Sendable {
    public let style: String
    public let accent: String
    public let scheme: String?

    public init(style: String, accent: String, scheme: String? = nil) {
        self.style = style
        self.accent = accent
        self.scheme = scheme
    }
}

public struct HCFleetWireItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let title: String
    public let place: String?
    public let detail: String?
    public let workflowPhase: String?
    public let since: Int64?
    public let deepLink: String?
    public let isBackground: Bool?
    public let progress: HCFleetWireProgress?

    public init(
        id: String,
        kind: String,
        title: String,
        place: String? = nil,
        detail: String? = nil,
        workflowPhase: String? = nil,
        since: Int64? = nil,
        deepLink: String? = nil,
        isBackground: Bool? = nil,
        progress: HCFleetWireProgress? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.place = place
        self.detail = detail
        self.workflowPhase = workflowPhase
        self.since = since
        self.deepLink = deepLink
        self.isBackground = isBackground
        self.progress = progress
    }

    enum CodingKeys: String, CodingKey {
        case deepLink, detail, id, isBackground, kind, place, progress, since, title, workflowPhase
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(deepLink, forKey: .deepLink)
        try c.encodeIfPresent(detail, forKey: .detail)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(isBackground, forKey: .isBackground)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(place, forKey: .place)
        try c.encodeIfPresent(progress, forKey: .progress)
        try c.encodeIfPresent(since, forKey: .since)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(workflowPhase, forKey: .workflowPhase)
    }
}

/// Wire-level `contentState` / `content-state` payload aligned field-for-field with server JSON.
/// Missing, null, or non-boolean `redacted` always fails closed to `true`.
public struct HCFleetWireState: Codable, Equatable, Hashable, Sendable {
    public let v: Int
    public let rev: Int64
    public let eventTs: Int64
    public let needsYou: Int
    public let working: Int
    public let failed: Int
    public let done: Int
    public let redacted: Bool
    public let items: [HCFleetWireItem]
    public let avatarLook: HCFleetWireAvatarLook?

    public init(
        v: Int = 2,
        rev: Int64 = 0,
        eventTs: Int64 = 0,
        needsYou: Int = 0,
        working: Int = 0,
        failed: Int = 0,
        done: Int = 0,
        redacted: Bool = true,
        items: [HCFleetWireItem] = [],
        avatarLook: HCFleetWireAvatarLook? = nil
    ) {
        self.v = v
        self.rev = rev
        self.eventTs = eventTs
        self.needsYou = needsYou
        self.working = working
        self.failed = failed
        self.done = done
        self.redacted = redacted
        self.items = items
        self.avatarLook = avatarLook
    }

    enum CodingKeys: String, CodingKey {
        case avatarLook, done, eventTs, failed, items, needsYou, redacted, rev, v, working
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = (try? c.decode(Int.self, forKey: .v)) ?? 2
        rev = (try? c.decode(Int64.self, forKey: .rev)) ?? 0
        eventTs = (try? c.decode(Int64.self, forKey: .eventTs)) ?? 0
        needsYou = max(0, (try? c.decode(Int.self, forKey: .needsYou)) ?? 0)
        working = max(0, (try? c.decode(Int.self, forKey: .working)) ?? 0)
        failed = max(0, (try? c.decode(Int.self, forKey: .failed)) ?? 0)
        done = max(0, (try? c.decode(Int.self, forKey: .done)) ?? 0)
        if let explicitRedacted = try? c.decode(Bool.self, forKey: .redacted) {
            redacted = explicitRedacted
        } else {
            redacted = true
        }
        items = (try? c.decode(ResilientArray<HCFleetWireItem>.self, forKey: .items))?.elements ?? []
        avatarLook = try? c.decodeIfPresent(HCFleetWireAvatarLook.self, forKey: .avatarLook)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(avatarLook, forKey: .avatarLook)
        try c.encode(done, forKey: .done)
        try c.encode(eventTs, forKey: .eventTs)
        try c.encode(failed, forKey: .failed)
        try c.encode(items, forKey: .items)
        try c.encode(needsYou, forKey: .needsYou)
        try c.encode(redacted, forKey: .redacted)
        try c.encode(rev, forKey: .rev)
        try c.encode(v, forKey: .v)
        try c.encode(working, forKey: .working)
    }
}
