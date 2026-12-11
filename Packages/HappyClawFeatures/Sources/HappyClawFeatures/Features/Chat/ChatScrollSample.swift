import HappyClawCore
import SwiftUI

extension ChatFeatureView.VisibleBand {
    init(_ geo: ScrollGeometry) {
        let band = HCChatScrollPolicy.visibleVerticalBand(
            contentOffsetY: geo.contentOffset.y,
            containerHeight: geo.containerSize.height,
            topInset: geo.contentInsets.top
        )
        self.init(
            top: HCChatScrollPolicy.quantizedBandValue(band.top),
            bottom: HCChatScrollPolicy.quantizedBandValue(band.bottom),
            contentHeight: HCChatScrollPolicy.quantizedBandValue(geo.contentSize.height)
        )
    }
}

/// Everything the chat page derives from the scroll geometry, sampled by one observer.
struct ScrollSample: Equatable {
    var isContentUnderTopBar: Bool
    var band: ChatFeatureView.VisibleBand
    var bucket: ChatFeatureView.ScrollBottomBucket?

    enum Change: Equatable {
        case underTopBar(Bool)
        case band(ChatFeatureView.VisibleBand)
        case bucket(ChatFeatureView.ScrollBottomBucket)
    }

    /// Per-part diff, in the order the three separate observers used to fire.
    /// A `nil` bucket (before container layout) is never reported, as before.
    static func changes(from old: ScrollSample, to new: ScrollSample) -> [Change] {
        var out: [Change] = []
        if old.isContentUnderTopBar != new.isContentUnderTopBar { out.append(.underTopBar(new.isContentUnderTopBar)) }
        if old.band != new.band { out.append(.band(new.band)) }
        if old.bucket != new.bucket, let bucket = new.bucket { out.append(.bucket(bucket)) }
        return out
    }
}
