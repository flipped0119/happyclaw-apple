import AppIntents
import Foundation
import HappyClawCore
import HappyClawKit
import SwiftUI
import WidgetKit

// MARK: - Domain Freshness & Safe Date Ordering (RFC-0002 §4.1 / §4.2)

/// Separates Status and Activity freshness domains so updates in one domain never forge freshness in the other.
enum HCWidgetTimelineDomain: Sendable {
    case status
    case activity

    /// Snapshot decays to stale after 30 minutes without an authentic refresh for its domain.
    static let staleInterval: TimeInterval = 30 * 60

    func updatedAt(in snapshot: HCSystemSnapshot) -> Date {
        if snapshot.schemaVersion < 2 {
            return snapshot.updatedAt
        }
        switch self {
        case .status:
            return snapshot.statusUpdatedAt ?? .distantPast
        case .activity:
            return snapshot.activityUpdatedAt ?? .distantPast
        }
    }

    func staleDate(for snapshot: HCSystemSnapshot) -> Date {
        updatedAt(in: snapshot).addingTimeInterval(Self.staleInterval)
    }

    func isStale(snapshot: HCSystemSnapshot, at date: Date) -> Bool {
        let refreshedAt = updatedAt(in: snapshot)
        if refreshedAt.timeIntervalSinceReferenceDate <= Date.distantPast.timeIntervalSinceReferenceDate + 1 {
            return true
        }
        let staleAt = staleDate(for: snapshot)
        return date.timeIntervalSinceReferenceDate >= staleAt.timeIntervalSinceReferenceDate
    }
}

// MARK: - 5-Point Privacy Gate Evaluator (Provider, View.body & EntityQuery)

/// Shared fail-closed privacy gate evaluator used across Timeline Providers, Widget `View.body`
/// render-time checks, and `HCWorkspaceEntityQuery` (RFC-0002 §4.1 / §4.2).
enum HCWidgetPrivacyEvaluator {
    /// Evaluates the full 5-point `HCFleetLocalPrivacyGateCache` gate plus App Lock authentication grace state at `date`.
    static func isPlaintextAllowed(
        for snapshot: HCSystemSnapshot,
        at date: Date = Date(),
        gateCache: HCFleetLocalPrivacyGateCache = .shared
    ) -> Bool {
        let nowMs = HCFleetLocalPrivacyGateCache.currentTimeMs(now: date)
        guard gateCache.allowsSnapshotPlaintext(snapshot, nowMs: nowMs) else {
            return false
        }
        return !snapshot.shouldRedactSensitiveContent(at: date)
    }

    /// Render-time secondary verification invoked inside Widget `View.body`.
    /// Evaluates the live wall clock `now` against the latest `stat`-validated `privacy-gate.json`
    /// (preserving wall-clock rollback defense and lease expiry) and checks `entryDate` only for
    /// future pre-rendered timeline entries (`entryDate > now`), preventing false redaction when
    /// `privacy-gate.json` is refreshed after `entryDate`.
    static func isPlaintextAllowedForRender(
        snapshot: HCSystemSnapshot,
        entryDate: Date,
        entryIsRedacted: Bool,
        now: Date = Date(),
        gateCache: HCFleetLocalPrivacyGateCache = .shared
    ) -> Bool {
        gateCache.allowsSnapshotPlaintextForRender(
            snapshot,
            entryDate: entryDate,
            entryIsRedacted: entryIsRedacted,
            now: now
        )
    }
}

// MARK: - Ordered Multi-Entry Timeline & Smart Stack Relevance

enum HCWidgetTimelineSupport {
    /// Reads the bounded App Group snapshot (`<= 65,536 B`) without throwing.
    static func readSnapshot() -> HCSystemSnapshot? {
        HCSystemSnapshotStore.configured()?.readForDisplay()
    }

