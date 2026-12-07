import Foundation

// MARK: - Unified Fleet Live Activity Models (Adapted from nwverse/persona, MIT)

/// Overall urgency phase of the unified HappyClaw Fleet Live Activity.
public enum HCFleetPhase: String, Codable, Hashable, Sendable {
    case needsYou
    case working
    case failed
    case done
    case none

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = HCFleetPhase(rawValue: raw) ?? .none
    }
}

/// Classification of a single item surfaced in the unified Dynamic Island & Lock Screen activity.
public enum HCFleetItemKind: String, Codable, Hashable, Sendable {
    case question
    case approval
    case working
    case failed
    case done

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = HCFleetItemKind(rawValue: raw) ?? .working
    }

    public var isNeedsYou: Bool {
        self == .question || self == .approval
    }

    /// Lower value = higher priority in the expanded island / lock screen rows.
    public var sortRank: Int {
        switch self {
        case .question: return 0
        case .approval: return 1
        case .working: return 2
        case .failed: return 3
        case .done: return 4
        }
    }
}

/// Compact static progress bar payload (e.g. active TodoWrite checklist steps).
public struct HCFleetProgress: Codable, Hashable, Sendable {
    public var done: Int
    public var total: Int

    public init(done: Int, total: Int) {
        let safeTotal = max(0, total)
        self.total = safeTotal
        self.done = min(max(0, done), safeTotal)
    }

    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(max(Double(done) / Double(total), 0), 1)
    }

    enum CodingKeys: String, CodingKey { case done, total }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedTotal = max(0, (try? c.decodeIfPresent(Int.self, forKey: .total)) ?? 0)
        let decodedDone = (try? c.decodeIfPresent(Int.self, forKey: .done)) ?? 0
        self.total = decodedTotal
        self.done = min(max(0, decodedDone), decodedTotal)
    }
}

/// One row inside the expanded Dynamic Island or Lock Screen Fleet card.
public struct HCFleetItem: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var kind: HCFleetItemKind
    public var title: String
    /// Workspace or context label drawn beside `title` in muted caption style.
    public var place: String
    /// Optional concise detail line (AskUserQuestion text, approval hint, tool/progress status, or completion/error summary).
    public var detail: String
    /// Unix epoch seconds for the live `Text(timerInterval:)` elapsed timer when `.working`.
    public var since: Double?
    /// Target `happyclaw://` deep link URL string for clickable `Link` rows.
    public var deepLink: String
    /// Marks delegated background work items or tasks with explicit multi-step progress bars.
    public var isBackground: Bool
    public var progress: HCFleetProgress?

    public init(
        id: String,
        kind: HCFleetItemKind,
        title: String,
        place: String = "",
        detail: String = "",
        since: Double? = nil,
        deepLink: String = HCSystemRoute.pending.url.absoluteString,
        isBackground: Bool = false,
        progress: HCFleetProgress? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.place = place
        self.detail = detail
        self.since = since.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.deepLink = deepLink
        self.isBackground = isBackground
        self.progress = progress.flatMap { $0.total > 0 ? $0 : nil }
    }

    public var sinceDate: Date? {
        guard let since, since.isFinite, since > 0 else { return nil }
        return Date(timeIntervalSince1970: since)
    }

    public var deepLinkURL: URL {
        if let url = URL(string: deepLink), HCSystemRoute.parse(url) != nil {
            return url
        }
        return HCSystemRoute.pending.url
    }

    /// True when the expanded island / lock screen renders a second detail or progress line under this row.
    public var usesTwoLines: Bool {
        kind.isNeedsYou || kind == .failed || isBackground || progress != nil
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, place, detail, since, deepLink, isBackground, progress
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? c.decodeIfPresent(HCFleetItemKind.self, forKey: .kind)) ?? .working
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "会话"
        place = (try? c.decodeIfPresent(String.self, forKey: .place)) ?? ""
        detail = (try? c.decodeIfPresent(String.self, forKey: .detail)) ?? ""
        if let rawSince = try? c.decodeIfPresent(Double.self, forKey: .since), rawSince.isFinite, rawSince > 0 {
            since = rawSince
        } else {
            since = nil
        }
        deepLink = (try? c.decodeIfPresent(String.self, forKey: .deepLink)) ?? HCSystemRoute.pending.url.absoluteString
        isBackground = (try? c.decodeIfPresent(Bool.self, forKey: .isBackground)) ?? false
        let decodedProgress = try? c.decodeIfPresent(HCFleetProgress.self, forKey: .progress)
        progress = decodedProgress.flatMap { $0.total > 0 ? $0 : nil }
        let rawID = (try? c.decodeIfPresent(String.self, forKey: .id))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        id = rawID.isEmpty ? "fallback:\(kind.rawValue):\(deepLink):\(title)" : rawID
    }
}

