import CoreGraphics
import Foundation

/// Pure display geometry rules for chat and Markdown image thumbnails (Alma `RemoteImage` parity).
public enum HCImageDisplayPolicy {
    /// Minimum displayed width/height aspect ratio for chat thumbnails.
    /// Tall screenshots (e.g. scrolled web pages with `width / height < 0.4`) are shown at this
    /// minimum aspect ratio cropped to the top edge rather than squashed into an unreadable sliver;
    /// tapping opens the full zoomable lightbox.
    public static let minimumChatAspectRatio: CGFloat = 0.4

    public struct ChatThumbnailLayout: Equatable, Sendable {
        public let size: CGSize
        public let cropsToTop: Bool

        public init(size: CGSize, cropsToTop: Bool) {
            self.size = size
            self.cropsToTop = cropsToTop
        }
    }

    /// True when an image is taller than the chat thumbnail aspect floor (`width / height < 0.4`)
    /// and should render top-aligned and cropped instead of scaled down into a thin strip.
    public static func isTallTopCropped(pixelWidth: CGFloat, pixelHeight: CGFloat) -> Bool {
        guard pixelWidth > 0, pixelHeight > 0, pixelWidth.isFinite, pixelHeight.isFinite else {
            return false
        }
        return (pixelWidth / pixelHeight) < minimumChatAspectRatio
    }

    /// Computes thumbnail frame size and top-crop behavior inside `(maxWidth, maxHeight)`.
    public static func chatThumbnailLayout(
        pixelWidth: CGFloat,
        pixelHeight: CGFloat,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        fallbackWidth: CGFloat = 160,
        fallbackHeight: CGFloat = 110
    ) -> ChatThumbnailLayout {
        guard pixelWidth > 0, pixelHeight > 0, pixelWidth.isFinite, pixelHeight.isFinite,
              maxWidth > 0, maxHeight > 0, maxWidth.isFinite, maxHeight.isFinite else {
            return ChatThumbnailLayout(
                size: CGSize(width: max(1, min(fallbackWidth, maxWidth)), height: max(1, min(fallbackHeight, maxHeight))),
                cropsToTop: false
            )
        }

        let aspect = pixelWidth / pixelHeight
        if aspect < minimumChatAspectRatio {
            let clampedWidth = min(maxWidth, maxHeight * minimumChatAspectRatio)
            let clampedHeight = min(maxHeight, clampedWidth / minimumChatAspectRatio)
            return ChatThumbnailLayout(
                size: CGSize(
                    width: max(1, clampedWidth.rounded()),
                    height: max(1, clampedHeight.rounded())
                ),
                cropsToTop: true
            )
        }

        let fitScale = min(maxWidth / pixelWidth, maxHeight / pixelHeight)
        // Downscale large images to fit; never upscale normal images, only gently boost tiny icons (<120px).
        let scale = max(pixelWidth, pixelHeight) < 120 ? min(fitScale, 1.5) : min(fitScale, 1.0)
        return ChatThumbnailLayout(
            size: CGSize(
                width: max(1, (pixelWidth * scale).rounded()),
                height: max(1, (pixelHeight * scale).rounded())
            ),
            cropsToTop: false
        )
    }
}
