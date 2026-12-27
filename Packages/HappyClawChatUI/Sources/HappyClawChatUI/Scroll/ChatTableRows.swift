import CoreGraphics
import Foundation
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
    public static let topPadding: CGFloat = 10
    public static let bottomAnchorHeight: CGFloat = 28

    public var messageId: String? {
        if case let .message(message, _) = kind { return message.id }
        return nil
    }

    /// Spacers have a known height and are never measured.
    public var fixedHeight: CGFloat? {
        switch kind {
        case .topSpacer: return Self.topPadding
        case .bottomSpacer: return Self.bottomAnchorHeight
        default: return nil
        }
    }

    /// Gap the row keeps below its content (`LazyVStack` spacing).
    public var spacingBelow: CGFloat { fixedHeight == nil ? Self.rowSpacing : 0 }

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
    public static func timeline<Messages: Sequence>(
        messages: Messages,
        renderedStartIndex: Int = 0,
        rowKeyOf: ((ChatMessage) -> String)? = nil,
        state: (ChatMessage) -> ChatMessageRowState,
        showsLoadOlder: Bool,
        isLoadingOlder: Bool,
        showsConnectionWarning: Bool,
        showsLiveTurn: Bool,
        error: String?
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
        if let rowKeyOf {
            for message in uniqueMessages {
                var rowKey = rowKeyOf(message)
                if !seenRowKeys.insert(rowKey).inserted {
                    rowKey = message.id
                    guard seenRowKeys.insert(rowKey).inserted else { continue }
                }
                rows.append(ChatTableRow(id: rowKey, kind: .message(message, state(message))))
            }
        } else {
            for keyed in ChatRowKeys.keyed(uniqueMessages) {
                var rowKey = keyed.id
                if !seenRowKeys.insert(rowKey).inserted {
                    rowKey = keyed.message.id
                    guard seenRowKeys.insert(rowKey).inserted else { continue }
                }
                rows.append(ChatTableRow(id: rowKey, kind: .message(keyed.message, state(keyed.message))))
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
