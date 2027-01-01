import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit

/// One row of the table chat list, identified by a stable id (the message id for messages).
///
/// The payload is what the row shows from outside its own observation: a changed payload reloads
/// that row and nothing else. The live turn reads the reducer inside its own hosting view, so a
/// streaming reply never changes its payload; only its height changes.
public struct ChatTableRow: Equatable, Identifiable {
    public enum Kind: Equatable {
        case topSpacer
        /// Carries what its auto-pagination checks: a cell that shows an equal row is not
        /// rebuilt (`ChatTableCellView.show`), so the row must change when a page lands or its
        /// `onAppear` would keep the first page's oldest id and never load the next one.
        case loadOlder(isLoading: Bool, oldestId: String?, renderedStartIndex: Int)
        case message(ChatMessage, ChatMessageRowState)
        /// One row of a long settled answer cut into parts (`HCAnswerParts`) so Mac table cells
        /// measure per part/code chunk instead of synchronously measuring a whole giant reply.
        case messagePart(ChatMessage, ChatMessageRowState, ChatMessageTextPart, rowKey: String?, spacingBelow: CGFloat)
        case connectionWarning
        case liveTurn
        case error(String)
        case bottomSpacer
    }

    public let id: String
    public let kind: Kind

    public init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }

    public static let topSpacerId = "chat-table-top"
    public static let loadOlderId = "chat-table-load-older"
    public static let connectionWarningId = "chat-table-connection-warning"
    public static let liveTurnId = "streaming-turn"
    public static let errorId = "chat-table-error"
    /// Same id as the SwiftUI list's bottom anchor.
    public static let bottomSpacerId = "chat-bottom-anchor"

    /// The `LazyVStack` lays rows out with 16 pt spacing after 10 pt top padding, and ends with a
    /// 28 pt bottom anchor. The table has no inter-cell spacing: each content row carries its gap.
    public static let rowSpacing: CGFloat = 16
    /// Gap between adjacent parts of the same split message (non-continuing code chunks).
    public static let splitPartSpacing: CGFloat = 10
    public static let topPadding: CGFloat = 10
    public static let bottomAnchorHeight: CGFloat = 28

    /// Stable row id for part `partIndex` of a split message whose head row key is `rowKey`.
    public static func partRowId(rowKey: String, partIndex: Int) -> String {
        partIndex > 0 ? "\(rowKey)#part-\(partIndex)" : rowKey
    }

    public var messageId: String? {
        switch kind {
        case let .message(message, _), let .messagePart(message, _, _, _, _):
            return message.id
        default:
            return nil
        }
    }

    /// True when no message row in `old` survives in `new` (first fill or session switch).
    public static func isFreshRowSet(old: [ChatTableRow], new: [ChatTableRow]) -> Bool {
        let shown = Set(old.lazy.compactMap(\.messageId))
        guard !shown.isEmpty else { return true }
        return !new.contains { $0.messageId.map(shown.contains) ?? false }
    }

    /// Spacers have a known height and are never measured.
    public var fixedHeight: CGFloat? {
        switch kind {
        case .topSpacer: return Self.topPadding
        case .bottomSpacer: return Self.bottomAnchorHeight
        default: return nil
        }
    }

    /// Gap the row keeps below its content (`LazyVStack` spacing, or tight gap between split parts).
    public var spacingBelow: CGFloat {
        switch kind {
        case let .messagePart(_, _, _, _, spacing):
            return spacing
        default:
            return fixedHeight == nil ? Self.rowSpacing : 0
        }
    }

    /// Measured offscreen with a separate hosting controller. The load-older row triggers
    /// pagination from `onAppear`, so only its on-screen cell ever measures it.
    public var isMeasurableOffscreen: Bool {
        switch kind {
        case .loadOlder, .topSpacer, .bottomSpacer: return false
        default: return true
        }
    }

    /// A row the viewport may be anchored to when rows above it change.
    public var isAnchorCandidate: Bool {
        switch kind {
        case .topSpacer, .loadOlder: return false
        default: return true
        }
    }

    /// The rows of a non-empty conversation, in the order the `LazyVStack` lays them out.
    /// Duplicate message ids keep their first occurrence: the table needs unique row ids.
    /// `renderedStartIndex` is where `messages` starts in the session's local timeline.
    /// When `splitLongAnswers` is true, long settled assistant replies are split into per-part
    /// rows via `HCAnswerParts` + `ChatCollectionCodeFold.visibleParts`.
    public static func timeline<Messages: Sequence>(
        messages: Messages,
        renderedStartIndex: Int = 0,
        rowKeyOf: ((ChatMessage) -> String)? = nil,
        state: (ChatMessage) -> ChatMessageRowState,
        showsLoadOlder: Bool,
        isLoadingOlder: Bool,
        showsConnectionWarning: Bool,
        showsLiveTurn: Bool,
        error: String?,
        splitLongAnswers: Bool = false,
        isCodeExpanded: ((_ rowKey: String, _ partKey: String, _ fingerprint: () -> Int?) -> Bool)? = nil
    ) -> [ChatTableRow] where Messages.Element == ChatMessage {
        var rows = [ChatTableRow(id: topSpacerId, kind: .topSpacer)]
        if showsLoadOlder {
            let oldestId = messages.first(where: { _ in true })?.id
            rows.append(ChatTableRow(id: loadOlderId, kind: .loadOlder(
                isLoading: isLoadingOlder, oldestId: oldestId, renderedStartIndex: renderedStartIndex
            )))
        }
        let reservedIds: Set<String> = [topSpacerId, loadOlderId, connectionWarningId, liveTurnId, errorId, bottomSpacerId]
        var seenMessageIds = reservedIds
        var uniqueMessages: [ChatMessage] = []
        for message in messages where seenMessageIds.insert(message.id).inserted {
            uniqueMessages.append(message)
        }
        var seenRowKeys = reservedIds
        func appendMessageRows(message: ChatMessage, baseKey: String) {
            var rowKey = baseKey
            if !seenRowKeys.insert(rowKey).inserted {
                rowKey = message.id
                guard seenRowKeys.insert(rowKey).inserted else { return }
            }
            let rowState = state(message)
            if splitLongAnswers {
                let parts = ChatCollectionLayoutInput.parts(for: message)
                if parts.count > 1 {
                    let visible = ChatCollectionCodeFold.visibleParts(parts) { partKey, fingerprint in
                        isCodeExpanded?(rowKey, partKey, fingerprint) ?? false
                    }
                    let explicitKey = rowKey == message.sendKey ? nil : rowKey
                    let lastVisible = visible.last
                    for (position, partIndex) in visible.enumerated() where parts.indices.contains(partIndex) {
                        let part = ChatMessageTextPart(index: partIndex, parts: parts, lastVisible: lastVisible)
                        let spacing: CGFloat
                        if position + 1 < visible.count {
                            let nextIndex = visible[position + 1]
                            if parts.indices.contains(nextIndex),
                               let nextCode = parts[nextIndex].code,
                               !nextCode.isFirst {
                                spacing = 0
                            } else {
                                spacing = Self.splitPartSpacing
                            }
                        } else {
                            spacing = Self.rowSpacing
                        }
                        var id = Self.partRowId(rowKey: rowKey, partIndex: partIndex)
                        if partIndex > 0, !seenRowKeys.insert(id).inserted {
                            var suffix = 2
                            while !seenRowKeys.insert("\(id)#\(suffix)").inserted {
                                suffix += 1
                            }
                            id = "\(id)#\(suffix)"
                        }
                        rows.append(ChatTableRow(
                            id: id,
                            kind: .messagePart(message, rowState, part, rowKey: explicitKey, spacingBelow: spacing)
                        ))
                    }
                    return
                }
            }
            rows.append(ChatTableRow(id: rowKey, kind: .message(message, rowState)))
        }
        if let rowKeyOf {
            for message in uniqueMessages {
                appendMessageRows(message: message, baseKey: rowKeyOf(message))
            }
        } else {
            for keyed in ChatRowKeys.keyed(uniqueMessages) {
                appendMessageRows(message: keyed.message, baseKey: keyed.id)
            }
        }
        if showsLiveTurn {
            if showsConnectionWarning { rows.append(ChatTableRow(id: connectionWarningId, kind: .connectionWarning)) }
            rows.append(ChatTableRow(id: liveTurnId, kind: .liveTurn))
        }
        if let error { rows.append(ChatTableRow(id: errorId, kind: .error(error))) }
        rows.append(ChatTableRow(id: bottomSpacerId, kind: .bottomSpacer))
        return rows
    }
}