/// Compact appearance snapshot carried directly in `HCFleetState` so the widget extension renders
/// the user's chosen HappyClaw avatar and accent immediately without App Group or Keychain reads.
public struct HCFleetAvatarLook: Codable, Hashable, Sendable {
    public var styleRawValue: String
    public var accentPresetRawValue: String
    public var colorSchemeRawValue: String

    public static let `default` = HCFleetAvatarLook(
        style: .classic,
        accentPreset: .themeDefault,
        colorScheme: .orange
    )

    public init(
        styleRawValue: String,
        accentPresetRawValue: String = HCBrandAccentPreset.themeDefault.rawValue,
        colorSchemeRawValue: String = HappyClawColorScheme.orange.rawValue
    ) {
        self.styleRawValue = styleRawValue
        self.accentPresetRawValue = accentPresetRawValue
        self.colorSchemeRawValue = colorSchemeRawValue
    }

    public init(
        style: HCAssistantIconStyle,
        accentPreset: HCBrandAccentPreset,
        colorScheme: HappyClawColorScheme
    ) {
        self.styleRawValue = style.rawValue
        self.accentPresetRawValue = accentPreset.rawValue
        self.colorSchemeRawValue = colorScheme.rawValue
    }

    public var iconStyle: HCAssistantIconStyle {
        HCAssistantIconStyle(rawValue: styleRawValue) ?? .classic
    }

    public var accentPreset: HCBrandAccentPreset {
        HCBrandAccentPreset(rawValue: accentPresetRawValue) ?? .themeDefault
    }

    public var colorScheme: HappyClawColorScheme {
        HappyClawColorScheme(rawValue: colorSchemeRawValue) ?? .orange
    }

    enum CodingKeys: String, CodingKey {
        case styleRawValue = "style"
        case accentPresetRawValue = "accent"
        case colorSchemeRawValue = "scheme"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        styleRawValue = (try? c.decodeIfPresent(String.self, forKey: .styleRawValue)) ?? HCAssistantIconStyle.classic.rawValue
        accentPresetRawValue = (try? c.decodeIfPresent(String.self, forKey: .accentPresetRawValue)) ?? HCBrandAccentPreset.themeDefault.rawValue
        colorSchemeRawValue = (try? c.decodeIfPresent(String.self, forKey: .colorSchemeRawValue)) ?? HappyClawColorScheme.orange.rawValue
    }
}

/// Complete ContentState for HappyClaw's single unified Fleet Live Activity.
/// Strictly bounded in item count and string lengths to stay well within ActivityKit's 4 KB JSON budget.
public struct HCFleetState: Codable, Hashable, Sendable {
    public var needsYou: Int
    public var working: Int
    public var failed: Int
    public var done: Int
    public var items: [HCFleetItem]
    public var avatarLook: HCFleetAvatarLook

    public static let empty = HCFleetState()

    public init(
        needsYou: Int = 0,
        working: Int = 0,
        failed: Int = 0,
        done: Int = 0,
        items: [HCFleetItem] = [],
        avatarLook: HCFleetAvatarLook = .default
    ) {
        self.needsYou = max(0, needsYou)
        self.working = max(0, working)
        self.failed = max(0, failed)
        self.done = max(0, done)
        self.items = items
        self.avatarLook = avatarLook
    }

