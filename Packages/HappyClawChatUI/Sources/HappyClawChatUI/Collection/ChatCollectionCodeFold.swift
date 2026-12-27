import CoreGraphics
import Foundation
import HappyClawCore

/// A huge code block in the collection list folds and unfolds by row: collapsed, a reply shows
/// only the block's first chunk (cut to `HCCodeFold.collapsedLines`); expanded, every chunk row.
/// The fold state lives in `ChatRowUIStateStore` (keyed by message id and block), so a recycled
/// row comes back folded the way the reader left it.
public enum ChatCollectionCodeFold {
    /// The parts of a split reply the list shows, given the fold state of its blocks.
    /// `isExpanded` gets a block's part key and, to call only when it needs it, the block's
    /// `HCCodeFold.fingerprint` (from its first chunk).
    public static func visibleParts(_ parts: [HCAnswerPart], isExpanded: (_ partKey: String, _ fingerprint: () -> Int?) -> Bool) -> [Int] {
        HCAnswerParts.visiblePartIndices(parts) { block in
            isExpanded(HCCodeFold.stateKey(chunkedBlock: block)) { fingerprint(ofBlock: block, in: parts) }
        }
    }

    /// `HCCodeFold.fingerprint` of chunked block `block` (its first chunk).
    public static func fingerprint(ofBlock block: Int, in parts: [HCAnswerPart]) -> Int? {
        parts.first { $0.code?.block == block && $0.code?.isFirst == true }.map { HCCodeFold.fingerprint($0.text) }
    }

    /// The fold the reader just made, as the row whose top edge the list keeps still: the
    /// block's first chunk (its header). `nil` when the fold is not of a chunked block shown here.
    public static func request(for event: ChatRowUIStateStore.FoldEvent?, parts: [String: [HCAnswerPart]]) -> ChatCollectionFoldRequest? {
        guard let event, let messageParts = parts[event.scope],
              let header = messageParts.firstIndex(where: { part in
                  part.code.map { $0.index == 0 && HCCodeFold.stateKey(chunkedBlock: $0.block) == event.part } ?? false
              }) else { return nil }
        return ChatCollectionFoldRequest(
            header: .row(ofMessage: event.scope, part: header), expanding: event.expanding, token: event.token
        )
    }

    /// The fold-state key of the code block a search hit in part `hitPart` is in (a collapsed
    /// block hides its later chunks and the end of its first one). `nil` for a prose part.
    public static func foldKeyHolding(part hitPart: Int, in parts: [HCAnswerPart]) -> String? {
        guard parts.indices.contains(hitPart), let code = parts[hitPart].code else { return nil }
        return HCCodeFold.stateKey(chunkedBlock: code.block)
    }

    /// The fold-state key of the code block holding the first match of the in-chat search `query`
    /// in `content`, as the list draws it: a chunked block, or a whole block inside a prose part,
    /// when the reply is drawn as parts (`rowsSplit`, iOS); a whole block of the one-row reply
    /// otherwise (the Mac table). `nil` when the match is not in a code block.
    public static func foldKey(forSearch query: String, messageId: String, content: String, rowsSplit: Bool) -> String? {
        guard !query.isEmpty else { return nil }
        let parts = rowsSplit ? HCAnswerParts.cached(id: messageId, content: content) : []
        guard parts.count > 1 else {
            return HCCodeFold.markdownCodeBlock(holdingMatch: query, in: content).map { HCCodeFold.stateKey(markdownBlock: $0) }
        }
        let hitPart = HCAnswerParts.partIndex(ofMatch: query, in: content)
        if let chunked = foldKeyHolding(part: hitPart, in: parts) { return chunked }
        guard parts.indices.contains(hitPart) else { return nil }
        return HCCodeFold.markdownCodeBlock(holdingMatch: query, in: parts[hitPart].text)
            .map { HCCodeFold.stateKey(markdownBlock: $0, part: hitPart) }
    }

    /// Where the offset goes after the fold's rows were inserted or removed.
    ///
    /// Expanding inserts the block's later chunks below its first one, so the header (and the
    /// lines the reader sees) stay where they were on screen, even when the header itself is
    /// scrolled above the viewport. Collapsing keeps a visible header where it was; a header the
    /// reader had scrolled past (reading deep in the block) comes back to the top of the viewport,
    /// instead of the list landing on whatever followed the removed chunks. `nil` leaves the offset.
    public static func landingOffset(
        expanding: Bool,
        headerMinYBefore: CGFloat,
        offsetBefore: CGFloat,
        headerMinYAfter: CGFloat,
        geometry: ChatCollectionGeometry
    ) -> CGFloat? {
        let screenY = headerMinYBefore - offsetBefore
        var target = headerMinYAfter - screenY
        let scrolledPast = headerMinYBefore < offsetBefore + geometry.insetTop
        if !expanding, scrolledPast { target = headerMinYAfter - geometry.insetTop }
        let clamped = geometry.clamped(target)
        return geometry.isAt(clamped) ? nil : clamped
    }
}

/// Which folds a list still has to land. A fold event outlives the list that saw it (it lives in
/// the chat page's `ChatRowUIStateStore`): a list built later must not take a fold made before it
/// for one made now, so the first token it sees counts as landed, and each later token is taken
/// once, by the first change that could land it, whether it then lands or not.
public struct ChatCollectionFoldLanding: Equatable {
    private var landedToken: Int?
    private var primed = false

    /// The list saw the model carrying `token` (call for every model, shown or not yet).
    public mutating func prime(_ token: Int?) {
        guard !primed else { return }
        primed = true
        landedToken = token
    }

    /// Whether fold `token` is new and lands with this change: taken once, by the first change
    /// that could land it (`isChange`), whether it then lands or not.
    public mutating func take(_ token: Int?, isChange: Bool) -> Bool {
        guard let token, primed, isChange, token != landedToken else { return false }
        landedToken = token
        return true
    }
}

/// A fold of a chunked code block that the next structural snapshot apply lands on.
public struct ChatCollectionFoldRequest: Equatable {
    /// The block's first chunk row.
    public let header: ChatCollectionItemID
    public let expanding: Bool
    /// `ChatRowUIStateStore.FoldEvent.token`: each fold lands once.
    public let token: Int

    public init(header: ChatCollectionItemID, expanding: Bool, token: Int) {
        self.header = header
        self.expanding = expanding
        self.token = token
    }
}
