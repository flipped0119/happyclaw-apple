import HappyClawCore
import SwiftUI

public typealias ChatScrollBottomBucket = HCChatScrollPolicy.BottomBucket

/// Visible viewport slice (content coords), quantized by HCChatScrollPolicy.visibleBandQuantum (RFC-0003 P0-4).
public struct ChatVisibleBand: Equatable, Sendable {
    public let top: Int
    public let bottom: Int
    public let contentHeight: Int

    public init(top: Int, bottom: Int, contentHeight: Int) {
        self.top = top
        self.bottom = bottom
        self.contentHeight = contentHeight
    }

    public init(_ geo: ScrollGeometry) {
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
public struct ScrollSample: Equatable, Sendable {
    public var isContentUnderTopBar: Bool
    public var band: ChatVisibleBand
    public var bucket: ChatScrollBottomBucket?

    public init(isContentUnderTopBar: Bool, band: ChatVisibleBand, bucket: ChatScrollBottomBucket?) {
        self.isContentUnderTopBar = isContentUnderTopBar
        self.band = band
        self.bucket = bucket
    }

    public enum Change: Equatable, Sendable {
        case underTopBar(Bool)
        case band(ChatVisibleBand)
        case bucket(ChatScrollBottomBucket)
    }

    /// Per-part diff, in the order the three separate observers used to fire.
    /// A `nil` bucket (before container layout) is never reported, as before.
    public static func changes(from old: ScrollSample, to new: ScrollSample) -> [Change] {
        var out: [Change] = []
        if old.isContentUnderTopBar != new.isContentUnderTopBar { out.append(.underTopBar(new.isContentUnderTopBar)) }
        if old.band != new.band { out.append(.band(new.band)) }
        if old.bucket != new.bucket, let bucket = new.bucket { out.append(.bucket(bucket)) }
        return out
    }
}