    /// Computes strictly ordered future transition dates (staleness decay, plaintext lease expiry, App Lock delay expiry)
    /// using `.timeIntervalSinceReferenceDate` comparisons exclusively (zero `Date.>=` / `Date.<=`).
    static func transitionDates(
        for snapshot: HCSystemSnapshot?,
        domain: HCWidgetTimelineDomain,
        after now: Date,
        gateCache: HCFleetLocalPrivacyGateCache = .shared
    ) -> [Date] {
        guard let snapshot else { return [] }
        let nowRef = now.timeIntervalSinceReferenceDate
        var candidates: [Date] = []

        let staleAt = domain.staleDate(for: snapshot)
        if staleAt.timeIntervalSinceReferenceDate > nowRef {
            candidates.append(staleAt)
        }

        if let gate = gateCache.currentGate(), !gate.redacted {
            let nowMs = HCFleetLocalPrivacyGateCache.currentTimeMs(now: now)
            if gate.isLeaseActive(atMs: nowMs) {
                let leaseExpiry = Date(timeIntervalSince1970: Double(gate.leaseExpiresAtMs) / 1_000.0)
                if leaseExpiry.timeIntervalSinceReferenceDate > nowRef {
                    candidates.append(leaseExpiry)
                }
            }
        }

        if let lock = snapshot.appLock, lock.enabled, lock.delaySeconds > 0, let lastActive = lock.lastActiveAt {
            let lockExpiry = lastActive.addingTimeInterval(TimeInterval(lock.delaySeconds))
            if lockExpiry.timeIntervalSinceReferenceDate > nowRef {
                candidates.append(lockExpiry)
            }
        }

        let sorted = candidates.sorted { lhs, rhs in
            lhs.timeIntervalSinceReferenceDate < rhs.timeIntervalSinceReferenceDate
        }
        var deduplicated: [Date] = []
        deduplicated.reserveCapacity(sorted.count)
        for date in sorted {
            if let last = deduplicated.last,
               abs(date.timeIntervalSinceReferenceDate - last.timeIntervalSinceReferenceDate) < 1.0 {
                continue
            }
            deduplicated.append(date)
        }
        return deduplicated
    }

    /// Builds an ordered multi-entry `Timeline` with `policy: .never`, always starting with `now`
    /// followed by deterministic staleness and privacy-lease decay entries.
    static func buildTimeline<Entry: TimelineEntry>(
        snapshot: HCSystemSnapshot?,
        domain: HCWidgetTimelineDomain,
        now: Date = Date(),
        gateCache: HCFleetLocalPrivacyGateCache = .shared,
        makeEntry: (Date) -> Entry
    ) -> Timeline<Entry> {
        let laterDates = transitionDates(for: snapshot, domain: domain, after: now, gateCache: gateCache)
        var entries: [Entry] = [makeEntry(now)]
        entries.reserveCapacity(1 + laterDates.count)
        for date in laterDates {
            entries.append(makeEntry(date))
        }
        return Timeline(entries: entries, policy: .never)
    }

    /// Smart Stack `TimelineEntryRelevance` score (RFC-0002 §4.2):
    /// `pending > 0` → `90`, `running > 0` → `60`, `isStale` → `10`, idle / signed-out / empty → `0`.
    static func relevanceScore(
        pending: Int,
        running: Int,
        isStale: Bool,
        isSignedOutOrEmpty: Bool
    ) -> Float {
        if isSignedOutOrEmpty {
            return 0
        }
        if isStale {
            return 10
        }
        if pending > 0 {
            return 90
        }
        if running > 0 {
            return 60
        }
        return 0
    }

    static func relevance(
        pending: Int,
        running: Int,
        isStale: Bool,
        isSignedOutOrEmpty: Bool
    ) -> TimelineEntryRelevance {
        TimelineEntryRelevance(
            score: relevanceScore(
                pending: pending,
                running: running,
                isStale: isStale,
                isSignedOutOrEmpty: isSignedOutOrEmpty
            )
        )
    }

    /// Resolves a validated `happyclaw://` deep link URL with fail-safe fallback to `happyclaw://pending`.
    static func safeDeepLinkURL(_ raw: String?, fallback: URL = HCSystemRoute.pending.url) -> URL {
        guard let raw,
              let url = URL(string: raw),
              HCSystemRoute.parse(url) != nil else {
            return fallback
        }
        return url
    }
}

// MARK: - Non-Optional Sentinel Workspace Entity & Privacy-Gated Query

