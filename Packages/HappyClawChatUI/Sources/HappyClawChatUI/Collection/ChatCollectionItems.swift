import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit

/// One row of the collection-view chat list. Message rows are keyed by message id; the chrome
/// around them (placeholders, pagination, the live turn, the error banner) has fixed ids.
public enum ChatCollectionItemID: Hashable, Sendable {
    case loading
    case emptyState
    case loadOlder
    case message(String)
    /// Part `index` (1…) of a long answer cut into rows (`HCAnswerParts`); part 0 is `.message`.
    case messagePart(String, Int)
    case liveNotice
    case liveTurn
    case errorBanner

    /// The message a row shows, for whole messages and the head of a split one.
    public var messageId: String? {
        if case let .message(id) = self { id } else { nil }
    }

    /// The message a row belongs to: a whole message, the head or any later part of a split one.
    public var owningMessageId: String? {
        switch self {
        case let .message(id), let .messagePart(id, _): id
        default: nil
        }
    }

    /// The row for part `part` of message `id` (0 is the head, `.message`).
    public static func row(ofMessage id: String, part: Int) -> ChatCollectionItemID {
        part > 0 ? .messagePart(id, part) : .message(id)
    }

    /// Lossless string identifier used by `HCResizeAnchor.Target.row(id:offsetFromTop:)`.
    public var resizeAnchorKey: String {
        switch self {
        case .loading: return "s:loading"
        case .emptyState: return "s:empty"
        case .loadOlder: return "s:loadOlder"
        case let .message(id): return "m:\(id)"
        case let .messagePart(id, part): return "p:\(part):\(id)"
        case .liveNotice: return "s:liveNotice"
        case .liveTurn: return "s:liveTurn"
        case .errorBanner: return "s:errorBanner"
        }
    }

    public init?(resizeAnchorKey: String) {
        if resizeAnchorKey.hasPrefix("m:") {
            self = .message(String(resizeAnchorKey.dropFirst(2)))
        } else if resizeAnchorKey.hasPrefix("p:") {
            let body = resizeAnchorKey.dropFirst(2)
            guard let colon = body.firstIndex(of: ":"),
                  let part = Int(body[..<colon]) else { return nil }
            self = .messagePart(String(body[body.index(after: colon)...]), part)
        } else {
            switch resizeAnchorKey {
            case "s:loading": self = .loading
            case "s:empty": self = .emptyState
            case "s:loadOlder": self = .loadOlder
            case "s:liveNotice": self = .liveNotice
            case "s:liveTurn": self = .liveTurn
            case "s:errorBanner": self = .errorBanner
            default: return nil
            }
        }
    }
}

/// A split reply is several rows but one message to the scroll engine: its tracked frame is the
/// union of its rows, so a reader who sees only a later part still sees the message.
public enum ChatCollectionMessageFrames {
    /// One frame per message, in order of first appearance: the union of its rows in `rows`.
    public static func union(_ rows: [(id: ChatCollectionItemID, frame: CGRect)]) -> [(id: String, frame: CGRect)] {
        var order: [String] = []
        var frames: [String: CGRect] = [:]
        for row in rows {
            guard let id = row.id.owningMessageId else { continue }
            if let existing = frames[id] {
                frames[id] = existing.union(row.frame)
            } else {
                order.append(id)
                frames[id] = row.frame
            }
        }
        return order.compactMap { id in frames[id].map { (id, $0) } }
    }

    /// The later parts (index ≥ 1) each split message shows, in order; whole messages are left
    /// out. Indices skip the chunks of a collapsed code block.
    public static func rowParts(_ ids: [ChatCollectionItemID]) -> [String: [Int]] {
        var parts: [String: [Int]] = [:]
        for case let .messagePart(id, index) in ids { parts[id, default: []].append(index) }
        return parts
    }

    /// The layout frame of a message drawn as its head and the part rows `parts`: the union of
    /// them, so `.bottom` lands on the end of its last part and `.top` on the start of its head.
    public static func frame(ofMessage id: String, parts: [Int], frameOfRow: (ChatCollectionItemID) -> CGRect?) -> CGRect? {
        var result = frameOfRow(.message(id))
        for part in parts where part > 0 {
            guard let frame = frameOfRow(.messagePart(id, part)) else { continue }
            result = result.map { $0.union(frame) } ?? frame
        }
        return result
    }
}

/// What a configured cell shows. A visible cell whose content changed is reconfigured
/// (`reconfigureItems`); the live turn reads the reducer itself and never needs it.
public enum ChatCollectionRowContent: Equatable {
    case loading
    case emptyState(ChatEmptySurface, workspaceKey: String?)
    case loadOlder(isLoading: Bool)
    case message(ChatMessage, ChatMessageRowState, rowKey: String? = nil)
    /// One part of a long answer drawn as several rows.
    case messagePart(ChatMessage, ChatMessageRowState, ChatMessageTextPart, rowKey: String? = nil)
    case liveNotice
    case liveTurn
    case errorBanner(String)
}