    /// Most urgent state across the fleet: needsYou > working > failed > done > none.
    public var phase: HCFleetPhase {
        if needsYou > 0 { return .needsYou }
        if working > 0 { return .working }
        if failed > 0 { return .failed }
        if done > 0 { return .done }
        return .none
    }

    /// Total count across all four categories (used to compute `+N 个` overflow even when `items` is capped).
    public var totalCount: Int {
        needsYou + working + failed + done
    }

    /// True while at least one session or delegated task actively runs or waits for the user.
    public var hasActiveActivity: Bool {
        needsYou > 0 || working > 0
    }

    public var showsNothing: Bool {
        totalCount == 0
    }

    /// Earliest start timestamp among running `.working` items (used for compact trailing timer fallback).
    public var earliestWorkingSince: Date? {
        items
            .filter { $0.kind == .working }
            .compactMap(\.sinceDate)
            .min()
    }

    /// Tapping the activity container itself opens the single item if only one exists; otherwise opens Pending/Chat.
    public var wholeDeepLinkURL: URL {
        if totalCount == 1, let only = items.first {
            return only.deepLinkURL
        }
        if needsYou > 0 || failed > 0 {
            return HCSystemRoute.pending.url
        }
        return HCSystemRoute.tab(.chat).url
    }

    /// Number of items omitted beyond the `showing` rows drawn on the expanded island / lock screen.
    public func hiddenCount(showing maxVisibleRows: Int) -> Int {
        let shown = min(items.count, max(0, maxVisibleRows))
        return max(0, totalCount - shown)
    }

    /// True when two two-line rows plus an overflow `+N` line need tighter vertical spacing to stay under iOS's ~160 pt cap.
    public func isIslandPacked(showing maxVisibleRows: Int = 2) -> Bool {
        guard hiddenCount(showing: maxVisibleRows) > 0 else { return false }
        let twoLineCount = items.prefix(max(0, maxVisibleRows)).filter(\.usesTwoLines).count
        return twoLineCount >= 2
    }

    /// Adaptive Lock Screen row cap so urgent/failed/background two-line rows stay strictly inside
    /// iOS's ~160 pt Lock Screen Live Activity height ceiling, summarizing remaining items with `+N 个`.
    public func lockScreenMaxVisibleRows(isStale: Bool = false) -> Int {
        let twoLineInTopThree = items.prefix(3).filter(\.usesTwoLines).count
        if twoLineInTopThree >= 2 || (isStale && twoLineInTopThree >= 1) {
            return 2
        }
        return 3
    }

    enum CodingKeys: String, CodingKey {
        case needsYou, working, failed, done, items, avatarLook
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        needsYou = max(0, (try? c.decodeIfPresent(Int.self, forKey: .needsYou)) ?? 0)
        working = max(0, (try? c.decodeIfPresent(Int.self, forKey: .working)) ?? 0)
        failed = max(0, (try? c.decodeIfPresent(Int.self, forKey: .failed)) ?? 0)
        done = max(0, (try? c.decodeIfPresent(Int.self, forKey: .done)) ?? 0)
        items = (try? c.decodeIfPresent([HCFleetItem].self, forKey: .items)) ?? []
        avatarLook = (try? c.decodeIfPresent(HCFleetAvatarLook.self, forKey: .avatarLook)) ?? .default
    }
}

// MARK: - Dynamic Island Compact / Minimal Cell Selection

/// What one side of the compact Dynamic Island (or the minimal island) displays.
public enum HCIslandCell: Hashable, Sendable {
    case needsYou(Int)
    case working(Int)
    case failed(Int)
    case done(Int)
    case timer(Date)
    case empty

    public var count: Int? {
        switch self {
        case let .needsYou(n), let .working(n), let .failed(n), let .done(n):
            return n
        case .timer, .empty:
            return nil
        }
    }

    /// Cells whose urgency is already signaled by the circular avatar beside them (so compact leading can render a bare colored number).
    public var saysItsState: Bool {
        switch self {
        case .needsYou, .working, .failed:
            return true
        case .done, .timer, .empty:
            return false
        }
    }

