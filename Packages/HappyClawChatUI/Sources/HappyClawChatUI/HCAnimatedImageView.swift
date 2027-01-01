import Foundation
import ImageIO
import SwiftUI
import HappyClawFeatureSupport
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Animated Image Detection (GIF / WebP / APNG, 4M Pixel Cap)

/// Detects animated GIF, WebP, and APNG payloads via ImageIO headers without decoding pixels.
public enum HCAnimatedImageDetector {
    /// Maximum pixels per frame (4M = ~16 MB RGBA) decoded repeatedly on demand to prevent OOM.
    public nonisolated static let maximumFramePixels = 4_194_304

    /// Uniform type identifiers that can carry timed animation frames (excluding multi-page TIFF/ICO/HEIC depth).
    public nonisolated static let supportedTypeIdentifiers: Set<String> = [
        "com.compuserve.gif",
        "org.webmproject.webp",
        "public.png",
    ]

    /// True when `data` is a multi-frame GIF, animated WebP, or APNG within the 4M-pixel frame budget.
    public nonisolated static func isAnimated(_ data: Data) -> Bool {
        guard hasAnimatedCandidateHeader(data),
              let source = CGImageSourceCreateWithData(
                  data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              let type = CGImageSourceGetType(source) as String?,
              supportedTypeIdentifiers.contains(type),
              CGImageSourceGetCount(source) > 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0,
              height > 0 else {
            return false
        }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= maximumFramePixels
    }

    /// Fast O(1) magic-byte pre-check so JPEG/HEIC/BMP payloads never allocate a `CGImageSource`.
    private nonisolated static func hasAnimatedCandidateHeader(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = [UInt8](data.prefix(12))
        // GIF ("GIF")
        if bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 {
            return true
        }
        // PNG ("\x89PNG")
        if bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
            return true
        }
        // WebP ("RIFF....WEBP")
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return true
        }
        return false
    }
}

// MARK: - Playing Image View (On-Demand Frame Decoding, Window-Bound, Accessibility-Respecting)

/// Renders a decoded `ChatBitmap`, playing frame-by-frame on demand when `animatedData` is a
/// supported animated GIF/WebP/APNG and `@Environment(\.accessibilityPlayAnimatedImages)` is enabled.
/// Falls back to the static first frame otherwise.
public struct HCPlayingImageView: View {
    public let bitmap: ChatBitmap
    public let animatedData: Data?
    public var contentMode: ContentMode = .fit
    @Environment(\.accessibilityPlayAnimatedImages) private var playAnimatedImages

    public init(bitmap: ChatBitmap, animatedData: Data?, contentMode: ContentMode = .fit) {
        self.bitmap = bitmap
        self.animatedData = animatedData
        self.contentMode = contentMode
    }

    public var body: some View {
        if let animatedData,
           playAnimatedImages,
           bitmap.cgImage.width > 0,
           bitmap.cgImage.height > 0,
           HCAnimatedImageDetector.isAnimated(animatedData) {
            Color.clear
                .aspectRatio(
                    CGSize(width: bitmap.cgImage.width, height: bitmap.cgImage.height),
                    contentMode: contentMode
                )
                .overlay {
                    HCAnimatedImageRepresentable(
                        data: animatedData,
                        still: bitmap.cgImage,
                        contentMode: contentMode
                    )
                }
        } else if contentMode == .fill {
            bitmap.image
                .resizable()
                .scaledToFill()
        } else {
            bitmap.image
                .resizable()
                .scaledToFit()
        }
    }
}

// MARK: - Thread-Safe Playback Token

private final class HCAnimationRunToken: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.withLock { stopped = true }
    }

    var isStopped: Bool {
        lock.withLock { stopped }
    }
}

// MARK: - Platform Animated Image Players

#if canImport(UIKit)

private struct HCAnimatedImageRepresentable: UIViewRepresentable {
    let data: Data
    let still: CGImage
    let contentMode: ContentMode