/// What the list shows, mirroring the branches of the SwiftUI `LazyVStack`.
public struct ChatCollectionLayoutInput: Equatable {
    public var isLoadingPlaceholder: Bool
    public var messageIds: [String]
    /// Messages drawn as several rows, and the parts each shows (the head, 0, included).
    public var partIndices: [String: [Int]] = [:]
    public var showsLiveTurn: Bool
    public var hasOlderMessages: Bool
    /// The live turn is running but the socket dropped ("实时输出已中断").
    public var showsLiveNotice: Bool
    public var chatError: String?

    public init(
        isLoadingPlaceholder: Bool,
        messageIds: [String],
        partIndices: [String: [Int]] = [:],
        showsLiveTurn: Bool,
        hasOlderMessages: Bool,
        showsLiveNotice: Bool,
        chatError: String?
    ) {
        self.isLoadingPlaceholder = isLoadingPlaceholder
        self.messageIds = messageIds
        self.partIndices = partIndices
        self.showsLiveTurn = showsLiveTurn
        self.hasOlderMessages = hasOlderMessages
        self.showsLiveNotice = showsLiveNotice
        self.chatError = chatError
    }

    /// The message body used for splitting, search, and rendering: strips redundant image
    /// placeholders once on the full Markdown while code fences are intact.
    public static func displayContent(for message: ChatMessage) -> String {
        HCMessageImagePlaceholderStripper.displayContent(for: message)
    }

    /// The split parts for a single long settled reply, or `[]` when the message stays one row.
    public static func parts(for message: ChatMessage) -> [HCAnswerPart] {
        guard message.isFromMe, !message.isSystemMessage,
              message.content.utf8.count >= HCAnswerParts.minimumBytes else { return [] }
        let content = displayContent(for: message)
        guard content.utf8.count >= HCAnswerParts.minimumBytes else { return [] }
        let texts = HCAnswerParts.cached(id: message.id, content: content)
        return texts.count > 1 ? texts : []
    }

    /// Long settled replies drawn as several rows (`HCAnswerParts`): only the parts near the
    /// screen are laid out, instead of the whole document in one self-sizing pass.
    public static func answerParts(in timeline: some Collection<ChatMessage>) -> [String: [HCAnswerPart]] {
        var result: [String: [HCAnswerPart]] = [:]
        for message in timeline {
            let texts = parts(for: message)
            if !texts.isEmpty { result[message.id] = texts }
        }
        return result
    }

    /// Whether `message` may be drawn as several rows (it still stays one when nothing can be cut).
    public static func splitsIntoParts(_ message: ChatMessage) -> Bool {
        guard message.isFromMe, !message.isSystemMessage,
              message.content.utf8.count >= HCAnswerParts.minimumBytes else { return false }
        return displayContent(for: message).utf8.count >= HCAnswerParts.minimumBytes
    }

    /// The row part of `message` that holds the first match of the in-chat search `query`.
    public static func searchHitPart(in message: ChatMessage, query: String) -> Int {
        guard message.isFromMe, !message.isSystemMessage,
              message.content.utf8.count >= HCAnswerParts.minimumBytes else { return 0 }
        let content = displayContent(for: message)
        guard content.utf8.count >= HCAnswerParts.minimumBytes else { return 0 }
        return HCAnswerParts.partIndex(ofMatch: query, in: content)
    }

    /// Ordered, de-duplicated item ids. Diffable data sources throw on a duplicate identifier,
    /// so a message id that appears twice keeps its first position.
    public func itemIDs() -> [ChatCollectionItemID] {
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
                for index in partIndices[id] ?? [] where index > 0 { ids.append(.messagePart(id, index)) }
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
public enum ChatCollectionDiff {
    public struct Plan: Equatable {
        /// Apply a new snapshot (ids inserted, removed or moved).
        public var applySnapshot: Bool
        /// Visible items whose content changed and must be reconfigured in place.
        public var reconfigure: [ChatCollectionItemID]
    }

    /// `configured` holds the content each currently displayed cell was configured with;
    /// `current` resolves an id's content now (`nil` once it left the list). Only displayed
    /// cells are checked: cells scrolled in later are configured fresh by the data source.
    public static func plan(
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
public enum ChatCollectionHostGeneration {
    public static func advance(_ generation: Int, accessibilityWas: Bool?, accessibilityIs: Bool) -> (generation: Int, rebuild: Bool) {
        guard let accessibilityWas, accessibilityWas != accessibilityIs else { return (generation, false) }
        return (generation &+ 1, true)
    }
}

/// The part of the timeline the collection list lays out: the render window's tail
/// (`ChatRenderWindow`), not the whole local history. Opening a 1,500-message session built a
/// row model, split long answers and diffed a snapshot for every message on the main thread,
/// although only the newest screenful is drawn (TestFlight build 229 freezes); older messages
/// are released a page at a time as the reader reaches the top.
public struct ChatCollectionTimelineWindow<Message: Identifiable> where Message.ID == String {
    public let rendered: ArraySlice<Message>
    /// Local messages above the window, released without a network round trip.
    public let hiddenCount: Int

    public init(timeline: [Message], window: ChatRenderWindow, sessionKey: String?, including targetId: String?) {
        hiddenCount = window.hiddenCount(timeline, sessionKey: sessionKey, including: targetId)
        rendered = timeline[hiddenCount...]
    }

    /// The "load older" row shows while anything is above the window: local or on the server.
    public func hasOlderRows(serverHasMore: Bool) -> Bool { hiddenCount > 0 || serverHasMore }
}