    /// Ordered non-zero count cells for the fleet: needsYou > working > failed > done.
    public static func countCells(for state: HCFleetState) -> [HCIslandCell] {
        var result: [HCIslandCell] = []
        if state.needsYou > 0 { result.append(.needsYou(state.needsYou)) }
        if state.working > 0 { result.append(.working(state.working)) }
        if state.failed > 0 { result.append(.failed(state.failed)) }
        if state.done > 0 { result.append(.done(state.done)) }
        return result
    }

    /// Compact Dynamic Island leading/trailing pairing:
    /// - Leading: highest-urgency count cell (drawn beside the circular avatar).
    /// - Trailing: second count cell when ≥ 2 categories are non-zero (e.g. `working 2` + `done 2` → `[avatar] 2` | `● 2`);
    ///   otherwise compact elapsed timer when work is running; otherwise `.empty`.
    public static func sides(_ state: HCFleetState) -> (left: HCIslandCell, right: HCIslandCell) {
        let counts = countCells(for: state)
        guard let first = counts.first else {
            return (.empty, .empty)
        }
        if counts.count >= 2 {
            return (first, counts[1])
        }
        if state.working > 0, let since = state.earliestWorkingSince {
            return (first, .timer(since))
        }
        return (first, .empty)
    }

    /// Minimal island / iOS 27 width-limited cell: the single highest-urgency count, or `.empty` (which draws the avatar).
    public static func minimal(_ state: HCFleetState) -> HCIslandCell {
        countCells(for: state).first ?? .empty
    }

    /// Compact trailing cell taking iOS 27's `isDynamicIslandLimitedInWidth` into account:
    /// - Standard width (`limited == false`): secondary status cell or elapsed timer (`sides(state).right`).
    /// - Width-limited (`limited == true`): leading hides its count to fit the avatar in 24 pt, so trailing
    ///   elevates to `minimal(state)` (the single highest-urgency count — never `.timer`, never dropping `needsYou`).
    public static func compactTrailing(for state: HCFleetState, limited: Bool) -> HCIslandCell {
        limited ? minimal(state) : sides(state).right
    }
}

/// Presentation form for `minimal` and `isDynamicIslandLimitedInWidth` glyphs so numbers never clip.
public enum HCIslandGlyphLook: Equatable, Sendable {
    case pair
    case ring
    case many

    public static func resolve(count: Int, limited: Bool) -> HCIslandGlyphLook {
        if count > 99 { return .many }
        return limited && count > 9 ? .ring : .pair
    }
}

// MARK: - Localized Copy Helpers

public enum HCFleetText {
    public static let many = "99+"
    public static let backgroundTag = "后台"
    public static let staleBanner = "等待同步，打开 App 刷新"

    public static func more(_ count: Int) -> String {
        "+\(max(1, count)) 个"
    }

    public static func countLabel(_ phase: HCFleetPhase, count: Int) -> String {
        switch phase {
        case .needsYou: return "\(count) 需要你"
        case .working: return "\(count) 进行中"
        case .failed: return "\(count) 异常"
        case .done: return "\(count) 已完成"
        case .none: return "全部完成"
        }
    }

    public static func headline(_ state: HCFleetState) -> String {
        switch state.phase {
        case .needsYou: return countLabel(.needsYou, count: state.needsYou)
        case .working: return countLabel(.working, count: state.working)
        case .failed: return countLabel(.failed, count: state.failed)
        case .done: return countLabel(.done, count: state.done)
        case .none: return "全部完成"
        }
    }

    public static func detailLine(_ item: HCFleetItem) -> String {
        let trimmed = item.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if let progress = item.progress {
                return "\(trimmed) · \(progress.done)/\(progress.total)"
            }
            return trimmed
        }
        switch item.kind {
        case .question:
            return "等待你回答"
        case .approval:
            return "等待你批准"
        case .failed:
            return "运行失败，请查看"
        case .done:
            return "已完成"
        case .working:
            if let progress = item.progress {
                return "进度 \(progress.done)/\(progress.total)"
            }
            return "正在执行"
        }
    }
}

// MARK: - Fleet Snapshot Aggregation & Payload Bounds