/// Non-optional workspace parameter entity for Edit Widget configuration (`id == "__all__"` represents all workspaces).
nonisolated struct HCWorkspaceEntity: AppEntity, Hashable, Sendable {
    static let allIdentifier = "__all__"
    static let all = HCWorkspaceEntity(id: allIdentifier, name: "全部工作区")

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "工作区"
    static let defaultQuery = HCWorkspaceEntityQuery()

    var id: String
    var name: String

    var isAll: Bool {
        id == Self.allIdentifier
    }

    var displayRepresentation: DisplayRepresentation {
        isAll ? DisplayRepresentation(title: "全部工作区") : DisplayRepresentation(title: "\(name)")
    }
}

/// Privacy-gated workspace query: returns `[.all]` only whenever the gate is locked, expired, or signed out;
/// matches only current `(accountHash, bindingTag)` scoped `entityKey` entries when plaintext is allowed.
nonisolated struct HCWorkspaceEntityQuery: EntityStringQuery, Sendable {
    static func scopedWorkspaces(
        at now: Date = Date(),
        gateCache: HCFleetLocalPrivacyGateCache = .shared
    ) -> [HCSystemSnapshotContent.WorkspaceSummary] {
        guard let snapshot = HCWidgetTimelineSupport.readSnapshot(),
              snapshot.connectionStatus != .signedOut,
              HCWidgetPrivacyEvaluator.isPlaintextAllowed(for: snapshot, at: now, gateCache: gateCache),
              let gate = gateCache.currentGate(),
              !gate.accountHash.isEmpty,
              !gate.bindingTag.isEmpty else {
            return []
        }
        let acc8 = String(gate.accountHash.lowercased().prefix(8))
        let bind8 = String(gate.bindingTag.lowercased().prefix(8))
        let expectedPrefix = "w:\(acc8):\(bind8):"
        return snapshot.workspaces.filter { $0.entityKey.hasPrefix(expectedPrefix) }
    }

    func entities(for identifiers: [String]) async throws -> [HCWorkspaceEntity] {
        let workspaces = Self.scopedWorkspaces()
        let byKey = Dictionary(
            workspaces.map { ($0.entityKey, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        var results: [HCWorkspaceEntity] = []
        results.reserveCapacity(identifiers.count)
        var seen = Set<String>()
        for id in identifiers {
            guard seen.insert(id).inserted else { continue }
            if id == HCWorkspaceEntity.allIdentifier {
                results.append(.all)
            } else if let summary = byKey[id] {
                results.append(HCWorkspaceEntity(id: summary.entityKey, name: summary.name))
            }
        }
        return results
    }

    func entities(matching string: String) async throws -> [HCWorkspaceEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return try await suggestedEntities()
        }
        var matches: [HCWorkspaceEntity] = []
        if HCWorkspaceEntity.all.name.localizedCaseInsensitiveContains(query) {
            matches.append(.all)
        }
        for ws in Self.scopedWorkspaces() where ws.name.localizedCaseInsensitiveContains(query) {
            matches.append(HCWorkspaceEntity(id: ws.entityKey, name: ws.name))
        }
        return matches
    }

    func suggestedEntities() async throws -> [HCWorkspaceEntity] {
        let scoped = Self.scopedWorkspaces().map { HCWorkspaceEntity(id: $0.entityKey, name: $0.name) }
        return [.all] + scoped
    }

    func defaultResult() async -> HCWorkspaceEntity? {
        .all
    }
}

// MARK: - Scoped Workspace Resolution Helper

enum HCWidgetWorkspaceScope: Equatable, Sendable {
    case all
    case workspace(HCSystemSnapshotContent.WorkspaceSummary)
    case missingSelection
    case redacted

    static func resolve(
        selection: HCWorkspaceEntity,
        in snapshot: HCSystemSnapshot,
        allowPlaintext: Bool
    ) -> HCWidgetWorkspaceScope {
        guard allowPlaintext else {
            return .redacted
        }
        if selection.isAll {
            return .all
        }
        if let accountHash = snapshot.accountHash, !accountHash.isEmpty,
           let bindingTag = snapshot.bindingTag, !bindingTag.isEmpty {
            let acc8 = String(accountHash.lowercased().prefix(8))
            let bind8 = String(bindingTag.lowercased().prefix(8))
            let expectedPrefix = "w:\(acc8):\(bind8):"
            guard selection.id.hasPrefix(expectedPrefix) else {
                return .missingSelection
            }
        }
        if let matched = snapshot.workspaces.first(where: { $0.entityKey == selection.id }) {
            return .workspace(matched)
        }
        return .missingSelection
    }
}
