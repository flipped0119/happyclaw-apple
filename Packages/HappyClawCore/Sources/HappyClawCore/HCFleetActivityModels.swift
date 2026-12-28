import Foundation
import HappyClawKit

// MARK: - Fleet Activity Core Models (RFC-0002 §2.5 / §3.2)

public enum HCFleetPhase: String, Codable, Equatable, Hashable, Sendable {
    case idle
    case working
    case needsYou
    case failed
    case done
}

public enum HCFleetItemKind: String, Codable, Equatable, Hashable, Sendable {
    case question
    case approval
    case blocked
    case working
    case failed
    case done
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self = HCFleetItemKind(rawValue: raw) ?? .unknown
    }

    public init(wireKind: String) {
        self = HCFleetItemKind(rawValue: wireKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .unknown
    }

    /// Deterministic priority rank for deduplication and display ordering.
    public var sortRank: Int {
        switch self {
        case .question: return 0
        case .approval: return 1
        case .blocked: return 2
        case .failed: return 3
        case .working: return 4
        case .done: return 5
        case .unknown: return 6
        }
    }

    public var isNeedsYou: Bool {
        switch self {
        case .question, .approval, .blocked:
            return true
        default:
            return false
        }
    }
}

public struct HCFleetProgress: Codable, Equatable, Hashable, Sendable {
    public let done: Int
    public let total: Int

    public init?(done: Int, total: Int) {
        guard total > 0 else { return nil }
        self.done = min(max(0, done), total)
        self.total = total
    }

    public init?(wire: HCFleetWireProgress?) {
        guard let wire else { return nil }
        self.init(done: wire.done, total: wire.total)
    }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(done) / Double(total), 0), 1)
    }

    public var toWire: HCFleetWireProgress {
        HCFleetWireProgress(done: done, total: total)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedDone = try c.decode(Int.self, forKey: .done)
        let decodedTotal = try c.decode(Int.self, forKey: .total)
        guard let valid = HCFleetProgress(done: decodedDone, total: decodedTotal) else {
            throw DecodingError.dataCorruptedError(
                forKey: .total,
                in: c,
                debugDescription: "HCFleetProgress.total must be > 0"
            )
        }
        self = valid
    }
}

public struct HCFleetAvatarLook: Codable, Equatable, Hashable, Sendable {
    public let style: String
    public let accent: String
    public let scheme: String?

    public init(style: String, accent: String, scheme: String? = nil) {
        self.style = style
        self.accent = accent
        self.scheme = scheme
    }

    public init(wire: HCFleetWireAvatarLook) {
        self.style = wire.style
        self.accent = wire.accent
        self.scheme = wire.scheme
    }

    public var toWire: HCFleetWireAvatarLook {
        HCFleetWireAvatarLook(style: style, accent: accent, scheme: scheme)
    }
}