/// Pure input record consumed by `HCFleetSnapshotBuilder`.
public struct HCFleetSourceItem: Equatable, Sendable {
    public var id: String
    public var kind: HCFleetItemKind
    public var title: String
    public var place: String
    public var detail: String
    public var since: Date?
    public var deepLink: URL
    public var isBackground: Bool
    public var progress: HCFleetProgress?

    public init(
        id: String,
        kind: HCFleetItemKind,
        title: String,
        place: String = "",
        detail: String = "",
        since: Date? = nil,
        deepLink: URL = HCSystemRoute.pending.url,
        isBackground: Bool = false,
        progress: HCFleetProgress? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.place = place
        self.detail = detail
        self.since = since
        self.deepLink = deepLink
        self.isBackground = isBackground
        self.progress = progress
    }
}

public enum HCFleetSnapshotBuilder {
    public static let defaultMaxItems = 4
    /// Hard serialized JSON ceiling with ≥ 1 KB headroom below ActivityKit's 4 KB limit.
    public static let maxEncodedPayloadBytes = 3_072
    public static let maxIDLength = 96
    public static let maxIDUTF8Bytes = 96
    public static let maxTitleLength = 48
    public static let maxTitleUTF8Bytes = 96
    public static let maxPlaceLength = 36
    public static let maxPlaceUTF8Bytes = 64
    public static let maxDetailLength = 64
    public static let maxDetailUTF8Bytes = 128
    public static let maxDeepLinkUTF8Bytes = 256

    /// Deduplicates, sorts, counts, and bounds a snapshot of active/terminal sessions and work items
    /// into a compact `HCFleetState` strictly within `maxEncodedPayloadBytes` (≤ 3 KB, under ActivityKit's 4 KB ceiling).
    public static func build(
        from sources: [HCFleetSourceItem],
        avatarLook: HCFleetAvatarLook = .default,
        maxItems: Int = defaultMaxItems,
        maxPayloadBytes: Int = maxEncodedPayloadBytes
    ) -> HCFleetState {
        guard !sources.isEmpty else {
            return HCFleetState(avatarLook: avatarLook)
        }

        // Safe deduplication keeping the higher-priority (lower sortRank) entry when duplicate IDs appear.
        var dedupedByID: [String: HCFleetSourceItem] = [:]
        for source in sources {
            let cleanID = truncatedUTF8(
                collapsedSingleLine(source.id),
                maxCharacters: maxIDLength,
                maxUTF8Bytes: maxIDUTF8Bytes,
                appendEllipsis: false
            )
            guard !cleanID.isEmpty else { continue }
            var normalized = source
            normalized.id = cleanID
            if let existing = dedupedByID[cleanID] {
                if normalized.kind.sortRank < existing.kind.sortRank {
                    dedupedByID[cleanID] = normalized
                }
            } else {
                dedupedByID[cleanID] = normalized
            }
        }

        let ordered = dedupedByID.values.sorted { lhs, rhs in
            if lhs.kind.sortRank != rhs.kind.sortRank {
                return lhs.kind.sortRank < rhs.kind.sortRank
            }
            switch lhs.kind {
            case .working:
                // Longest-running work surfaces first (matches Persona's Fleet ordering).
                let lTime = lhs.since?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude
                let rTime = rhs.since?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude
                if lTime != rTime { return lTime < rTime }
            case .question, .approval, .failed, .done:
                // Most recent request / completion surfaces first.
                let lTime = lhs.since?.timeIntervalSince1970 ?? 0
                let rTime = rhs.since?.timeIntervalSince1970 ?? 0
                if lTime != rTime { return lTime > rTime }
            }
            return lhs.id < rhs.id
        }

        var needsYou = 0
        var working = 0
        var failed = 0
        var done = 0
        for entry in ordered {
            switch entry.kind {
            case .question, .approval: needsYou += 1
            case .working: working += 1
            case .failed: failed += 1
            case .done: done += 1
            }
        }

        let fallbackLink = HCSystemRoute.pending.url.absoluteString
        let boundedItems: [HCFleetItem] = ordered.prefix(max(0, maxItems)).map { entry in
            let safeTitle = truncatedUTF8(
                collapsedSingleLine(entry.title),
                maxCharacters: maxTitleLength,
                maxUTF8Bytes: maxTitleUTF8Bytes
            )
            let safePlace = truncatedUTF8(
                collapsedSingleLine(entry.place),
                maxCharacters: maxPlaceLength,
                maxUTF8Bytes: maxPlaceUTF8Bytes
            )
            let safeDetail = truncatedUTF8(
                collapsedSingleLine(entry.detail),
                maxCharacters: maxDetailLength,
                maxUTF8Bytes: maxDetailUTF8Bytes
            )
            let rawLink = entry.deepLink.absoluteString
            let safeLink = rawLink.utf8.count <= maxDeepLinkUTF8Bytes ? rawLink : fallbackLink
            return HCFleetItem(
                id: entry.id,
                kind: entry.kind,
                title: safeTitle.isEmpty ? "会话" : safeTitle,
                place: safePlace,
                detail: safeDetail,
                since: entry.since?.timeIntervalSince1970,
                deepLink: safeLink,
                isBackground: entry.isBackground,
                progress: entry.progress
            )
        }

        let candidate = HCFleetState(
            needsYou: needsYou,
            working: working,
            failed: failed,
            done: done,
            items: boundedItems,
            avatarLook: avatarLook
        )
        return enforcePayloadBudget(candidate, maxBytes: max(512, maxPayloadBytes))
    }