    func makeUIView(context: Context) -> HCAnimatedUIImageView {
        let view = HCAnimatedUIImageView(data: data, still: still)
        view.contentMode = contentMode == .fill ? .scaleAspectFill : .scaleAspectFit
        view.clipsToBounds = contentMode == .fill
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: HCAnimatedUIImageView, context: Context) {
        view.contentMode = contentMode == .fill ? .scaleAspectFill : .scaleAspectFit
        view.clipsToBounds = contentMode == .fill
        view.update(data: data, still: still)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCAnimatedUIImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: still.width, height: still.height))
    }

    static func dismantleUIView(_ view: HCAnimatedUIImageView, coordinator: ()) {
        view.stop()
    }
}

/// On-demand per-frame `UIImageView` player that starts only while attached to a window and stops
/// immediately when detached (`didMoveToWindow`).
private final class HCAnimatedUIImageView: UIImageView {
    private var data: Data
    private var run: HCAnimationRunToken?

    init(data: Data, still: CGImage) {
        self.data = data
        super.init(frame: .zero)
        self.image = UIImage(cgImage: still)
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stop()
        } else {
            start()
        }
    }

    func update(data next: Data, still: CGImage) {
        guard next != data else { return }
        data = next
        image = UIImage(cgImage: still)
        stop()
        if window != nil {
            start()
        }
    }

    func stop() {
        run?.stop()
        run = nil
    }

    private func start() {
        guard run == nil else { return }
        let token = HCAnimationRunToken()
        run = token
        let options = [kCGImageAnimationLoopCount: kCFNumberPositiveInfinity as Any] as CFDictionary
        let status = CGAnimateImageDataWithBlock(data as CFData, options) { [weak self, token] _, frame, stop in
            if token.isStopped {
                stop.pointee = true
                return
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !token.isStopped else {
                        stop.pointee = true
                        return
                    }
                    self.image = UIImage(cgImage: frame)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !token.isStopped else { return }
                    self.image = UIImage(cgImage: frame)
                }
            }
        }
        if status != noErr {
            token.stop()
            run = nil
        }
    }
}

#elseif canImport(AppKit)

private struct HCAnimatedImageRepresentable: NSViewRepresentable {
    let data: Data
    let still: CGImage
    let contentMode: ContentMode

    func makeNSView(context: Context) -> HCAnimatedNSImageView {
        let view = HCAnimatedNSImageView(data: data, still: still)
        view.imageScaling = .scaleAxesIndependently
        return view
    }

    func updateNSView(_ view: HCAnimatedNSImageView, context: Context) {
        view.update(data: data, still: still)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HCAnimatedNSImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: still.width, height: still.height))
    }

    static func dismantleNSView(_ view: HCAnimatedNSImageView, coordinator: ()) {
        view.stop()
    }
}

/// On-demand per-frame `NSImageView` player for macOS; pauses automatically when leaving a window.
private final class HCAnimatedNSImageView: NSImageView {
    private var data: Data
    private var run: HCAnimationRunToken?

    init(data: Data, still: CGImage) {
        self.data = data
        super.init(frame: .zero)
        self.image = NSImage(cgImage: still, size: NSSize(width: still.width, height: still.height))
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stop()
        } else {
            start()
        }
    }

    func update(data next: Data, still: CGImage) {
        guard next != data else { return }
        data = next
        image = NSImage(cgImage: still, size: NSSize(width: still.width, height: still.height))
        stop()
        if window != nil {
            start()
        }
    }

    func stop() {
        run?.stop()
        run = nil
    }

    private func start() {
        guard run == nil else { return }
        let token = HCAnimationRunToken()
        run = token
        let options = [kCGImageAnimationLoopCount: kCFNumberPositiveInfinity as Any] as CFDictionary
        let status = CGAnimateImageDataWithBlock(data as CFData, options) { [weak self, token] _, frame, stop in
            if token.isStopped {
                stop.pointee = true
                return
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !token.isStopped else {
                        stop.pointee = true
                        return
                    }
                    self.image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !token.isStopped else { return }
                    self.image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
                }
            }
        }
        if status != noErr {
            token.stop()
            run = nil
        }
    }
}

#endif