/// The table operations that turn one row list into the next: delete and insert by id, and
/// reload only the rows whose payload changed.
public struct ChatTableUpdate: Equatable {
    /// Indexes in the old rows.
    public var removed = IndexSet()
    /// Indexes in the new rows.
    public var inserted = IndexSet()
    /// Indexes in the new rows of rows kept with a changed payload.
    public var reloaded = IndexSet()
    /// Too many changes to apply row by row (or no old rows): reload the table.
    public var requiresFullReload = false

    public var isEmpty: Bool { removed.isEmpty && inserted.isEmpty && reloaded.isEmpty && !requiresFullReload }

    /// Row-by-row changes beyond this count (and beyond the new row count) reload the table.
    public static let fullReloadThreshold = 80

    public static func between(_ old: [ChatTableRow], _ new: [ChatTableRow]) -> ChatTableUpdate {
        if old == new { return ChatTableUpdate() }
        if old.isEmpty || new.isEmpty { return ChatTableUpdate(requiresFullReload: true) }
        var update = ChatTableUpdate()
        let difference = new.map(\.id).difference(from: old.map(\.id))
        for change in difference {
            switch change {
            case let .remove(offset, _, _): update.removed.insert(offset)
            case let .insert(offset, _, _): update.inserted.insert(offset)
            }
        }
        let oldById = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, row) in new.enumerated() where !update.inserted.contains(index) {
            if let previous = oldById[row.id], previous.kind != row.kind { update.reloaded.insert(index) }
        }
        let changes = update.removed.count + update.inserted.count
        if changes > max(fullReloadThreshold, new.count) { return ChatTableUpdate(requiresFullReload: true) }
        return update
    }
}