    /// Enforces a hard JSON UTF-8 byte ceiling by progressively trimming lower-priority fields
    /// (`detail` -> `place` -> `title`/`deepLink`/`id` -> trailing items) while preserving exact fleet counts.
    public static func enforcePayloadBudget(
        _ state: HCFleetState,
        maxBytes: Int = maxEncodedPayloadBytes
    ) -> HCFleetState {
        let encoder = JSONEncoder()
        func fits(_ candidate: HCFleetState) -> Bool {
            guard let data = try? encoder.encode(candidate) else { return false }
            return data.count <= maxBytes
        }

        if fits(state) { return state }

        let fallbackLink = HCSystemRoute.pending.url.absoluteString
        var current = state

        // Stage 1: Drop detail text first.
        current.items = current.items.map { item in
            var copy = item
            copy.detail = ""
            return copy
        }
        if fits(current) { return current }

        // Stage 2: Drop workspace subtitle (`place`).
        current.items = current.items.map { item in
            var copy = item
            copy.place = ""
            return copy
        }
        if fits(current) { return current }

        // Stage 3: Progressively shrink titles and collapse oversized deep links.
        for titleByteLimit in [48, 24, 12] {
            current.items = current.items.map { item in
                var copy = item
                let shrunk = truncatedUTF8(copy.title, maxCharacters: maxTitleLength, maxUTF8Bytes: titleByteLimit)
                copy.title = shrunk.isEmpty ? "会话" : shrunk
                if copy.deepLink.utf8.count > fallbackLink.utf8.count {
                    copy.deepLink = fallbackLink
                }
                return copy
            }
            if fits(current) { return current }
        }

        // Stage 4: Shorten item IDs while guaranteeing uniqueness for SwiftUI `ForEach(items)`.
        current.items = current.items.enumerated().map { idx, item in
            var copy = item
            let shrunkID = truncatedUTF8(copy.id, maxCharacters: 12, maxUTF8Bytes: 12, appendEllipsis: false)
            copy.id = shrunkID.isEmpty ? "i\(idx)" : "\(idx):\(shrunkID)"
            return copy
        }
        if fits(current) { return current }

        // Stage 5: Drop lowest-priority trailing items until within budget (fleet counts remain exact).
        while !current.items.isEmpty && !fits(current) {
            current.items.removeLast()
        }
        return current
    }

    public static func collapsedSingleLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func truncated(_ text: String, maxLength: Int) -> String {
        guard maxLength > 0 else { return "" }
        guard text.count > maxLength else { return text }
        if maxLength == 1 { return String(text.prefix(1)) }
        return String(text.prefix(maxLength - 1)) + "…"
    }