public struct HCFleetItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public static let maxTitleChars = 48
    public static let maxTitleBytes = 96
    public static let maxPlaceChars = 36
    public static let maxPlaceBytes = 64
    public static let maxDetailChars = 64
    public static let maxDetailBytes = 128
    public static let maxWorkflowPhaseChars = 24
    public static let maxWorkflowPhaseBytes = 48
    public static let maxDeepLinkBytes = 256
    public static let fallbackDeepLink = "happyclaw://pending"

    public let id: String
    public let kind: HCFleetItemKind
    public let title: String
    public let place: String?
    public let detail: String?
    public let workflowPhase: String?
    public let since: Int64?
    public let deepLink: String?
    public let isBackground: Bool?
    public let progress: HCFleetProgress?

    public init(
        id: String,
        kind: HCFleetItemKind,
        title: String,
        place: String? = nil,
        detail: String? = nil,
        workflowPhase: String? = nil,
        since: Int64? = nil,
        deepLink: String? = nil,
        isBackground: Bool? = nil,
        progress: HCFleetProgress? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = HCFleetPayloadBudget.truncateGraphemeClusters(
            title,
            maxCharacters: Self.maxTitleChars,
            maxUTF8Bytes: Self.maxTitleBytes
        )
        self.place = place.flatMap { raw in
            let trimmed = HCFleetPayloadBudget.truncateGraphemeClusters(
                raw,
                maxCharacters: Self.maxPlaceChars,
                maxUTF8Bytes: Self.maxPlaceBytes
            )
            return trimmed.isEmpty ? nil : trimmed
        }
        self.detail = detail.flatMap { raw in
            let trimmed = HCFleetPayloadBudget.truncateGraphemeClusters(
                raw,
                maxCharacters: Self.maxDetailChars,
                maxUTF8Bytes: Self.maxDetailBytes
            )
            return trimmed.isEmpty ? nil : trimmed
        }
        self.workflowPhase = workflowPhase.flatMap { raw in
            let trimmed = HCFleetPayloadBudget.truncateGraphemeClusters(
                raw,
                maxCharacters: Self.maxWorkflowPhaseChars,
                maxUTF8Bytes: Self.maxWorkflowPhaseBytes
            )
            return trimmed.isEmpty ? nil : trimmed
        }
        self.since = since.map { max(0, min($0, HCFleetState.maxEventTimestamp)) }
        self.deepLink = deepLink.map(Self.sanitizedDeepLink)
        self.isBackground = isBackground
        self.progress = progress
    }

    public init(wire: HCFleetWireItem) {
        self.init(
            id: wire.id,
            kind: HCFleetItemKind(wireKind: wire.kind),
            title: wire.title,
            place: wire.place,
            detail: wire.detail,
            workflowPhase: wire.workflowPhase,
            since: wire.since,
            deepLink: wire.deepLink,
            isBackground: wire.isBackground,
            progress: HCFleetProgress(wire: wire.progress)
        )
    }

    public var toWire: HCFleetWireItem {
        HCFleetWireItem(
            id: id,
            kind: kind.rawValue,
            title: title,
            place: place,
            detail: detail,
            workflowPhase: workflowPhase,
            since: since,
            deepLink: deepLink,
            isBackground: isBackground,
            progress: progress?.toWire
        )
    }

    public static func sanitizedDeepLink(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxDeepLinkBytes,
              let url = URL(string: trimmed),
              HCSystemRoute.parse(url) != nil else {
            return fallbackDeepLink
        }
        return trimmed
    }

    enum CodingKeys: String, CodingKey {
        case deepLink, detail, id, isBackground, kind, place, progress, since, title, workflowPhase
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let kind = (try? c.decode(HCFleetItemKind.self, forKey: .kind)) ?? .unknown
        let title = (try? c.decode(String.self, forKey: .title)) ?? ""
        let place = try? c.decodeIfPresent(String.self, forKey: .place)
        let detail = try? c.decodeIfPresent(String.self, forKey: .detail)
        let workflowPhase = try? c.decodeIfPresent(String.self, forKey: .workflowPhase)
        let since = try? c.decodeIfPresent(Int64.self, forKey: .since)
        let deepLink = try? c.decodeIfPresent(String.self, forKey: .deepLink)
        let isBackground = try? c.decodeIfPresent(Bool.self, forKey: .isBackground)
        // Invalid progress (e.g. total <= 0) degrades safely to nil rather than failing item decode.
        let progress: HCFleetProgress? = {
            if let wireProgress = try? c.decodeIfPresent(HCFleetWireProgress.self, forKey: .progress) {
                return HCFleetProgress(wire: wireProgress)
            }
            return nil
        }()
        self.init(
            id: id,
            kind: kind,
            title: title,
            place: place,
            detail: detail,
            workflowPhase: workflowPhase,
            since: since,
            deepLink: deepLink,
            isBackground: isBackground,
            progress: progress
        )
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

/// Core Fleet Live Activity state shared across `HappyClawCore`, `Apps/iOS/Shared`, and `Apps/Widgets`.
/// Wire keys match the server's canonical `content-state` JSON byte-for-byte.
public struct HCFleetState: Codable, Equatable, Hashable, Sendable {
    public static let currentSchemaVersion = 2
    public static let maxRev: Int64 = 9_007_199_254_740_991
    public static let maxEventTimestamp: Int64 = 4_102_444_800
    public static let maxCount = 9_999
    public static let maxItemCount = 4

    public let v: Int
    public let rev: Int64
    public let eventTs: Int64
    public let needsYou: Int
    public let working: Int
    public let failed: Int
    public let done: Int
    public let redacted: Bool
    public let items: [HCFleetItem]
    public let avatarLook: HCFleetAvatarLook?

    public init(
        v: Int = HCFleetState.currentSchemaVersion,
        rev: Int64 = 0,
        eventTs: Int64 = 0,
        needsYou: Int = 0,
        working: Int = 0,
        failed: Int = 0,
        done: Int = 0,
        redacted: Bool = true,
        items: [HCFleetItem] = [],
        avatarLook: HCFleetAvatarLook? = nil
    ) {
        self.v = max(1, v)
        self.rev = min(max(0, rev), Self.maxRev)
        self.eventTs = min(max(0, eventTs), Self.maxEventTimestamp)
        self.needsYou = min(max(0, needsYou), Self.maxCount)
        self.working = min(max(0, working), Self.maxCount)
        self.failed = min(max(0, failed), Self.maxCount)
        self.done = min(max(0, done), Self.maxCount)
        self.redacted = redacted
        // Unknown future versions (v > 2) must never display plaintext items.
        if self.v > Self.currentSchemaVersion {
            self.items = []
        } else {
            self.items = Array(Self.deduplicateKeepingHigherPriority(items).prefix(Self.maxItemCount))
        }
        self.avatarLook = avatarLook
    }

    public init(wire: HCFleetWireState) {
        self.init(
            v: wire.v,
            rev: wire.rev,
            eventTs: wire.eventTs,
            needsYou: wire.needsYou,
            working: wire.working,
            failed: wire.failed,
            done: wire.done,
            redacted: wire.redacted,
            items: wire.items.map(HCFleetItem.init(wire:)),
            avatarLook: wire.avatarLook.map(HCFleetAvatarLook.init(wire:))
        )
    }

    public func toWire() -> HCFleetWireState {
        HCFleetWireState(
            v: v,
            rev: rev,
            eventTs: eventTs,
            needsYou: needsYou,
            working: working,
            failed: failed,
            done: done,
            redacted: redacted,
            items: items.map(\.toWire),
            avatarLook: avatarLook?.toWire
        )
    }

    public var isUnsupportedFutureVersion: Bool {
        v > Self.currentSchemaVersion
    }

    public var effectiveRedacted: Bool {
        redacted || isUnsupportedFutureVersion
    }

    public var totalActiveCount: Int {
        needsYou + working + failed
    }

    public var phase: HCFleetPhase {
        if needsYou > 0 { return .needsYou }
        if failed > 0 { return .failed }
        if working > 0 { return .working }
        if done > 0 { return .done }
        return .idle
    }

    /// Returns a strictly redacted projection preserving only counts, schema metadata,
    /// and optional generic redacted items.
    public func redactedCopy() -> HCFleetState {
        HCFleetState(
            v: v,
            rev: rev,
            eventTs: eventTs,
            needsYou: needsYou,
            working: working,
            failed: failed,
            done: done,
            redacted: true,
            items: [],
            avatarLook: nil
        )
    }

    static func deduplicateKeepingHigherPriority(_ rawItems: [HCFleetItem]) -> [HCFleetItem] {
        var bestById: [String: HCFleetItem] = [:]
        var orderedIds: [String] = []
        for item in rawItems {
            if let existing = bestById[item.id] {
                if isHigherPriority(item, than: existing) {
                    bestById[item.id] = item
                }
            } else {
                bestById[item.id] = item
                orderedIds.append(item.id)
            }
        }
        return orderedIds.compactMap { bestById[$0] }
    }

    static func isHigherPriority(_ lhs: HCFleetItem, than rhs: HCFleetItem) -> Bool {
        if lhs.kind.sortRank != rhs.kind.sortRank {
            return lhs.kind.sortRank < rhs.kind.sortRank
        }
        let ls = lhs.since ?? Int64.max
        let rs = rhs.since ?? Int64.max
        if ls != rs {
            return ls < rs
        }
        return lhs.id < rhs.id
    }

    enum CodingKeys: String, CodingKey {
        case avatarLook, done, eventTs, failed, items, needsYou, redacted, rev, v, working
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let v = (try? c.decode(Int.self, forKey: .v)) ?? Self.currentSchemaVersion
        let rev = (try? c.decode(Int64.self, forKey: .rev)) ?? 0
        let eventTs = (try? c.decode(Int64.self, forKey: .eventTs)) ?? 0
        let needsYou = (try? c.decode(Int.self, forKey: .needsYou)) ?? 0
        let working = (try? c.decode(Int.self, forKey: .working)) ?? 0
        let failed = (try? c.decode(Int.self, forKey: .failed)) ?? 0
        let done = (try? c.decode(Int.self, forKey: .done)) ?? 0
        // Fail closed when `redacted` is missing, null, or non-boolean.
        let redacted = (try? c.decode(Bool.self, forKey: .redacted)) ?? true
        let items = (try? c.decode(ResilientArray<HCFleetItem>.self, forKey: .items))?.elements ?? []
        let avatarLook = try? c.decodeIfPresent(HCFleetAvatarLook.self, forKey: .avatarLook)
        self.init(
            v: v,
            rev: rev,
            eventTs: eventTs,
            needsYou: needsYou,
            working: working,
            failed: failed,
            done: done,
            redacted: redacted,
            items: items,
            avatarLook: avatarLook
        )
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

// MARK: - Dynamic Island Pure Presentation Descriptors (Zero SwiftUI)

public enum HCIslandGlyphLook: String, Equatable, Hashable, Sendable {
    case attention
    case failed
    case working
    case done
    case idle
}

public struct HCIslandCell: Equatable, Hashable, Sendable {
    public let count: Int
    public let glyph: HCIslandGlyphLook
    public let accessibilityLabel: String

    public init(count: Int, glyph: HCIslandGlyphLook, accessibilityLabel: String) {
        self.count = max(0, count)
        self.glyph = glyph
        self.accessibilityLabel = accessibilityLabel
    }
}

public enum HCFleetText {
    /// Compact primary summary used in Lock Screen header, notification alert body, and expanded island.
    public static func summaryLine(for state: HCFleetState) -> String {
        if state.effectiveRedacted {
            if state.needsYou > 0 { return "有任务需要查看" }
            if state.failed > 0 { return "有任务执行异常" }
            if state.working > 0 { return "\(state.working) 项任务正在执行" }
            if state.done > 0 { return "\(state.done) 项任务已完成" }
            return "HappyClaw 待命"
        }
        if state.needsYou > 0 {
            return "\(state.needsYou) 项待处理"
        }
        if state.failed > 0 {
            return "\(state.failed) 项异常"
        }
        if state.working > 0 {
            return "\(state.working) 项任务正在执行"
        }
        if state.done > 0 {
            return "\(state.done) 项已完成"
        }
        return "暂无活跃任务"
    }

    /// Generic safe title used for redacted placeholder items (RFC-0002 §2.5).
    public static func genericRedactedTitle(for kind: HCFleetItemKind) -> String {
        switch kind {
        case .question: return "待回答问题"
        case .approval: return "待确认事项"
        case .blocked: return "待跟进任务"
        case .failed: return "执行异常"
        case .working: return "任务执行中"
        case .done: return "任务已完成"
        case .unknown: return "任务更新"
        }
    }

    /// Derives up to two compact island cells (primary + secondary) for Dynamic Island trailing/minimal slots.
    public static func compactCells(for state: HCFleetState) -> [HCIslandCell] {
        var cells: [HCIslandCell] = []
        if state.needsYou > 0 {
            cells.append(HCIslandCell(count: state.needsYou, glyph: .attention, accessibilityLabel: "\(state.needsYou) 项待处理"))
        }
        if state.failed > 0 {
            cells.append(HCIslandCell(count: state.failed, glyph: .failed, accessibilityLabel: "\(state.failed) 项异常"))
        }
        if state.working > 0 {
            cells.append(HCIslandCell(count: state.working, glyph: .working, accessibilityLabel: "\(state.working) 项执行中"))
        }
        if cells.isEmpty && state.done > 0 {
            cells.append(HCIslandCell(count: state.done, glyph: .done, accessibilityLabel: "\(state.done) 项已完成"))
        }
        if cells.isEmpty {
            cells.append(HCIslandCell(count: 0, glyph: .idle, accessibilityLabel: "空闲"))
        }
        return Array(cells.prefix(2))
    }
}
