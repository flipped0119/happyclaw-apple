import Foundation

/// Raw source item projected into a deterministic, privacy-safe `HCFleetState` (RFC-0002 §2.5 / §3.2).
public struct HCFleetSourceItem: Equatable, Hashable, Sendable {
    public let id: String
    public let kind: HCFleetItemKind
    public let title: String
    public let place: String?
    public let detail: String?
    public let workflowPhase: String?
    public let since: Int64?
    public let deepLink: String?
    public let isBackground: Bool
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
        isBackground: Bool = false,
        progress: HCFleetProgress? = nil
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
}

/// Pure, deterministic builder projecting `HCFleetSourceItem` collections into budget-checked
/// `HCFleetState` snapshots with safe deduplication, priority ordering, and strict redaction.
public enum HCFleetSnapshotBuilder {
    public static let maxRedactedItems = 2

    /// Builds a normalized `HCFleetState` respecting RFC-0002 §2.5 deduplication, priority order,
    /// strict redaction allowlist, and the 3,072-byte `content-state` payload budget.
    public static func build(
        sources: [HCFleetSourceItem],
        rev: Int64,
        eventTs: Int64,
        redacted: Bool,
        includeRedactedPlaceholderItems: Bool = false,
        avatarLook: HCFleetAvatarLook? = nil,
        maxPayloadBytes: Int = HCFleetPayloadBudget.maxEncodedPayloadBytes
    ) -> HCFleetState {
        let deduped = deduplicate(sources)
        let sorted = deduped.sorted(by: isHigherPriority)

        var needsYou = 0
        var working = 0
        var failed = 0
        var done = 0
        for src in sorted {
            switch src.kind {
            case .question, .approval, .blocked:
                needsYou += 1
            case .working:
                working += 1
            case .failed:
                failed += 1
            case .done:
                done += 1
            case .unknown:
                break
            }
        }

        let projectedItems: [HCFleetItem]
        if redacted {
            if includeRedactedPlaceholderItems {
                // RFC-0002 §2.5 redaction allowlist: at most 2 generic items (`r:0`, `r:1`),
                // generic title, empty place/detail/workflowPhase, fallback deepLink, no progress/background flags.
                projectedItems = sorted.prefix(maxRedactedItems).enumerated().map { index, src in
                    HCFleetItem(
                        id: "r:\(index)",
                        kind: src.kind,
                        title: HCFleetText.genericRedactedTitle(for: src.kind),
                        place: nil,
                        detail: nil,
                        workflowPhase: nil,
                        since: nil,
                        deepLink: HCFleetItem.fallbackDeepLink,
                        isBackground: nil,
                        progress: nil
                    )
                }
            } else {
                projectedItems = []
            }
        } else {
            projectedItems = sorted.prefix(HCFleetState.maxItemCount).map { src in
                HCFleetItem(
                    id: src.id,
                    kind: src.kind,
                    title: src.title.trimmingCharacters(in: .whitespacesAndNewlines),
                    place: src.place?.trimmingCharacters(in: .whitespacesAndNewlines),
                    detail: src.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
                    workflowPhase: src.workflowPhase?.trimmingCharacters(in: .whitespacesAndNewlines),
                    since: src.since,
                    deepLink: src.deepLink ?? HCFleetItem.fallbackDeepLink,
                    isBackground: src.isBackground ? true : nil,
                    progress: src.progress
                )
            }
        }

        let rawState = HCFleetState(
            v: HCFleetState.currentSchemaVersion,
            rev: rev,
            eventTs: eventTs,
            needsYou: needsYou,
            working: working,
            failed: failed,
            done: done,
            redacted: redacted,
            items: projectedItems,
            avatarLook: redacted ? nil : avatarLook
        )
        return HCFleetPayloadBudget.fitContentState(rawState, maxBytes: maxPayloadBytes)
    }

    /// Deduplicates source items by `id`, deterministically keeping the higher-priority record
    /// (smaller `sortRank`, then earliest `since`, then lexicographical `title` / `id`).
    public static func deduplicate(_ sources: [HCFleetSourceItem]) -> [HCFleetSourceItem] {
        var bestById: [String: HCFleetSourceItem] = [:]
        bestById.reserveCapacity(sources.count)
        for item in sources {
            let key = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            if let existing = bestById[key] {
                if isHigherPriority(item, existing) {
                    bestById[key] = item
                }
            } else {
                bestById[key] = item
            }
        }
        return Array(bestById.values)
    }

    public static func isHigherPriority(_ lhs: HCFleetSourceItem, _ rhs: HCFleetSourceItem) -> Bool {
        if lhs.kind.sortRank != rhs.kind.sortRank {
            return lhs.kind.sortRank < rhs.kind.sortRank
        }
        let ls = lhs.since ?? Int64.max
        let rs = rhs.since ?? Int64.max
        if ls != rs {
            return ls < rs
        }
        if lhs.id != rhs.id {
            return lhs.id < rhs.id
        }
        return lhs.title < rhs.title
    }
}