    /// Grapheme-cluster-safe truncation enforcing both character and UTF-8 byte ceilings.
    public static func truncatedUTF8(
        _ text: String,
        maxCharacters: Int,
        maxUTF8Bytes: Int,
        appendEllipsis: Bool = true
    ) -> String {
        guard maxCharacters > 0, maxUTF8Bytes > 0 else { return "" }
        if text.count <= maxCharacters && text.utf8.count <= maxUTF8Bytes {
            return text
        }

        let ellipsis = "…"
        let ellipsisBytes = ellipsis.utf8.count // 3 UTF-8 bytes
        let useEllipsis = appendEllipsis && maxCharacters > 1 && maxUTF8Bytes > ellipsisBytes
        let charBudget = useEllipsis ? (maxCharacters - 1) : maxCharacters
        let byteBudget = useEllipsis ? (maxUTF8Bytes - ellipsisBytes) : maxUTF8Bytes

        var result = ""
        var usedChars = 0
        var usedBytes = 0
        for ch in text {
            let chBytes = ch.utf8.count
            if usedChars + 1 > charBudget || usedBytes + chBytes > byteBudget {
                break
            }
            result.append(ch)
            usedChars += 1
            usedBytes += chBytes
        }

        if useEllipsis {
            result.append(ellipsis)
        }
        return result
    }
}

// MARK: - Pure Fleet Live Activity Lifecycle Planner

public enum HCFleetActivityLifecycleState: String, Equatable, Sendable {
    case active
    case stale
    case pending
    case ended
    case dismissed

    /// Only `.active`, `.stale`, and `.pending` activities represent live islands that accept updates or ending.
    /// Ended/dismissed activities remain visible in ActivityKit's `.activities` array during retention windows
    /// and must never block starting a new activity or be re-ended on heartbeats.
    public var isLive: Bool {
        switch self {
        case .active, .stale, .pending:
            return true
        case .ended, .dismissed:
            return false
        }
    }
}

public struct HCFleetExistingActivity: Equatable, Sendable {
    public let id: String
    public let identity: String
    public let lifecycleState: HCFleetActivityLifecycleState

    public init(id: String, identity: String, lifecycleState: HCFleetActivityLifecycleState) {
        self.id = id
        self.identity = identity
        self.lifecycleState = lifecycleState
    }
}

public enum HCFleetLifecycleAction: Equatable, Sendable {
    case noop
    case start(state: HCFleetState)
    case update(state: HCFleetState)
    case endGracefully(finalState: HCFleetState, dismissAfterSeconds: TimeInterval)
    case endImmediately(finalState: HCFleetState)
}

public struct HCFleetReconcilePlan: Equatable, Sendable {
    public let primaryActivityID: String?
    public let duplicateLiveActivityIDs: [String]
    public let action: HCFleetLifecycleAction
    public let shouldStartAfterImmediateEnd: Bool

    public init(
        primaryActivityID: String?,
        duplicateLiveActivityIDs: [String],
        action: HCFleetLifecycleAction,
        shouldStartAfterImmediateEnd: Bool
    ) {
        self.primaryActivityID = primaryActivityID
        self.duplicateLiveActivityIDs = duplicateLiveActivityIDs
        self.action = action
        self.shouldStartAfterImmediateEnd = shouldStartAfterImmediateEnd
    }
}

public enum HCFleetLifecyclePlanner {
    public static let heartbeatIntervalSeconds: TimeInterval = 30
    public static let staleIntervalSeconds: TimeInterval = 90
    public static let terminalRetentionSeconds: TimeInterval = 180
    public static let startFailureCooldownSeconds: TimeInterval = 60

