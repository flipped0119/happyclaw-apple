import Foundation
import HappyClawKit

/// One row of the collection-view chat list. Message rows are keyed by message id; the chrome
/// around them (placeholders, pagination, the live turn, the error banner) has fixed ids.
enum ChatCollectionItemID: Hashable, Sendable {
    case loading
    case emptyState
    case loadOlder
    case message(String)
    case liveNotice
    case liveTurn
    case errorBanner

    var messageId: String? {
        if case let .message(id) = self { id } else { nil }
    }
}

/// What a configured cell shows. A visible cell whose content changed is reconfigured
/// (`reconfigureItems`); the live turn reads the reducer itself and never needs it.
enum ChatCollectionRowContent: Equatable {
    case loading
    case emptyState(ChatEmptySurface, workspaceKey: String?)
    case loadOlder(isLoading: Bool)
    case message(ChatMessage, ChatMessageRowState)
    case liveNotice
    case liveTurn
    case errorBanner(String)
}

/// What the list shows, mirroring the branches of the SwiftUI `LazyVStack`.
struct ChatCollectionLayoutInput: Equatable {
    var isLoadingPlaceholder: Bool
    var messageIds: [String]
    var showsLiveTurn: Bool
    var hasOlderMessages: Bool
    /// The live turn is running but the socket dropped ("实时输出已中断").
    var showsLiveNotice: Bool
    var chatError: String?

    /// Ordered, de-duplicated item ids. Diffable data sources throw on a duplicate identifier,
    /// so a message id that appears twice keeps its first position.
    func itemIDs() -> [ChatCollectionItemID] {
        if isLoadingPlaceholder, !showsLiveTurn { return [.loading] }
        let isEmpty = messageIds.isEmpty && !showsLiveTurn
        var ids: [ChatCollectionItemID] = []
        if isEmpty {
            ids.append(.emptyState)
        } else {
            if hasOlderMessages { ids.append(.loadOlder) }
            var seen = Set<String>()
            ids.reserveCapacity(messageIds.count + 4)
            for id in messageIds where seen.insert(id).inserted {
                ids.append(.message(id))
            }
            if showsLiveTurn {
                if showsLiveNotice { ids.append(.liveNotice) }
                ids.append(.liveTurn)
            }
        }
        if chatError != nil, !isEmpty { ids.append(.errorBanner) }
        return ids
    }
}

/// How to bring the collection view from the ids it shows to the ids it should show.
enum ChatCollectionDiff {
    struct Plan: Equatable {
        /// Apply a new snapshot (ids inserted, removed or moved).
        var applySnapshot: Bool
        /// Visible items whose content changed and must be reconfigured in place.
        var reconfigure: [ChatCollectionItemID]
    }

    /// `configured` holds the content each currently displayed cell was configured with;
    /// `current` resolves an id's content now (`nil` once it left the list). Only displayed
    /// cells are checked: cells scrolled in later are configured fresh by the data source.
    static func plan(
        old: [ChatCollectionItemID],
        new: [ChatCollectionItemID],
        configured: [ChatCollectionItemID: ChatCollectionRowContent],
        current: (ChatCollectionItemID) -> ChatCollectionRowContent?
    ) -> Plan {
        let applySnapshot = old != new
        let present = applySnapshot ? Set(new) : []
        var reconfigure: [ChatCollectionItemID] = []
        for id in new where configured[id] != nil {
            if applySnapshot, !present.contains(id) { continue }
            guard let now = current(id), now != configured[id] else { continue }
            reconfigure.append(id)
        }
        return Plan(applySnapshot: applySnapshot, reconfigure: reconfigure)
    }
}

/// Hosted rows built while accessibility was off never publish their accessibility content,
/// even after it turns on (a UI test attaching, VoiceOver started mid-session). A change of the
/// accessibility state starts a new hosting generation; cells of an older one rebuild their
/// hosting view instead of updating it.
enum ChatCollectionHostGeneration {
    static func advance(_ generation: Int, accessibilityWas: Bool?, accessibilityIs: Bool) -> (generation: Int, rebuild: Bool) {
        guard let accessibilityWas, accessibilityWas != accessibilityIs else { return (generation, false) }
        return (generation &+ 1, true)
    }
}
