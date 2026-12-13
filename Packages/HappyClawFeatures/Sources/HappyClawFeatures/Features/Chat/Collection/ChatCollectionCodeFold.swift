import CoreGraphics
import Foundation
import HappyClawCore

/// A huge code block in the collection list folds and unfolds by row: collapsed, a reply shows
/// only the block's first chunk (cut to `HCCodeFold.collapsedLines`); expanded, every chunk row.
/// The fold state lives in `ChatRowUIStateStore` (keyed by message id and block), so a recycled
/// row comes back folded the way the reader left it.
enum ChatCollectionCodeFold {
    /// The parts of a split reply the list shows, given the fold state of its blocks.
    static func visibleParts(_ parts: [HCAnswerPart], isExpanded: (_ partKey: String) -> Bool) -> [Int] {
        HCAnswerParts.visiblePartIndices(parts) { isExpanded(HCCodeFold.stateKey(chunkedBlock: $0)) }
    }

    /// The fold the reader just made, as the row whose top edge the list keeps still: the
    /// block's first chunk (its header). `nil` when the fold is not of a chunked block shown here.
    static func request(for event: ChatRowUIStateStore.FoldEvent?, parts: [String: [HCAnswerPart]]) -> ChatCollectionFoldRequest? {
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
    static func foldKeyHolding(part hitPart: Int, in parts: [HCAnswerPart]) -> String? {
        guard parts.indices.contains(hitPart), let code = parts[hitPart].code else { return nil }
        return HCCodeFold.stateKey(chunkedBlock: code.block)
    }

    /// Where the offset goes after the fold's rows were inserted or removed.
    ///
    /// Expanding inserts the block's later chunks below its first one, so the header (and the
    /// lines the reader sees) stay where they were on screen, even when the header itself is
    /// scrolled above the viewport. Collapsing keeps a visible header where it was; a header the
    /// reader had scrolled past (reading deep in the block) comes back to the top of the viewport,
    /// instead of the list landing on whatever followed the removed chunks. `nil` leaves the offset.
    static func landingOffset(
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

/// A fold of a chunked code block that the next structural snapshot apply lands on.
struct ChatCollectionFoldRequest: Equatable {
    /// The block's first chunk row.
    let header: ChatCollectionItemID
    let expanding: Bool
    /// `ChatRowUIStateStore.FoldEvent.token`: each fold lands once.
    let token: Int
}