    /// Pure deterministic transition rule for the single unified Fleet Live Activity.
    public static func plan(
        enabled: Bool,
        allowStart: Bool,
        areActivitiesAuthorized: Bool,
        sameIdentity: Bool,
        hasExistingActivity: Bool,
        isTemporarilyDisconnected: Bool = false,
        state: HCFleetState,
        lastPublishedState: HCFleetState?,
        secondsSinceLastRefresh: TimeInterval
    ) -> HCFleetLifecycleAction {
        if !enabled {
            return hasExistingActivity
                ? .endImmediately(finalState: HCFleetState(avatarLook: state.avatarLook))
                : .noop
        }

        if hasExistingActivity && !sameIdentity {
            return .endImmediately(finalState: HCFleetState(avatarLook: state.avatarLook))
        }

        // Preserve existing Live Activity across transient reconnect/re-auth windows so ActivityKit
        // transitions to `.stale` ("待同步") instead of falsely showing "全部完成".
        if isTemporarilyDisconnected {
            return .noop
        }

        if state.hasActiveActivity {
            if hasExistingActivity {
                if lastPublishedState != state || secondsSinceLastRefresh >= heartbeatIntervalSeconds {
                    return .update(state: state)
                }
                return .noop
            }
            if allowStart && areActivitiesAuthorized {
                return .start(state: state)
            }
            return .noop
        }

        // No active running/needs-you work remains.
        if hasExistingActivity {
            return .endGracefully(
                finalState: state,
                dismissAfterSeconds: terminalRetentionSeconds
            )
        }
        return .noop
    }

    /// Full pure reconciliation plan covering live-state filtering (ignoring `.ended`/`.dismissed`),
    /// primary selection, duplicate live cleanup, transient-disconnect preservation, and post-identity-switch restart.
    public static func planReconcile(
        existing: [HCFleetExistingActivity],
        identity: String,
        enabled: Bool,
        allowStart: Bool,
        areActivitiesAuthorized: Bool,
        isTemporarilyDisconnected: Bool = false,
        state: HCFleetState,
        lastPublishedActivityID: String?,
        lastPublishedState: HCFleetState?,
        secondsSinceLastRefresh: TimeInterval
    ) -> HCFleetReconcilePlan {
        let live = existing.filter { $0.lifecycleState.isLive }
        let primary = live.first { $0.identity == identity } ?? live.first
        let duplicateLiveIDs = live.filter { $0.id != primary?.id }.map(\.id)

        let sameIdentity = primary?.identity == identity
        let isSameCachedPrimary = primary != nil && primary?.id == lastPublishedActivityID
        let cachedPublished = isSameCachedPrimary ? lastPublishedState : nil
        let effectiveSeconds = isSameCachedPrimary ? secondsSinceLastRefresh : .greatestFiniteMagnitude

        let action = plan(
            enabled: enabled,
            allowStart: allowStart,
            areActivitiesAuthorized: areActivitiesAuthorized,
            sameIdentity: sameIdentity,
            hasExistingActivity: primary != nil,
            isTemporarilyDisconnected: isTemporarilyDisconnected,
            state: state,
            lastPublishedState: cachedPublished,
            secondsSinceLastRefresh: effectiveSeconds
        )

        let shouldRestart: Bool
        if case .endImmediately = action {
            shouldRestart = !sameIdentity
                && !isTemporarilyDisconnected
                && enabled
                && allowStart
                && areActivitiesAuthorized
                && state.hasActiveActivity
        } else {
            shouldRestart = false
        }

        return HCFleetReconcilePlan(
            primaryActivityID: primary?.id,
            duplicateLiveActivityIDs: duplicateLiveIDs,
            action: action,
            shouldStartAfterImmediateEnd: shouldRestart
        )
    }

    /// Rate-limits silent `Activity.request` retry attempts for the same login identity within the cooldown window.
    public static func shouldAttemptStartAfterFailure(
        lastFailureIdentity: String?,
        lastFailureAt: Date?,
        identity: String,
        now: Date,
        cooldownSeconds: TimeInterval = startFailureCooldownSeconds
    ) -> Bool {
        guard lastFailureIdentity == identity, let lastFailureAt else { return true }
        return now.timeIntervalSince(lastFailureAt) >= cooldownSeconds
    }

    /// Surfaces a start-failure toast at most once per login identity; subsequent cooldown retries fail silently
    /// until a start succeeds or the user switches identity.
    public static func shouldNotifyStartFailure(
        notifiedIdentities: Set<String>,
        identity: String
    ) -> Bool {
        !notifiedIdentities.contains(identity)
    }
}
